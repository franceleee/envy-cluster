defmodule Pool.Load do
  @moduledoc "Reads how busy this PC is from pool-helper, every 2 seconds, and tells the coordinator."
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def version, do: unquote(Mix.Project.config()[:version])

  @impl true
  def init(_) do
    port = Port.open({:spawn_executable, Pool.Config.helper()}, [:binary, :exit_status, :hide, {:line, 1024}, args: ["load"]])
    {:ok, %{port: port, tools: Pool.Config.tools() |> Map.keys()}}
  end

  @impl true
  def handle_info({port, {:data, {:eol, "L " <> line}}}, %{port: port} = s) do
    report = line |> parse() |> Map.put(:tools, s.tools)
    main = Pool.Config.node_name(Pool.Config.get().main)
    GenServer.cast({Pool.Queue, main}, {:report, Pool.Config.me(), report})
    {:noreply, s}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = s), do: {:stop, {:load_helper_ended, code}, s}
  def handle_info(_, s), do: {:noreply, s}

  @doc ~S'"cpu=12 idle=30" to %{cpu: 12, idle: 30}'
  def parse(line) do
    for pair <- String.split(line), [k, v] = String.split(pair, "=", parts: 2), into: %{} do
      {String.to_existing_atom(k), String.to_integer(v)}
    end
  end

  # The names pool-helper uses. Mentioned here so that they exist as atoms.
  def keys, do: ~w(cpu user_cpu gpu user_gpu ram_free ram_total idle full ac battery cores)a
end
