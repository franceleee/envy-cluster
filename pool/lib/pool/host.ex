defmodule Pool.Host do
  @moduledoc """
  This PC as a place to work. Every 2 seconds it reads how busy the PC is, decides what the pool may use of it (Pool.Policy),
  and pauses jobs that are in the way. That works the same whoever hands out the work, and also when nobody does.

  Every PC in the pool gets the report. Jobs are taken only from the PC that hands out the work now (`lead`).
  """
  use GenServer
  alias Pool.Policy

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def version, do: unquote(Mix.Project.config()[:version])

  @impl true
  def init(_) do
    # Left by one before this, which knew more about them.
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Pool.Jobs), is_pid(pid), do: GenServer.cast(pid, :stop)
    port = Port.open({:spawn_executable, Pool.Config.helper()}, [:binary, :exit_status, :hide, {:line, 1024}, args: ["load"]])
    keys()
    {:ok, %{port: port, tools: Pool.Config.tools() |> Map.keys(), lead: nil, jobs: [], policy: Policy.new()}}
  end

  @impl true
  def handle_call({:start, spec, lead}, _, s) do
    with true <- lead == s.lead, {:ok, pid} <- DynamicSupervisor.start_child(Pool.Jobs, {Pool.Job, spec}) do
      job = %{key: spec.key, pid: pid, ref: Process.monitor(pid), cores: spec.needs.cores, gpu: spec.needs.gpu, paused: false}
      {:reply, :ok, %{s | jobs: s.jobs ++ [job]}}
    else
      false -> {:reply, {:error, :other_lead}, s}
      {:error, why} -> {:reply, {:error, why}, s}
    end
  end

  @impl true
  def handle_cast({:lead, name}, s), do: {:noreply, %{s | lead: name}}

  def handle_cast({:stop, key}, s) do
    for %{key: ^key, pid: pid} <- s.jobs, do: GenServer.cast(pid, :stop)
    {:noreply, s}
  end

  @impl true
  def handle_info({port, {:data, {:eol, "L " <> line}}}, %{port: port} = s) do
    r = parse(line)
    me = Pool.Config.get().nodes[Pool.Config.me()]
    policy = Policy.update(s.policy, r)
    may = Policy.may(policy, r, me.gpu_slots, me.battery_min)
    {policy, wait} = Policy.pause(policy, may, s.jobs)

    jobs =
      for j <- s.jobs do
        paused = j.key in wait
        if paused != j.paused, do: GenServer.cast(j.pid, {:pause, paused})
        %{j | paused: paused}
      end

    Pool.Usage.sample(r, length(jobs), may.cores)
    report = Map.merge(r, %{tools: s.tools, may: may, lead: s.lead, who: who(), jobs: Map.new(jobs, &{&1.key, &1.paused})})
    for n <- [node() | Node.list()], do: GenServer.cast({Pool.Queue, n}, {:report, Pool.Config.me(), report})
    {:noreply, %{s | policy: policy, jobs: jobs}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = s), do: {:stop, {:load_helper_ended, code}, s}
  def handle_info({:DOWN, ref, _, _, _}, s), do: {:noreply, %{s | jobs: Enum.reject(s.jobs, &(&1.ref == ref))}}
  def handle_info(_, s), do: {:noreply, s}

  # For a PC that cluster.json does not describe yet.
  defp who do
    {:ok, name} = :inet.gethostname()
    %{hostname: to_string(name), cpu: System.get_env("POOL_CPU")}
  end

  @doc ~S'"cpu=12 idle=30" to %{cpu: 12, idle: 30}'
  def parse(line) do
    for pair <- String.split(line), [k, v] = String.split(pair, "=", parts: 2), into: %{} do
      # The name of a program, all others are numbers.
      if k == "top", do: {:top, URI.decode(v)}, else: {String.to_existing_atom(k), String.to_integer(v)}
    end
  end

  # The names pool-helper uses. Mentioned here so that they exist as atoms.
  def keys, do: ~w(cpu user_cpu gpu user_gpu ram_free ram_total idle full ac battery cores own_ram cpu_temp gpu_temp top_cpu sound)a
end
