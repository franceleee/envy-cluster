defmodule Pool.Files do
  @moduledoc """
  Moves files between the PCs, through the same tunnel.

  A batch works on a copy of the project as it was when it was handed in, so editing goes on undisturbed.
  Files are kept by their content (`data/blobs`): what a PC already has is not sent again.
  A copy (`data/work/ID`) is made once per PC and shared by the tasks of a batch.
  """
  use GenServer

  @part 512 * 1024
  @keep_days 7

  # ---- on the coordinator ----

  @doc "Copies the files of a project that match the patterns, and returns `{id, [{path, hash, size}]}`."
  def snapshot(root, patterns, skip) do
    # The folder itself is meant literally, also with brackets in its name.
    literal = String.replace(root, ~r/[\[\]{}?*]/, "\\\\\\0")
    pick = fn list -> list |> Enum.flat_map(&Path.wildcard(literal <> "/" <> &1, match_dot: true)) |> MapSet.new() end
    files = MapSet.difference(pick.(patterns), pick.(skip)) |> Enum.filter(&File.regular?/1) |> Enum.sort()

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

  @doc "Several blobs at once, for a worker that lacks them."
  def read_blobs(hashes), do: Enum.map(hashes, &{&1, File.read!(blob(&1))})

  def read_part(hash, from) do
    {:ok, f} = :file.open(blob(hash), [:read, :raw, :binary])
    {:ok, data} = :file.pread(f, from, @part)
    :file.close(f)
    data
  end

  def write_result(where, rel, data) do
    File.write!(result(where, rel), data)
  end

  @doc """
  Gets a large result from the PC that made it. The file stays open until all is there:
  the virus scanner reads the whole file every time it is closed, so closing it after every part takes minutes.
  """
  def pull_result(where, rel, path, pc) do
    {:ok, f} = :file.open(result(where, rel), [:write, :raw, :binary])

    Stream.iterate(0, &(&1 + @part))
    |> Enum.find(fn from ->
      data = :erpc.call(pc, __MODULE__, :read_file, [path, from], 60_000)
      :ok = :file.write(f, data)
      byte_size(data) < @part
    end)

    :file.close(f)
  end

  def read_file(path, from) do
    {:ok, f} = :file.open(path, [:read, :raw, :binary])
    data = :file.pread(f, from, @part)
    :file.close(f)

    case data do
      {:ok, data} -> data
      :eof -> ""
    end
  end

  def copy_result(where, rel, path), do: File.cp!(path, result(where, rel))

  defp result(where, rel) do
    path = Path.join(Pool.Config.data(["results", where]), safe!(rel))
    File.mkdir_p!(Path.dirname(path))
    path
  end

  # ---- on the PC that runs the job ----

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Makes sure the files are here and returns their folder. One at a time: the first task of a batch copies, the rest finds it ready."
  def ensure({_id, _entries} = snapshot, from), do: GenServer.call(__MODULE__, {:ensure, snapshot, from}, :infinity)

  @doc "Sends everything a job left in `dir` to the coordinator."
  def send_results(dir, where, to) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true), File.regular?(path) do
      rel = Path.relative_to(path, dir)

      cond do
        to == node() -> copy_result(where, rel, path)
        File.stat!(path).size < @part -> :ok = :erpc.call(to, __MODULE__, :write_result, [where, rel, File.read!(path)], 60_000)
        true -> :ok = :erpc.call(to, __MODULE__, :pull_result, [where, rel, path, node()], :infinity)
      end

      rel
    end
  end

  @impl true
  def init(_) do
    File.mkdir_p!(Pool.Config.data("blobs"))
    File.mkdir_p!(Pool.Config.data("work"))
    {:ok, nil, {:continue, :clean}}
  end

  @impl true
  def handle_continue(:clean, s) do
    clean()
    {:noreply, s}
  end

  @impl true
  def handle_call({:ensure, {id, entries}, from}, _, s) do
    dir = Pool.Config.data(["work", id])
    # Written last. Without it the copy was interrupted.
    done = dir <> ".ready"

    unless File.exists?(done) do
      fetch(entries, from)
      File.rm_rf!(dir)

      for {rel, hash, _} <- entries do
        path = Path.join(dir, safe!(rel))
        File.mkdir_p!(Path.dirname(path))
        File.cp!(blob(hash), path)
        File.touch(blob(hash))
      end
    end

    File.write!(done, "")
    {:reply, {:ok, dir}, s}
  rescue
    e -> {:reply, {:error, Exception.message(e)}, s}
  catch
    kind, why -> {:reply, {:error, "#{kind} #{inspect(why, limit: 5)}"}, s}
  end

  defp fetch(entries, from) do
    missing = entries |> Enum.uniq_by(&elem(&1, 1)) |> Enum.reject(fn {_, hash, _} -> File.exists?(blob(hash)) end)
    {big, small} = Enum.split_with(missing, fn {_, _, size} -> size > @part end)

    small
    |> Enum.chunk_while({[], 0}, &together/2, fn {list, _} -> {:cont, list, nil} end)
    |> Enum.reject(&(&1 == []))
    |> Enum.each(fn hashes ->
      for {hash, data} <- :erpc.call(from, __MODULE__, :read_blobs, [hashes], 60_000), do: checked(hash, data)
    end)

    for {_, hash, size} <- big do
      parts = for at <- Range.new(0, size - 1, @part), do: :erpc.call(from, __MODULE__, :read_part, [hash, at], 60_000)
      checked(hash, IO.iodata_to_binary(parts))
    end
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
  defp hash(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  def safe!(rel) do
    case Path.safe_relative(rel) do
      {:ok, path} -> path
      :error -> raise "#{rel} points outside its folder"
    end
  end

  @doc "Removes copies nobody used for a week."
  def clean do
    old = System.os_time(:second) - @keep_days * 86_400
    old? = fn path -> match?({:ok, %{mtime: t}} when t < old, File.stat(path, time: :posix)) end

    for ready <- Path.wildcard(Pool.Config.data("work/*.ready")), old?.(ready) do
      File.rm(ready)
      File.rm_rf(String.trim_trailing(ready, ".ready"))
    end

    for f <- Path.wildcard(Pool.Config.data("blobs/*/*")), old?.(f), do: File.rm(f)
    for d <- Path.wildcard(Pool.Config.data("results/*")), old?.(d), do: File.rm_rf(d)
    :ok
  end
end
