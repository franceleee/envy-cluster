defmodule Pool.Job do
  @moduledoc """
  One try of one task, on the PC it was given to: get the files, run the program, send the results back.
  Some types first prepare the files, such as compiling them. The first job of a batch does that, once per PC, the others wait.
  It tells the queue of its own PC how it goes, and that passes it on. So it does not matter which PC hands out the work,
  or whether that one disappears meanwhile.
  """
  use GenServer, restart: :temporary

  def start_link(spec), do: GenServer.start_link(__MODULE__, spec)

  @impl true
  def init(spec) do
    Process.flag(:trap_exit, true)
    out = Pool.Config.data(["out", spec.key])
    me = self()

    files =
      if own?(spec),
        do: fn -> Pool.Files.workspace(spec.snapshot, spec.own, me) end,
        else: fn -> Pool.Files.ensure(spec.snapshot) end

    work = spawn_link(fn -> send(me, {:files, files.()}) end)

    none = %{
      port: nil,
      step: nil,
      vars: nil,
      copy: nil,
      log: [],
      code: nil,
      paused: false,
      ran: 0,
      began: nil,
      bad: nil,
      output: nil,
      start: now()
    }

    {:ok, Map.merge(none, %{spec: spec, out: out, work: work})}
  end

  @impl true
  def handle_info({:files, {:error, why}}, s), do: finish(s, {:failed, "files: " <> why})

  # Not its fault: it waits until a PC with the files is back.
  def handle_info({:files, {:nowhere, why}}, s), do: finish(s, {:nofiles, why})

  def handle_info({:files, {:ok, dir}}, s) do
    File.rm_rf!(s.out)
    File.mkdir_p!(s.out)
    tools = for {k, v} <- Pool.Config.tools(), into: %{}, do: {"tool:" <> k, v}
    own = %{"files" => dir, "out" => s.out, "helper" => Pool.Config.helper(), "tasks" => Pool.Config.home("tasks")}
    dirs = Pool.Config.tools() |> Map.values() |> Enum.map_join(";", &(&1 |> Path.dirname() |> String.replace("/", "\\")))
    s = %{s | vars: s.spec.vars |> Map.merge(tools) |> Map.merge(own) |> Map.put("tools", dirs)}
    s = if own?(s.spec), do: %{s | output: File.open!(Path.join(s.out, "output.txt"), [:write, :delayed_write])}, else: s

    case s.spec.prepare do
      nil ->
        {:noreply, run(s)}

      %{"cache" => cache} ->
        tell(s, :preparing)
        # Compiling in the same folder every time takes seconds, in a new one a minute. So the copies take turns.
        Pool.Lock.take(cache, Path.basename(dir))
        {:noreply, %{s | copy: Path.basename(dir), vars: Map.put(s.vars, "cache", Pool.Config.data(["cache", cache]))}}
    end
  end

  def handle_info({:cache, :ready}, s), do: {:noreply, run(s)}

  def handle_info({:cache, :prepare}, s) do
    this = "#{s.spec.batch} #{s.copy}"

    cond do
      File.read(cache(s, "ready")) == {:ok, s.copy} ->
        {:noreply, prepared(s)}

      # Trying the same again for every task of the batch would only take long.
      why = earlier_failure(cache(s, "failed"), this) ->
        finish(s, {:failed, why})

      true ->
        File.mkdir_p!(s.vars["cache"])
        File.rm(cache(s, "ready"))
        {:noreply, start(s, :prepare, s.spec.prepare["run"])}
    end
  end

  def handle_info({port, {:data, {_, "O " <> text}}}, %{port: port} = s) do
    if s.output, do: IO.binwrite(s.output, [text, "\n"])
    bad = s.bad || (String.contains?(text, s.spec.fail_on) && text) || nil
    {:noreply, %{s | log: Enum.take([text | s.log], 40), bad: bad}}
  end

  def handle_info({port, {:data, {_, "X " <> code}}}, %{port: port} = s), do: {:noreply, %{s | code: String.to_integer(code)}}

  def handle_info({port, {:exit_status, _}}, %{port: port, step: :prepare} = s) do
    s = %{s | port: nil}

    case s.code do
      0 ->
        {:noreply, prepared(s)}

      nil ->
        finish(s, {:failed, "the helper was stopped"})

      code ->
        why = "preparing failed (#{code})" <> last_words(s.log)
        File.write!(cache(s, "failed"), "#{s.spec.batch} #{s.copy}\n#{why}")
        finish(s, {:failed, why})
    end
  end

  def handle_info({port, {:exit_status, _}}, %{port: port} = s) do
    s = %{s | port: nil}
    missing = Enum.reject(s.spec.expect, &File.exists?(Path.join(s.out, &1)))

    case s.code do
      # Some programs, Godot too, report success after an error.
      0 when s.bad != nil ->
        finish(s, {:failed, s.bad})

      0 when missing != [] ->
        finish(s, {:failed, "it made no " <> Enum.join(missing, ", ") <> last_words(s.log)})

      0 ->
        took = (now() - s.began) / 1000
        {:noreply, send_back(s, &{:done, &1, took})}

      nil ->
        finish(s, {:failed, "the helper was stopped"})

      9009 when s.output != nil ->
        finish(s, {:unable, List.first(s.log, "the program is not there")})

      code ->
        # What it wrote may say why.
        why = "exit code #{code}" <> last_words(s.log)
        {:noreply, send_back(s, &{:failed, why, &1})}
    end
  end

  def handle_info({:sent, result}, s), do: finish(s, result)

  # Time spent paused does not count.
  def handle_info({:second, port}, %{port: port} = s) do
    s = if s.paused, do: s, else: %{s | ran: s.ran + 1}
    limit = if s.step == :prepare, do: s.spec.prepare["timeout_s"] || 1800, else: s.spec.timeout

    if s.ran > limit do
      finish(s, {:failed, "stopped after #{limit} seconds"})
    else
      Process.send_after(self(), {:second, port}, 1000)
      {:noreply, s}
    end
  end

  def handle_info({:EXIT, pid, why}, %{work: pid} = s) when why != :normal,
    do: finish(s, {:failed, "files: #{inspect(why, limit: 5)}"})

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def handle_cast(:stop, s) do
    record(s, "stopped", nil)
    {:stop, :normal, s}
  end

  def handle_cast({:pause, pause?}, s) do
    if s.port && pause? != s.paused, do: Port.command(s.port, if(pause?, do: "pause\n", else: "resume\n"))
    {:noreply, %{s | paused: pause?}}
  end

  @impl true
  def terminate(_, s) do
    if s.output, do: File.close(s.output)
    # Closing the port makes pool-helper kill the program and everything it started.
    if s.port && Port.info(s.port), do: Port.close(s.port)
    remove(s.out, 10)
  end

  defp cache(s, name), do: Path.join(s.vars["cache"], name)

  defp earlier_failure(file, this) do
    with {:ok, text} <- File.read(file), [^this, why] <- String.split(text, "\n", parts: 2), do: why, else: (_ -> nil)
  end

  defp prepared(s) do
    File.write!(cache(s, "ready"), s.copy)
    Pool.Lock.ready(s.spec.prepare["cache"])
    run(s)
  end

  defp run(s) do
    s = start(s, :run, s.spec.run)
    tell(s, :running)
    %{s | began: now()}
  end

  defp start(s, step, words) do
    env =
      for {k, v} <- Map.merge(Pool.Config.get().env, s.spec.env) do
        [v] = Pool.Type.fill([v], s.vars)
        {to_charlist(k), to_charlist(v)}
      end

    args = ["run", "--" | Pool.Type.fill(words, s.vars)]
    options = [:binary, :exit_status, :hide, {:line, 4096}, args: args, cd: s.vars["files"], env: env]
    port = Port.open({:spawn_executable, Pool.Config.helper()}, options)
    if s.paused, do: Port.command(port, "pause\n")
    Process.send_after(self(), {:second, port}, 1000)
    %{s | port: port, step: step, code: nil, log: [], bad: nil, ran: 0}
  end

  defp send_back(s, result) do
    me = self()
    if s.output, do: File.close(s.output)

    work = fn ->
      if own?(s.spec) do
        Pool.Files.collect(s.vars["files"], s.spec.own.prune, s.spec.own.out, Path.join(s.out, "files"))
      end

      send(me, {:sent, result.(Pool.Files.keep_result(s.out, s.spec.key))})
    end

    %{s | work: spawn_link(work), output: nil}
  end

  defp remove(dir, tries) do
    with {:error, _, _} when tries > 0 <- File.rm_rf(dir) do
      Process.sleep(200)
      remove(dir, tries - 1)
    end
  end

  defp own?(spec), do: spec[:own] != nil

  defp finish(s, result) do
    case result do
      {:done, _, took} -> record(s, "done", nil, took)
      {:failed, why} -> record(s, "failed", why)
      {:failed, why, _} -> record(s, "failed", why)
      _ -> :ok
    end

    tell(s, result)
    {:stop, :normal, s}
  end

  defp record(s, result, why, took \\ nil) do
    about = s.spec[:about]
    if about, do: Pool.Usage.job(about, s.spec.needs.cores, took || (now() - (s.began || s.start)) / 1000, result, why)
  end

  defp tell(s, what), do: GenServer.cast(s.spec[:queue] || Pool.Queue, {:job, s.spec.key, what})
  defp now, do: System.monotonic_time(:millisecond)

  defp last_words(log) do
    case log |> Enum.reject(&(&1 =~ ~r/^\s*$|leaked at exit|^WARNING|^\s+at: /)) |> Enum.take(3) |> Enum.reverse() do
      [] -> ""
      lines -> ": " <> Enum.join(lines, " | ")
    end
  end
end
