defmodule Pool.Job do
  @moduledoc """
  One try of one task, on the PC it was given to: get the files, run the program, send the results back.
  It belongs to the coordinator's queue. If that goes away, the job stops: the task will be handed out again.
  """
  use GenServer, restart: :temporary

  def start_link(spec), do: GenServer.start_link(__MODULE__, spec)

  @impl true
  def init(spec) do
    Process.flag(:trap_exit, true)
    Process.monitor(spec.queue)
    out = Pool.Config.data(["out", spec.key])
    me = self()
    work = spawn_link(fn -> send(me, {:files, Pool.Files.ensure(spec.snapshot, node(spec.queue))}) end)
    {:ok, %{spec: spec, out: out, work: work, port: nil, log: [], code: nil, paused: false, ran: 0, began: nil, bad: nil}}
  end

  @impl true
  def handle_info({:files, {:error, why}}, s), do: finish(s, {:failed, "files: " <> why})

  def handle_info({:files, {:ok, dir}}, s) do
    File.rm_rf!(s.out)
    File.mkdir_p!(s.out)
    tools = for {k, v} <- Pool.Config.tools(), into: %{}, do: {"tool:" <> k, v}
    vars = s.spec.vars |> Map.merge(tools) |> Map.merge(%{"files" => dir, "out" => s.out, "helper" => Pool.Config.helper()})
    args = ["run", "--" | Pool.Type.fill(s.spec.run, vars)]

    port =
      Port.open({:spawn_executable, Pool.Config.helper()}, [:binary, :exit_status, :hide, {:line, 4096}, args: args, cd: dir])

    if s.paused, do: Port.command(port, "pause\n")
    Process.send_after(self(), :second, 1000)
    tell(s, :running)
    {:noreply, %{s | port: port, began: now()}}
  end

  def handle_info({port, {:data, {_, "O " <> text}}}, %{port: port} = s) do
    bad = s.bad || (String.contains?(text, s.spec.fail_on) && text) || nil
    {:noreply, %{s | log: Enum.take([text | s.log], 40), bad: bad}}
  end

  def handle_info({port, {:data, {_, "X " <> code}}}, %{port: port} = s), do: {:noreply, %{s | code: String.to_integer(code)}}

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
        me = self()
        took = (now() - s.began) / 1000

        work =
          spawn_link(fn ->
            send(me, {:sent, Pool.Files.send_results(s.out, s.spec.key, node(s.spec.queue)), took})
          end)

        {:noreply, %{s | work: work}}

      nil ->
        finish(s, {:failed, "the helper was stopped"})

      code ->
        finish(s, {:failed, "exit code #{code}" <> last_words(s.log)})
    end
  end

  def handle_info({:sent, files, took}, s), do: finish(s, {:done, files, took})

  # Time spent paused does not count.
  def handle_info(:second, %{port: port} = s) when port != nil do
    s = if s.paused, do: s, else: %{s | ran: s.ran + 1}

    if s.ran > s.spec.timeout do
      finish(s, {:failed, "stopped after #{s.spec.timeout} seconds"})
    else
      Process.send_after(self(), :second, 1000)
      {:noreply, s}
    end
  end

  def handle_info({:DOWN, _, :process, _, _}, s), do: {:stop, :normal, s}

  def handle_info({:EXIT, pid, why}, %{work: pid} = s) when why != :normal,
    do: finish(s, {:failed, "files: #{inspect(why, limit: 5)}"})

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def handle_cast(:stop, s), do: {:stop, :normal, s}

  def handle_cast({:pause, pause?}, s) do
    if s.port && pause? != s.paused, do: Port.command(s.port, if(pause?, do: "pause\n", else: "resume\n"))
    {:noreply, %{s | paused: pause?}}
  end

  @impl true
  def terminate(_, s) do
    # Closing the port makes pool-helper kill the program and everything it started.
    if s.port && Port.info(s.port), do: Port.close(s.port)
    remove(s.out, 10)
  end

  defp remove(dir, tries) do
    with {:error, _, _} when tries > 0 <- File.rm_rf(dir) do
      Process.sleep(200)
      remove(dir, tries - 1)
    end
  end

  defp finish(s, result) do
    tell(s, result)
    {:stop, :normal, s}
  end

  defp tell(s, what), do: send(s.spec.queue, {:job, s.spec.key, what})
  defp now, do: System.monotonic_time(:millisecond)

  defp last_words(log) do
    case log |> Enum.reject(&(&1 =~ ~r/^\s*$|leaked at exit|^WARNING|^\s+at: /)) |> Enum.take(3) |> Enum.reverse() do
      [] -> ""
      lines -> ": " <> Enum.join(lines, " | ")
    end
  end
end
