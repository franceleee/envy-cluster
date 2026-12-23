defmodule Pool.Files do
  @moduledoc """
  Moves files between the PCs, through the same tunnel.

  A batch works on a copy of the project as it was when it was handed in, so editing goes on undisturbed.
  Files are kept by their content (`data/blobs`): what a PC already has is not sent again.
  A copy (`data/work/ID`) is made once per PC and shared by the tasks of a batch.

  What a task made stays on the PC that ran it (`data/results/KEY`), and the others fetch it from there or from each other.
  """
  use GenServer

  @part 512 * 1024
  @keep_days 7

  # ---- on the PC where work is handed in, and on every PC that has the files ----

  @doc "Copies the files of a project that match the patterns, and returns `{id, [{path, hash, size}]}`."
  def snapshot(root, patterns, skip, prune \\ nil)

  # Everything, except folders with certain names. Those are not even looked into: they can be huge.
  def snapshot(root, _, _, [_ | _] = prune), do: root |> walk(MapSet.new(prune)) |> Enum.sort() |> store_all(root)

  def snapshot(root, patterns, skip, _) do
    # The folder itself is meant literally, also with brackets in its name.
    literal = String.replace(root, ~r/[\[\]{}?*]/, "\\\\\\0")
    pick = fn list -> list |> Enum.flat_map(&Path.wildcard(literal <> "/" <> &1, match_dot: true)) |> MapSet.new() end
    files = MapSet.difference(pick.(patterns), pick.(skip)) |> Enum.filter(&File.regular?/1) |> Enum.sort()
    store_all(files, root)
  end

  defp walk(dir, prune) do
    for name <- File.ls!(dir), path = dir <> "/" <> name, found <- walk(path, name, prune), do: found
  end

  defp walk(path, name, prune) do
    # Links are left alone: they can lead anywhere, also in a circle.
    case File.lstat(path) do
      {:ok, %{type: :directory}} -> if name in prune, do: [], else: walk(path, prune)
      {:ok, %{type: :regular}} -> [path]
      _ -> []
    end
  end

  defp store_all(files, root) do
    entries =
      files
      |> Task.async_stream(fn f -> {Path.relative_to(f, root), store(f), File.stat!(f).size} end, timeout: 120_000, ordered: true)
      |> Enum.map(fn {:ok, e} -> e end)

    {id(entries), entries}
  end

  def id(entries), do: entries |> :erlang.term_to_binary() |> hash() |> binary_part(0, 16)

  defp store(file) do
    data = File.read!(file)
    hash = hash(data)
    put_blob(hash, data)
    hash
  end

  @doc "Several blobs at once, for a PC that lacks them."
  def read_blobs(hashes), do: Enum.map(hashes, &{&1, File.read!(blob(&1))})

  def read_part(hash, from) do
    {:ok, f} = :file.open(blob(hash), [:read, :raw, :binary])
    {:ok, data} = :file.pread(f, from, @part)
    :file.close(f)
    data
  end

  def read_result(key, rel, from) do
    {:ok, f} = :file.open(result(key, rel), [:read, :raw, :binary])
    data = :file.pread(f, from, @part)
    :file.close(f)

    case data do
      {:ok, data} -> data
      :eof -> ""
    end
  end

  @doc "Makes sure that what a task made is on this PC too. False if no PC has it any more."
  def fetch_result(key, files) do
    Enum.all?(files, fn rel ->
      path = result(key, rel)
      File.exists?(path) or Enum.any?(Node.list(), &pull(key, rel, path, &1))
    end)
  end

  # The file stays open until all is there: the virus scanner may read the whole file every time it is closed,
  # so closing it after every part would take minutes.
  def pull(key, rel, path, pc) do
    File.mkdir_p!(Path.dirname(path))
    part = path <> ".#{System.unique_integer([:positive])}.part"
    {:ok, f} = :file.open(part, [:write, :raw, :binary])

    try do
      Stream.iterate(0, &(&1 + @part))
      |> Enum.find(fn from ->
        data = :erpc.call(pc, __MODULE__, :read_result, [key, rel, from], 60_000)
        :ok = :file.write(f, data)
        byte_size(data) < @part
      end)

      :file.close(f)
      File.rename(part, path) == :ok or File.exists?(path)
    catch
      _, _ -> false
    after
      :file.close(f)
      File.rm(part)
    end
  end

  @doc "Keeps what a job left in `dir`, for all PCs to fetch. Returns the names of the files."
  def keep_result(dir, key) do
    files = for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true), File.regular?(path), do: Path.relative_to(path, dir)
    to = Pool.Config.data(["results", key])
    File.rm_rf!(to)
    File.mkdir_p!(Path.dirname(to))
    with {:error, _} <- File.rename(dir, to), do: File.cp_r!(dir, to)
    files
  end

  defp result(key, rel), do: Path.join(Pool.Config.data(["results", key]), safe!(rel))

  # ---- on the PC that runs the job ----

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Makes sure the files are here and returns `{:ok, folder}`. One at a time: the first task of a batch copies, the rest finds it ready.
  `{:nowhere, why}` when no PC that is on now has them.
  """
  def ensure({_id, _entries} = snapshot), do: GenServer.call(__MODULE__, {:ensure, snapshot}, :infinity)

  @doc """
  A folder with the files in which a command may do what it likes: no other job uses it at the same time.
  The next one of the same project gets it again, with what programs left in the pruned folders: compiling takes long only once.
  Returns `{:ok, folder}`, and it belongs to the process `owner` until that ends.
  """
  def workspace(snapshot, own, owner), do: GenServer.call(__MODULE__, {:workspace, snapshot, own, owner}, :infinity)

  @doc "Puts what the command made or changed in such a folder in `to`. `extra` are patterns of files to take from pruned folders too."
  def collect(dir, prune, extra, to) do
    known = manifest(dir)
    more = for p <- extra, path <- Path.wildcard(dir <> "/" <> safe!(p), match_dot: true), File.regular?(path), do: path

    for path <- Enum.uniq(walk(dir, MapSet.new(prune)) ++ more), rel = Path.relative_to(path, dir) do
      {hash, _, _} = Map.get(known, rel, {nil, nil, nil})

      if path in more or hash_of(path) != hash do
        File.mkdir_p!(Path.dirname(Path.join(to, rel)))
        File.cp!(path, Path.join(to, rel))
      end
    end

    :ok
  end

  defp manifest(dir) do
    case File.read(dir <> ".files") do
      {:ok, bin} -> :erlang.binary_to_term(bin)
      _ -> %{}
    end
  end

  defp stat(path) do
    %{size: size, mtime: mtime} = File.stat!(path, time: :posix)
    {size, mtime}
  end

  @doc "Only gets the files, so that this PC could go on without the one they came from."
  def prefetch(snapshot), do: GenServer.call(__MODULE__, {:prefetch, snapshot}, :infinity)

  @doc "Removes what nobody used for a week, except the results in `keep`."
  def clean(keep), do: GenServer.cast(__MODULE__, {:clean, keep})

  @impl true
  def init(_) do
    File.mkdir_p!(Pool.Config.data("blobs"))
    File.mkdir_p!(Pool.Config.data("work"))
    # The folders for commands that are in use, by who uses them.
    {:ok, %{}}
  end

  @impl true
  def handle_cast({:clean, keep}, s) do
    remove_old(keep)
    {:noreply, s}
  end

  @impl true
  def handle_call({:prefetch, {_, entries}}, _, s), do: {:reply, try_to(fn -> fetch(entries) end), s}

  def handle_call({:ensure, {id, entries}}, _, s) do
    dir = Pool.Config.data(["work", id])
    # Written last. Without it the copy was interrupted.
    done = dir <> ".ready"

    answer =
      try_to(fn ->
        unless File.exists?(done) do
          fetch(entries)
          File.rm_rf!(dir)

          for {rel, hash, _} <- entries do
            path = Path.join(dir, safe!(rel))
            File.mkdir_p!(Path.dirname(path))
            File.cp!(blob(hash), path)
            File.touch(blob(hash))
          end
        end

        File.write!(done, "")
        dir
      end)

    {:reply, answer, s}
  end

  def handle_call({:workspace, {_, entries}, %{project: project, prune: prune}, pid}, _, s) do
    base = Pool.Config.data(["run", binary_part(hash(project), 0, 12)])
    dir = Enum.find_value(1..100, fn n -> (d = Path.join(base, "#{n}")) not in Map.values(s) && d end)
    s = Map.put(s, Process.monitor(pid), dir)
    {:reply, try_to(fn -> update(dir, entries, prune) end), s}
  end

  @impl true
  def handle_info({:DOWN, ref, _, _, _}, s), do: {:noreply, Map.delete(s, ref)}
  def handle_info(_, s), do: {:noreply, s}

  # Only what differs, and with the old times on the rest, so that compilers see what changed.
  defp update(dir, entries, prune) do
    fetch(entries)
    old = manifest(dir)
    File.mkdir_p!(dir)
    now = MapSet.new(entries, &elem(&1, 0))
    for path <- walk(dir, MapSet.new(prune)), Path.relative_to(path, dir) not in now, do: File.rm(path)

    new =
      for {rel, hash, _} <- entries, into: %{} do
        path = Path.join(dir, safe!(rel))

        with {^hash, size, mtime} <- old[rel], true <- File.regular?(path), {^size, ^mtime} <- stat(path) do
          {rel, old[rel]}
        else
          _ ->
            File.mkdir_p!(Path.dirname(path))
            File.cp!(blob(hash), path)
            File.touch!(path)
            File.touch(blob(hash))
            {rel, Tuple.insert_at(stat(path), 0, hash)}
        end
      end

    File.write!(dir <> ".files", :erlang.term_to_binary(new))
    dir
  end

  defp try_to(fun) do
    {:ok, fun.()}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :nowhere -> {:nowhere, "no PC that is on has all files"}
    kind, why -> {:error, "#{kind} #{inspect(why, limit: 5)}"}
  end

  defp fetch(entries) do
    missing = entries |> Enum.uniq_by(&elem(&1, 1)) |> Enum.reject(fn {_, hash, _} -> File.exists?(blob(hash)) end)
    {big, small} = Enum.split_with(missing, fn {_, _, size} -> size > @part end)

    small
    |> Enum.chunk_while({[], 0}, &together/2, fn {list, _} -> {:cont, list, nil} end)
    |> Enum.reject(&(&1 == []))
    |> Enum.each(fn hashes -> for {hash, data} <- from_any(:read_blobs, [hashes]), do: checked(hash, data) end)

    for {_, hash, size} <- big do
      parts = for at <- Range.new(0, size - 1, @part), do: from_any(:read_part, [hash, at])
      checked(hash, IO.iodata_to_binary(parts))
    end
  end

  # Whoever has it. Asking one that does not is an error there, then the next one is asked.
  defp from_any(what, args) do
    Enum.find_value(Node.list(), fn pc ->
      try do
        :erpc.call(pc, __MODULE__, what, args, 60_000)
      catch
        _, _ -> nil
      end
    end) || throw(:nowhere)
  end

  defp together({_, hash, size}, {list, sum}) when sum + size > @part and list != [], do: {:cont, list, {[hash], size}}
  defp together({_, hash, size}, {list, sum}), do: {:cont, {[hash | list], sum + size}}

  defp checked(hash, data) do
    hash(data) == hash || raise "a file arrived damaged"
    put_blob(hash, data)
  end

  defp put_blob(hash, data) do
    path = blob(hash)

    if File.exists?(path) do
      File.touch(path)
    else
      File.mkdir_p!(Path.dirname(path))
      # Under another name first, so that half a file never counts as the file.
      part = path <> ".#{System.unique_integer([:positive])}.part"
      File.write!(part, data)

      with {:error, _} <- File.rename(part, path) do
        File.rm(part)
        File.exists?(path) || raise "cannot store a file in #{path}"
      end
    end
  end

  def blob(<<two::binary-size(2), _::binary>> = hash), do: Pool.Config.data(["blobs", two, hash])
  def hash_of(file), do: file |> File.read!() |> hash()
  defp hash(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  def safe!(rel) do
    case Path.safe_relative(rel) do
      {:ok, path} -> path
      :error -> raise "#{rel} points outside its folder"
    end
  end

  @doc false
  def remove_old(keep) do
    old = System.os_time(:second) - @keep_days * 86_400
    old? = fn path -> match?({:ok, %{mtime: t}} when t < old, File.stat(path, time: :posix)) end

    for ready <- Path.wildcard(Pool.Config.data("work/*.ready")), old?.(ready) do
      File.rm(ready)
      File.rm_rf(String.trim_trailing(ready, ".ready"))
    end

    for list <- Path.wildcard(Pool.Config.data("run/*/*.files")), old?.(list) do
      File.rm(list)
      File.rm_rf(String.trim_trailing(list, ".files"))
    end

    for f <- Path.wildcard(Pool.Config.data("blobs/*/*")), old?.(f), do: File.rm(f)
    for d <- Path.wildcard(Pool.Config.data("results/*")), old?.(d), Path.basename(d) not in keep, do: File.rm_rf(d)
    :ok
  end
end
