defmodule Pool.Link do
  @moduledoc """
  Keeps one worker connected: opens the SSH tunnel, starts the service there if it does not answer, and joins it.
  Whatever breaks, it begins again after a few seconds.
  """
  use GenServer
  require Logger

  @retry 5_000

  def child_spec(name), do: %{id: {__MODULE__, name}, start: {__MODULE__, :start_link, [name]}}
  def start_link(name), do: GenServer.start_link(__MODULE__, name)

  @impl true
  def init(name) do
    Process.flag(:trap_exit, true)
    :net_kernel.monitor_nodes(true)
    send(self(), :try)
    {:ok, %{name: name, node: Pool.Config.node_name(name), tunnel: nil, tries: 0, starting: nil}}
  end

  @impl true
  def handle_info(:try, s) do
    # A tunnel that leads nowhere for a minute is replaced.
    s = if s.tries > 0 and rem(s.tries, 12) == 0, do: close_tunnel(s), else: s
    s = if s.tunnel, do: s, else: open_tunnel(s)

    cond do
      s.node in Node.list() ->
        {:noreply, %{s | tries: 0}}

      Node.connect(s.node) == true ->
        # Newer than this or older: the message formats could differ.
        case :erpc.call(s.node, Pool.Load, :version, [], 5_000) do
          v when v == unquote(Mix.Project.config()[:version]) -> say(s, :connected)
          other -> say(s, "has version #{other}: run install.ps1")
        end

        {:noreply, %{s | tries: 0}}

      true ->
        # The tunnel needs a moment. After that nobody is home: start the service, and again every minute.
        s = if rem(s.tries, 12) == 1, do: start_agent(s), else: s
        Process.send_after(self(), :try, @retry)
        {:noreply, %{s | tries: s.tries + 1}}
    end
  rescue
    e ->
      Logger.warning("link to #{s.name}: #{Exception.message(e)}")
      Process.send_after(self(), :try, @retry)
      {:noreply, s}
  end

  def handle_info({:nodedown, node}, %{node: node} = s) do
    Logger.info("#{s.name} dropped out")
    # The tunnel may still look fine when the other side is long gone.
    s = close_tunnel(s)
    Process.send_after(self(), :try, 1_000)
    {:noreply, %{s | tries: 0}}
  end

  def handle_info({port, {:data, {_, "O " <> text}}}, %{tunnel: port} = s) do
    unless text =~ ~r/^\*\*|^\s*$/ do
      Logger.info("ssh #{s.name}: #{text}")
      say(s, text)
    end

    {:noreply, s}
  end

  def handle_info({port, {:exit_status, _}}, %{tunnel: port} = s) do
    # Closes the connection at once instead of waiting for the heartbeat to be missed.
    if s.node in Node.list(), do: Node.disconnect(s.node), else: Process.send_after(self(), :try, @retry)
    {:noreply, %{s | tunnel: nil}}
  end

  def handle_info({ref, {out, code}}, %{starting: ref} = s) do
    Process.demonitor(ref, [:flush])
    if code != 0, do: say(s, "could not start the service: " <> String.slice(String.trim(out), -200, 200))
    {:noreply, %{s | starting: nil}}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{starting: ref} = s), do: {:noreply, %{s | starting: nil}}
  def handle_info(_, s), do: {:noreply, s}

  defp say(s, what), do: Pool.Queue.link(s.name, what)

  defp close_tunnel(%{tunnel: nil} = s), do: s

  defp close_tunnel(s) do
    if Port.info(s.tunnel), do: Port.close(s.tunnel)
    %{s | tunnel: nil}
  end

  defp open_tunnel(s) do
    port = Pool.Config.get().nodes[s.name].port
    ssh = System.find_executable("ssh") || raise "ssh was not found"
    # A dead connection is noticed after 15 seconds. Pool-helper ends ssh together with this service.
    options =
      ~w(-N -T -o BatchMode=yes -o ConnectTimeout=8 -o ExitOnForwardFailure=yes -o ServerAliveInterval=5 -o ServerAliveCountMax=3)

    args = ["run", "--", ssh] ++ options ++ ["-L", "127.0.0.1:#{port}:127.0.0.1:#{port}", s.name]
    %{s | tunnel: Port.open({:spawn_executable, Pool.Config.helper()}, [:binary, :exit_status, :hide, {:line, 4096}, args: args])}
  end

  defp start_agent(%{starting: nil} = s) do
    ssh = System.find_executable("ssh")

    task =
      Task.Supervisor.async_nolink(Pool.Tasks, fn ->
        System.cmd(ssh, ["-n", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", s.name, ~s(schtasks /run /tn "Envy Pool")],
          stderr_to_stdout: true
        )
      end)

    %{s | starting: task.ref}
  end

  defp start_agent(s), do: s
end
