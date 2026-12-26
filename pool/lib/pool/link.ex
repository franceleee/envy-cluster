defmodule Pool.Link do
  @moduledoc """
  Keeps this PC connected with one other: opens an SSH tunnel to it and joins it. Every PC has one of these for each other PC.

  One connection carries both directions, so one side is enough. The one with the lower port goes first, the other one tries
  when that does not work for a while: maybe only that side can reach the first. Whatever breaks, it begins again after seconds.

  A pool that is not running there is started, unless somebody stopped it by hand.
  """
  use GenServer
  require Logger

  @retry 4_000
  # Tries to leave to the other side.
  @patience 4

  def child_spec(name), do: %{id: {__MODULE__, name}, start: {__MODULE__, :start_link, [name]}}
  def start_link(name), do: GenServer.start_link(__MODULE__, name)

  @impl true
  def init(name) do
    Process.flag(:trap_exit, true)
    :net_kernel.monitor_nodes(true)
    %{nodes: nodes, me: me} = Pool.Config.get()
    send(self(), :try)

    {:ok,
     %{
       name: name,
       pc: nodes[name],
       node: Pool.Config.node_name(name),
       ssh: ssh(),
       # One that cannot be reached, because nobody knows where it is, always goes first itself.
       first?: nodes[me].ip == nil or nodes[me].port < nodes[name].port,
       tunnel: nil,
       mine: false,
       tries: 0,
       # How often it found the PC on, but not its pool.
       knocks: 0,
       starting: nil
     }}
  end

  @impl true
  def handle_info(:try, s) do
    cond do
      s.node in Node.list() -> {:noreply, s}
      not s.first? and s.tries < @patience -> again(s)
      # Off or asleep. Asking costs nothing, starting ssh does.
      not awake?(s.pc.ip) -> s |> close_tunnel() |> again()
      true -> s |> tunnel() |> join()
    end
  rescue
    e ->
      Logger.warning("link to #{s.name}: #{Exception.message(e)}")
      again(s)
  end

  def handle_info({:nodeup, node}, %{node: node} = s) do
    # The other side was first. This side's tunnel is of no use then.
    s = if s.mine, do: s, else: close_tunnel(s)
    say(s, :connected)
    {:noreply, %{s | tries: 0, knocks: 0}}
  end

  def handle_info({:nodedown, node}, %{node: node} = s) do
    Logger.info("#{s.name} dropped out")
    # The tunnel may still look fine when the other side is long gone.
    s = close_tunnel(s)
    Process.send_after(self(), :try, 500)
    {:noreply, %{s | tries: 0, mine: false}}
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
    if s.mine and s.node in Node.list(), do: Node.disconnect(s.node)
    {:noreply, %{s | tunnel: nil}}
  end

  def handle_info({ref, {out, code}}, %{starting: ref} = s) do
    Process.demonitor(ref, [:flush])
    if code != 0, do: say(s, "could not start the pool there: " <> String.slice(String.trim(out), -200, 200))
    {:noreply, %{s | starting: nil}}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{starting: ref} = s), do: {:noreply, %{s | starting: nil}}
  def handle_info(_, s), do: {:noreply, s}

  # A PC that joined with an invitation has its own key and addresses for this, apart from the user's own.
  defp ssh do
    own = Pool.Config.data("ssh/config")
    if File.exists?(own), do: ["-F", own], else: []
  end

  # The one of Windows. Git brings another, which reads settings and keys in its own way.
  defp program do
    windows = Path.join(System.get_env("SystemRoot", "C:/Windows"), "System32/OpenSSH/ssh.exe")
    if File.exists?(windows), do: windows, else: System.find_executable("ssh")
  end

  defp say(s, what), do: Pool.Queue.link(s.name, what)

  defp again(s) do
    Process.send_after(self(), :try, @retry)
    {:noreply, %{s | tries: s.tries + 1}}
  end

  defp join(s) do
    if Node.connect(s.node) == true do
      local = Pool.Host.version()

      case version(s.node) do
        ^local ->
          {:noreply, %{s | mine: true}}

        other ->
          # Newer than this or older: they would misunderstand each other.
          say(s, "has version #{other || "0.1"}, this PC #{local}: run install.ps1")
          Node.disconnect(s.node)
          again(s)
      end
    else
      # The tunnel needs a moment. After that nobody is home: start the pool there, and again every minute.
      s = %{s | knocks: s.knocks + 1}
      s = if rem(s.knocks, 15) == 3, do: start_there(s), else: s
      again(s)
    end
  end

  defp version(node) do
    :erpc.call(node, Pool.Host, :version, [], 5_000)
  catch
    _, _ -> nil
  end

  defp awake?(nil), do: false

  defp awake?(ip) do
    case :gen_tcp.connect(to_charlist(ip), 22, [], 1_500) do
      {:ok, socket} -> :gen_tcp.close(socket) == :ok
      _ -> false
    end
  end

  defp close_tunnel(%{tunnel: nil} = s), do: s

  defp close_tunnel(s) do
    if Port.info(s.tunnel), do: Port.close(s.tunnel)
    %{s | tunnel: nil}
  end

  # One that leads nowhere for a minute is replaced.
  defp tunnel(s) do
    s = if s.knocks > 0 and rem(s.knocks, 15) == 0, do: close_tunnel(s), else: s
    if s.tunnel, do: s, else: open_tunnel(s)
  end

  defp open_tunnel(s) do
    port = s.pc.port
    ssh = program() || raise "ssh was not found"
    # A dead connection is noticed after 15 seconds. Pool-helper ends ssh together with the pool.
    options =
      ~w(-N -T -o BatchMode=yes -o ConnectTimeout=8 -o ExitOnForwardFailure=yes -o ServerAliveInterval=5 -o ServerAliveCountMax=3)

    args = ["run", "--", ssh] ++ s.ssh ++ options ++ ["-L", "127.0.0.1:#{port}:127.0.0.1:#{port}", s.pc.ssh]
    port = Port.open({:spawn_executable, Pool.Config.helper()}, [:binary, :exit_status, :hide, {:line, 4096}, args: args])
    %{s | tunnel: port}
  end

  # Both shells ssh can have there understand this, cmd.exe does not.
  defp start_there(%{starting: nil, pc: %{home: home}} = s) when is_binary(home) do
    ssh = program()
    order = ~s(if (-not (Test-Path '#{home}/data/stopped'\)\) { schtasks /run /tn 'Envy Pool' })

    task =
      Task.Supervisor.async_nolink(Pool.Tasks, fn ->
        System.cmd(ssh, s.ssh ++ ["-n", "-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=8", s.pc.ssh, order], stderr_to_stdout: true)
      end)

    %{s | starting: task.ref}
  end

  defp start_there(s), do: s
end
