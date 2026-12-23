defmodule Pool.MeshTest do
  # Three PCs in one: each has its own queue. The test plays the network between them and the jobs on them.
  use ExUnit.Case
  alias Pool.Queue

  defmodule World do
    use GenServer

    @power %{"a" => 12, "b" => 8, "c" => 16}
    def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
    def set(change), do: GenServer.call(__MODULE__, {:set, change})
    def get, do: GenServer.call(__MODULE__, :get)

    def init(_) do
      :timer.send_interval(100, :report)
      # on: the PCs that work. apart: pairs that cannot reach each other. runs: what was started, where.
      {:ok, %{on: [], apart: [], lead: %{}, jobs: %{}, runs: [], cores: %{}, takes: 300}}
    end

    def handle_call({:set, change}, _, s) do
      new = Map.merge(s, Map.new(change))

      for x <- Map.keys(@power), y <- Map.keys(@power), x != y, reach?(s, x, y) and not reach?(new, x, y), y in new.on do
        send(:"q_#{y}", {:nodedown, :"#{x}@127.0.0.1"})
      end

      # What ran on a PC that is off is gone.
      {:reply, :ok, %{new | jobs: Map.filter(new.jobs, fn {_, j} -> j.pc in new.on end)}}
    end

    def handle_call(:get, _, s), do: {:reply, s, s}

    def handle_call({:launch, pc, spec, lead}, _, s) do
      cond do
        not reach?(s, lead, pc) ->
          {:reply, {:error, :noconnection}, s}

        s.lead[pc] != lead ->
          {:reply, {:error, :other_lead}, s}

        true ->
          Process.send_after(self(), {:ended, pc, spec.key}, s.takes)
          job = %{pc: pc, cores: spec.needs.cores}
          {:reply, :ok, %{s | jobs: Map.put(s.jobs, {pc, spec.key}, job), runs: [{pc, lead, spec.key} | s.runs]}}
      end
    end

    def handle_cast({:post, from, to, what}, s) do
      if reach?(s, from, to), do: GenServer.cast(:"q_#{to}", what)
      {:noreply, s}
    end

    def handle_cast({:host, from, to, what}, s) do
      if reach?(s, from, to) do
        case what do
          {:lead, who} -> {:noreply, put_in(s.lead[to], who)}
          {:stop, key} -> {:noreply, %{s | jobs: Map.delete(s.jobs, {to, key})}}
        end
      else
        {:noreply, s}
      end
    end

    def handle_info(:report, s) do
      for pc <- s.on, to <- s.on, reach?(s, pc, to) do
        jobs = for {{^pc, key}, _} <- s.jobs, into: %{}, do: {key, false}
        cores = s.cores[pc] || 3
        may = %{mode: :free, cores: cores, limit: cores, gpu: 0, ram: 8000}
        report = %{cores: @power[pc], ram_total: 16000, tools: [], jobs: jobs, lead: s.lead[pc], may: may}
        GenServer.cast(:"q_#{to}", {:report, pc, report})
      end

      {:noreply, s}
    end

    def handle_info({:ended, pc, key}, s) do
      if s.jobs[{pc, key}], do: GenServer.cast(:"q_#{pc}", {:job, key, {:done, [], 0.3}})
      {:noreply, %{s | jobs: Map.delete(s.jobs, {pc, key})}}
    end

    defp reach?(s, x, y), do: x in s.on and y in s.on and (x == y or Enum.sort([x, y]) not in s.apart)
  end

  setup do
    dir = Path.expand("envy-pool-mesh-#{System.unique_integer([:positive])}", System.tmp_dir!())
    File.mkdir_p!(Path.join(dir, "tasks"))
    File.mkdir_p!(Path.join(dir, "project"))
    type = %{name: "t", files: [], run: ["x", "{item}"], needs: %{cores: 1, ram_mb: 100}}
    File.write!(Path.join(dir, "tasks/t.json"), Jason.encode!(type))

    finish =
      Map.merge(type, %{name: "f", result: "{project}/sub/{name}.txt", finish: ["cmd.exe", "/d", "/c", "echo made>{result}"]})

    File.write!(Path.join(dir, "tasks/f.json"), Jason.encode!(finish))

    nodes =
      Map.new(
        ["a", "b", "c"],
        &{&1, %{name: &1, hostname: &1, cpu: "", port: 1, gpu_slots: 0, gpu_gb: 0, thirst: 0, online: true}}
      )

    Pool.Config.put(%{me: "a", web_port: 0, tools: %{}, env: %{}, nodes: nodes, home: dir})
    start_supervised!(World)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp on(c, pc, wait \\ 300) do
    w = World.get()
    World.set(on: [pc | w.on])

    launch = fn node, spec, lead, queue ->
      spawn(fn -> send(queue, {:launched, spec.key, node, GenServer.call(World, {:launch, node, spec, lead})}) end)
    end

    options = [
      name: :"q_#{pc}",
      me: pc,
      wait: wait,
      unwell_after: 500,
      file: Path.join(c.dir, "#{pc}.bin"),
      launch: launch,
      post: fn to, what -> GenServer.cast(World, {:post, pc, to, what}) end,
      host: fn to, what -> GenServer.cast(World, {:host, pc, to, what}) end
    ]

    start_supervised!(%{id: pc, start: {Queue, :start_link, [options]}, restart: :temporary})
  end

  defp off(pc) do
    w = World.get()
    World.set(on: w.on -- [pc])
    stop_supervised!(pc)
  end

  defp view(pc), do: Queue.view(:"q_#{pc}")
  defp leads(pcs), do: pcs |> Enum.map(&view(&1).lead) |> Enum.uniq()

  defp until(what, seconds \\ 15) do
    Enum.find_value(1..(seconds * 20), fn _ -> what.() || (Process.sleep(50) && nil) end) || flunk("that took too long")
  end

  defp together(pcs), do: until(fn -> match?([lead] when lead != nil, leads(pcs)) and hd(leads(pcs)) end)

  defp submit(c, pc, n, type \\ "t") do
    order = %{"type" => type, "name" => "job", "project" => Path.join(c.dir, "project"), "items" => Enum.map(1..n, &"#{pc}#{&1}")}
    {:ok, id} = Queue.submit(order, :"q_#{pc}")
    id
  end

  defp batch(pc, id), do: Enum.find(view(pc).batches, &(&1.id == id))
  defp done?(pcs, id), do: Enum.all?(pcs, &match?(%{status: :done}, batch(&1, id)))

  test "three PCs find one lead, share work from two of them, and all know how it ended", c do
    for pc <- ["a", "b", "c"], do: on(c, pc)
    lead = together(["a", "b", "c"])
    one = submit(c, "a", 12)
    two = submit(c, "b", 12)
    until(fn -> done?(["a", "b", "c"], one) and done?(["a", "b", "c"], two) end)
    runs = World.get().runs
    assert length(runs) == 24
    assert runs |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort() == ["a", "b", "c"]
    assert Enum.all?(runs, &(elem(&1, 1) == lead))
  end

  test "when the lead disappears the most capable one goes on, and running jobs elsewhere are not disturbed", c do
    for pc <- ["a", "b", "c"], do: on(c, pc)
    lead = together(["a", "b", "c"])
    World.set(takes: 1500)
    [from | _] = left = ["a", "b", "c"] -- [lead]
    id = submit(c, from, 14)
    until(fn -> map_size(World.get().jobs) == 9 end)
    before = World.get().runs
    off(lead)
    assert together(left) == Enum.max_by(left, &%{"a" => 12, "b" => 8, "c" => 16}[&1])
    until(fn -> done?(left, id) end)
    runs = World.get().runs
    kept = Enum.count(before, &(elem(&1, 0) != lead))
    assert kept == 6
    # Only what ran on the lost PC was started a second time.
    assert length(runs) == 14 + 3

    # It comes back, and gets to know what happened without it.
    on(c, lead)
    together(["a", "b", "c"])
    until(fn -> done?([lead], id) end)
    assert length(World.get().runs) == 17
  end

  test "the PC where work was handed in disappears, and gets the result when it is back", c do
    for pc <- ["a", "b"], do: on(c, pc)
    together(["a", "b"])
    World.set(takes: 1000)
    id = submit(c, "b", 8, "f")
    until(fn -> batch("a", id) end)
    until(fn -> map_size(World.get().jobs) == 6 end)
    off("b")
    until(fn -> done?(["a"], id) end)
    made = Path.join(c.dir, "project/sub/job.txt")
    assert batch("a", id).owed
    refute File.exists?(made)
    on(c, "b")
    until(fn -> done?(["b"], id) and not batch("b", id).owed end)
    assert File.read!(made) =~ "made"
    assert Path.expand(batch("a", id).result) == Path.expand(made)
  end

  test "PCs that lose sight of each other both go on, and make one list of it afterwards", c do
    for pc <- ["a", "b"], do: on(c, pc)
    together(["a", "b"])
    World.set(takes: 600)
    one = submit(c, "a", 10)
    until(fn -> batch("b", one) end)
    World.set(apart: [["a", "b"]])
    until(fn -> leads(["a", "b"]) |> Enum.sort() == ["a", "b"] end)
    two = submit(c, "b", 4)
    three = submit(c, "a", 4)
    Process.sleep(700)
    World.set(apart: [])
    together(["a", "b"])
    until(fn -> Enum.all?([one, two, three], &done?(["a", "b"], &1)) end)
  end

  test "the lead passes the work on when its owner needs the whole PC", c do
    for pc <- ["a", "b"], do: on(c, pc)
    lead = together(["a", "b"])
    [other] = ["a", "b"] -- [lead]
    World.set(cores: %{lead => 0})
    until(fn -> leads(["a", "b"]) == [other] end)
    id = submit(c, lead, 3)
    until(fn -> done?(["a", "b"], id) end)
    assert World.get().runs |> Enum.map(&elem(&1, 0)) |> Enum.uniq() == [other]
  end

  test "work handed in while nobody leads yet is not lost", c do
    on(c, "a", 1500)
    id = submit(c, "a", 2)
    on(c, "b", 1500)
    until(fn -> done?(["a", "b"], id) end)
  end

  test "PCs come and go at random and all work gets done", c do
    :rand.seed(:exsss, {1, 2, ExUnit.configuration()[:seed]})
    for pc <- ["a", "b", "c"], do: on(c, pc)
    World.set(takes: 200)

    ids =
      for n <- 1..14 do
        w = World.get()
        gone = ["a", "b", "c"] -- w.on
        pc = Enum.random(["a", "b", "c"])

        cond do
          pc in gone -> on(c, pc)
          gone == [] -> off(pc)
          true -> World.set(apart: Enum.random([[], [["a", "b"]], [["b", "c"]], [["a", "c"]]]))
        end

        Process.sleep(Enum.random(50..900))
        if rem(n, 3) == 0, do: submit(c, Enum.random(World.get().on), Enum.random(1..12))
      end
      |> Enum.filter(& &1)

    World.set(apart: [])
    for pc <- ["a", "b", "c"] -- World.get().on, do: on(c, pc)
    together(["a", "b", "c"])
    until(fn -> Enum.all?(ids, &done?(["a", "b", "c"], &1)) end, 40)
  end
end
