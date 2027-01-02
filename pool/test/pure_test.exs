defmodule Pool.PureTest do
  use ExUnit.Case, async: true
  alias Pool.{Host, Merge, Plan, Policy, Type}

  @quiet %{
    cpu: 5,
    user_cpu: 5,
    gpu: 0,
    user_gpu: 0,
    ram_free: 8000,
    ram_total: 16000,
    idle: 600,
    full: 0,
    ac: 1,
    battery: 100,
    cores: 8
  }
  defp after_reports(list, cores \\ 8, battery_min \\ nil) do
    reports = Enum.map(list, &Map.merge(%{@quiet | cores: cores}, &1))
    Policy.may(Enum.reduce(reports, Policy.new(), &Policy.update(&2, &1)), List.last(reports), 2, battery_min)
  end

  test "what is free of a PC that nobody uses is used" do
    assert %{mode: :free, cores: 7, gpu: 2, ram: 6500, used: nil} = after_reports([%{user_cpu: 2}])
    assert %{mode: :battery, cores: 0, limit: 0, gpu: 0} = after_reports([%{ac: 0}])
    assert %{mode: :free, cores: 7, gpu: 2} = after_reports([%{ac: 0, battery: 55, user_cpu: 2}], 8, 30)
    assert %{mode: :battery, cores: 0, limit: 0, gpu: 0} = after_reports([%{ac: 0, battery: 25}], 8, 30)
    assert after_reports([%{ram_free: 1000}]).ram == 0
  end

  test "a PC that somebody uses is left alone, whichever it is" do
    assert %{mode: :light, cores: 0, gpu: 0, gentle: 6, used: "you are using it"} = after_reports([%{user_cpu: 2, idle: 170}])
    assert %{cores: 7, used: nil} = after_reports([%{user_cpu: 2, idle: 181}])
    # A game or a render has all of it, also when its owner is away.
    assert %{cores: 0, gentle: 0, limit: 0, used: "a full screen app" <> _} = after_reports([%{full: 1}])
    render = List.duplicate(%{user_cpu: 60}, 5)
    assert %{cores: 0, gentle: 0, used: "a heavy program" <> _} = after_reports(render)
    assert %{cores: 0, used: "a heavy program" <> _} = after_reports(List.duplicate(%{user_gpu: 70}, 5))
    # A short peak is not a render.
    assert %{used: nil} = after_reports(Enum.take(render, 2))
    assert %{used: nil, cores: cores} = after_reports(render ++ List.duplicate(%{user_cpu: 2}, 12))
    assert cores >= 6
  end

  test "who listens to something uses the PC, also in a quiet part" do
    music = [%{sound: 1}]
    assert %{cores: 0, used: "it is playing sound"} = after_reports(music ++ List.duplicate(%{sound: 0}, 20))
    assert %{used: nil} = after_reports(music ++ List.duplicate(%{sound: 0}, 31))
  end

  test "load by the pool itself does not count" do
    assert after_reports(List.duplicate(%{cpu: 100, user_cpu: 2, gpu: 100, user_gpu: 1}, 10)).cores == 7
  end

  defp job(key, more \\ %{}), do: Map.merge(%{key: key, cores: 2, gpu: false, paused: false}, more)

  test "running jobs are paused only when they stay in the way, the newest first, and go on later" do
    jobs = [job("1"), job("2"), job("3")]
    may = %{mode: :light, cores: 2, limit: 4, gpu: 1}
    {p, []} = Policy.pause(Policy.new(), may, jobs)
    {p, []} = Policy.pause(p, may, jobs)
    {p, ["3"]} = Policy.pause(p, may, jobs)
    jobs = [job("1"), job("2"), job("3", %{paused: true})]
    {p, ["3"]} = Policy.pause(p, may, jobs)
    assert {_, []} = Policy.pause(p, %{may | cores: 6}, jobs)
  end

  test "on battery everything waits at once, and a heavy game stops only the jobs that need graphics" do
    assert {_, ["2", "1"]} = Policy.pause(Policy.new(), %{mode: :battery, cores: 0, limit: 0, gpu: 0}, [job("1"), job("2")])
    p = %{Policy.new() | over: 2}
    assert {_, ["1"]} = Policy.pause(p, %{mode: :light, cores: 8, limit: 8, gpu: 0}, [job("1", %{gpu: true}), job("2")])
  end

  test "when somebody starts to use the PC, heavy jobs stop and small ones may end, but not under a game" do
    jobs = [job("big", %{cores: 4}), job("small"), job("picture", %{gpu: true})]
    p = %{Policy.new() | over: 2}
    typing = %{mode: :light, cores: 0, limit: 6, gentle: 6, gpu: 0, used: "you are using it"}
    assert {_, ["picture", "big"]} = Policy.pause(p, typing, jobs)
    assert {_, ["picture", "small", "big"]} = Policy.pause(p, %{typing | limit: 0, gentle: 0}, jobs)
    # And they stay so while it lasts.
    waiting = Enum.map(jobs, &%{&1 | paused: &1.key != "small"})
    assert {_, ["picture", "big"]} = Policy.pause(Policy.new(), typing, waiting)
  end

  defp task(id, opts \\ []) do
    needs = Map.merge(%{cores: 2, ram_mb: 1000, gpu: false, tools: []}, Map.new(opts[:needs] || []))

    %{
      id: id,
      home: opts[:home] || "a",
      type: "t",
      needs: needs,
      avoid: opts[:avoid] || [],
      unable: opts[:unable] || [],
      cache: opts[:cache]
    }
  end

  defp pc(name, opts \\ []) do
    free = %{name: name, cores: 8, total: 8, ram: 8000, gpu: 1, gpu_slots: 1, tools: ["godot"], cache: %{}, own: %{}, thirst: 0}
    Map.merge(free, Map.new(opts))
  end

  test "work is spread and never more than fits" do
    picks = Plan.assign(for(i <- 1..10, do: task(i)), [pc("a"), pc("b", cores: 4)], %{})
    assert length(picks) == 6
    assert Enum.frequencies_by(picks, &elem(&1, 1)) == %{"a" => 4, "b" => 2}
  end

  test "memory, graphics and programs are respected" do
    assert Plan.assign([task(1, needs: [ram_mb: 9000])], [pc("a")], %{}) == []
    assert [{1, "b"}] = Plan.assign([task(1, needs: [gpu: true])], [pc("a", gpu: 0), pc("b")], %{})
    assert Plan.assign([task(1, needs: [tools: ["blender"]])], [pc("a")], %{}) == []
    gpu = for i <- 1..3, do: task(i, needs: [gpu: true])
    assert length(Plan.assign(gpu, [pc("a")], %{})) == 1
  end

  test "the faster PC goes first" do
    assert [{1, "b"}] = Plan.assign([task(1)], [pc("a"), pc("b")], %{{"t", "a"} => 9.0, {"t", "b"} => 3.0})
  end

  # The three PCs as they are, with the electricity that was measured.
  defp three(opts \\ []) do
    for {name, o} <- [
          main: [cores: 11, total: 12, watts: 20],
          worker: [cores: 7, total: 8, watts: 18],
          desktop: [cores: 11, total: 12, watts: 45, thirst: 1, gpu_gb: 8]
        ],
        do: pc(to_string(name), Keyword.merge(o, opts[name] || []))
  end

  @as_fast %{{"t", "main"} => 10.0, {"t", "worker"} => 8.0, {"t", "desktop"} => 10.0}
  @in_use [cores: 0, gpu: 0, open: false]

  defp who(tasks, pcs, seconds \\ @as_fast, worn \\ %{}), do: tasks |> Plan.assign(pcs, seconds, worn) |> Enum.map(&elem(&1, 1))

  test "the fastest PC does not win by being the fastest, but by using the least electricity" do
    fast = %{@as_fast | {"t", "desktop"} => 6.0}
    refute "desktop" in who([task(1)], three(), fast)
    # So much faster that it uses less: then it is the better one.
    faster = %{@as_fast | {"t", "desktop"} => 2.0}
    assert [{1, "desktop", "uses the least electricity for this"}] = Plan.decide([task(1)], three(), faster)
  end

  test "the desktop never takes work that a laptop could do, without one of the reasons" do
    reasons = [
      "uses the least electricity for this",
      "only this PC can do it",
      "the more economical PCs are in use",
      "the more economical PCs are full",
      "it failed on the others",
      "the other PCs are off"
    ]

    for n <- 1..12, usual <- [5, 60, 900], main <- [[], [cores: 1], @in_use], worker <- [[], [cores: 1], @in_use] do
      tasks = for i <- 1..n, do: Map.put(task(i), :usual, usual)
      picks = Plan.decide(tasks, three(main: main, worker: worker), @as_fast)
      for {_, "desktop", why} <- picks, do: assert(why in reasons)
      free? = main == [] or worker == []
      if free?, do: refute(elem(hd(picks), 1) == "desktop")
      # Small work waits a moment for a laptop, even if both are full now.
      if usual == 5 and (main != @in_use or worker != @in_use), do: refute(Enum.any?(picks, &(elem(&1, 1) == "desktop")))
    end
  end

  test "much work for full laptops does not wait: the desktop helps" do
    many = for i <- 1..20, do: Map.put(task(i), :usual, 300)
    picks = Plan.decide(many, three(), @as_fast)
    assert picks |> Enum.frequencies_by(&elem(&1, 1)) == %{"main" => 5, "worker" => 3, "desktop" => 5}
    assert {_, _, "the more economical PCs are full"} = Enum.find(picks, &(elem(&1, 1) == "desktop"))
    # Neither does little work that is waiting for long already.
    full = three(main: [cores: 0], worker: [cores: 0])
    little = Map.put(task(1), :usual, 5)
    assert [] = Plan.assign([little], full, @as_fast)
    assert [{1, "desktop"}] = Plan.assign([Map.put(little, :waited, 130)], full, @as_fast)
  end

  test "the PC somebody uses is skipped, be it a laptop or the desktop" do
    assert ["worker"] = who([task(1)], three(main: @in_use))
    assert ["main"] = who([task(1)], three(worker: @in_use))
    assert [{1, "desktop", "the more economical PCs are in use"}] = Plan.decide([task(1)], three(main: @in_use, worker: @in_use), @as_fast)
    assert [] = who([task(1)], three(main: @in_use, worker: @in_use, desktop: @in_use))
  end

  test "when somebody uses every PC, small work goes on gently and heavy work waits" do
    gentle = [cores: 3, gpu: 0, open: false, gentle: true]
    pcs = three(main: gentle, worker: gentle, desktop: gentle)
    assert [_] = who([task(1)], pcs)
    assert [] = who([task(1, needs: [cores: 3])], pcs)
    assert [] = who([Map.put(task(1), :usual, 600)], pcs)
  end

  test "work for an NVIDIA card waits for the desktop" do
    cuda = [task(1, needs: [gpu: true, nvidia: true])]
    assert [{1, "desktop", "only this PC can do it"}] = Plan.decide(cuda, three(), @as_fast)
    assert [] = who(cuda, three(desktop: @in_use))
    # Ordinary graphics do not need it.
    refute "desktop" in who([task(1, needs: [gpu: true])], three())
  end

  test "work that needs more memory than a laptop has goes to the desktop" do
    small = [ram: 14_000, ram_total: 14_000]
    pcs = three(main: small, worker: small, desktop: [ram: 40_000, ram_total: 46_000])
    assert [{1, "desktop", "only this PC can do it"}] = Plan.decide([task(1, needs: [ram_mb: 20_000])], pcs, @as_fast)
  end

  test "the PCs that use about as little take turns by how much they worked this week" do
    assert ["worker"] = who([task(1)], three(), @as_fast, %{"main" => 9000, "worker" => 1000})
    assert ["main"] = who([task(1)], three(), @as_fast, %{"main" => 1000, "worker" => 9000})
    # Even when it is the most economical by far, nobody does nearly everything.
    worker = %{@as_fast | {"t", "worker"} => 6.0}
    assert ["worker"] = who([task(1)], three(), worker, %{"main" => 4000, "worker" => 4000, "desktop" => 500})
    assert ["main"] = who([task(1)], three(), worker, %{"main" => 2000, "worker" => 9000})
    # Unless it is the only laptop that is free.
    assert ["worker"] = who([task(1)], three(main: @in_use), worker, %{"main" => 2000, "worker" => 9000})
  end

  test "a PC that got the long pieces does not count as slow" do
    # b took longer because of what it got, but it is faster than usual.
    seconds = %{{"t", "a"} => 5.0, {"t", "b"} => 50.0, {:speed, "t", "a"} => 1.4, {:speed, "t", "b"} => 0.9}
    assert [{1, "b"}] = Plan.assign([task(1)], [pc("a"), pc("b")], seconds)
  end

  test "the longest piece goes first, and a short job before a long one, but not for ever" do
    usual = fn id, s -> Map.put(task(id), :usual, s) end
    one = [usual.({1, 0}, 5), usual.({1, 1}, 90), usual.({1, 2}, nil), usual.({1, 3}, 20)]
    assert Enum.map(Plan.fair(one, []), & &1.id) == [{1, 1}, {1, 2}, {1, 3}, {1, 0}]
    long = for i <- 0..3, do: usual.({1, i}, 1000)
    both = long ++ [usual.({2, 0}, 10)]
    assert hd(Plan.fair(both, [])).id == {2, 0}
    assert hd(Plan.fair(both, [], %{1 => 1100})).id == {1, 0}
  end

  test "work from two PCs takes turns" do
    queued = [task({1, 0}), task({1, 1}), task({1, 2}), task({2, 0}, home: "b"), task({2, 1}, home: "b")]
    assert Enum.map(Plan.fair(queued, []), & &1.home) == ["a", "b", "a", "b", "a"]
    assert Enum.map(Plan.fair(queued, [task({1, 3}), task({1, 4})]), & &1.home) == ["b", "b", "a", "a", "a"]
  end

  test "what is compiled for one copy waits for the jobs with another" do
    x = {"phloem", "x"}
    y = {"phloem", "y"}
    assert [{1, "a"}, {2, "a"}] = Plan.assign([task(1, cache: x), task(2, cache: x), task(3, cache: y)], [pc("a")], %{})
    assert [] = Plan.assign([task(1, cache: x)], [pc("a", cache: %{"phloem" => "y"})], %{})
    # Each PC compiles what was handed in there first.
    pcs = [pc("a", own: %{"phloem" => "x"}), pc("b", own: %{"phloem" => "y"})]
    assert [{1, "a"}, {2, "b"}] = Plan.assign([task(1, cache: x), task(2, cache: y)], pcs, %{})
  end

  defp list(status, tasks, more \\ %{}) do
    tasks = for {i, t} <- tasks, into: %{}, do: {{1, i}, Map.merge(%{status: :queued, turn: 1, fails: 0, by: nil}, Map.new(t))}
    batch = %{status: status, owed: false}
    Map.merge(%{batches: %{1 => batch}, tasks: tasks, seconds: %{}, off: [], events: [], next: 2}, more)
  end

  test "two lists become one, and nothing that was done is done again" do
    a =
      list(:working, %{
        0 => [status: :done, by: "a"],
        1 => [status: :running, turn: 2, by: "a"],
        2 => [turn: 3],
        3 => [status: :running]
      })

    b = list(:working, %{0 => [turn: 5], 1 => [status: :done, by: "b"], 2 => [status: :running, turn: 1], 3 => []}, %{next: 7})

    for m <- [Merge.merge(a, b), Merge.merge(b, a)] do
      assert %{status: :done, by: "a"} = m.tasks[{1, 0}]
      assert %{status: :done, by: "b"} = m.tasks[{1, 1}]
      assert %{status: :queued, turn: 3} = m.tasks[{1, 2}]
      assert %{status: :running} = m.tasks[{1, 3}]
      assert m.next == 7
    end

    over = list(:cancelled, %{0 => [status: :cancelled]})
    assert %{batches: %{1 => %{status: :cancelled}}, tasks: %{{1, 0} => %{status: :cancelled}}} = Merge.merge(a, over)
  end

  test "a retry goes elsewhere, and waits for it, unless there is no other PC" do
    assert [{1, "b"}] = Plan.assign([task(1, avoid: ["a"])], [pc("a"), pc("b")], %{})
    assert Plan.assign([task(1, avoid: ["a"])], [pc("a"), pc("b", cores: 0)], %{}) == []
    assert [{1, "a"}] = Plan.assign([task(1, avoid: ["a"])], [pc("a")], %{})
    assert [{1, "a"}] = Plan.assign([task(1, avoid: ["a", "b"])], [pc("a"), pc("b", cores: 0)], %{})
  end

  test "a PC without the program is left out" do
    assert [{1, "b"}] = Plan.assign([task(1, unable: ["a"])], [pc("a"), pc("b")], %{})
    assert [] = Plan.assign([task(1, unable: ["a"])], [pc("a")], %{})
  end

  test "commands are filled in without ever splitting a value" do
    vars = %{"item" => "a b; c", "outputs" => ["x 1", "y"], "tool:godot" => "G.exe"}
    assert Type.fill(["{tool:godot}", "--x={item}", "{outputs}"], vars) == ["G.exe", "--x=a b; c", "x 1", "y"]
    assert_raise ArgumentError, fn -> Type.fill(["{nope}"], vars) end
  end

  test "parameters are checked" do
    type = %{"params" => %{"cell" => nil, "columns" => 4}}
    assert Type.params(type, %{"cell" => 480}) == {:ok, %{"cell" => "480", "columns" => "4"}}
    assert {:ok, %{"cell" => ["a", "1"]}} = Type.params(type, %{"cell" => ["a", 1]})
    assert {:error, "missing: cell"} = Type.params(type, %{})
    assert {:error, "unknown: x"} = Type.params(type, %{"cell" => 1, "x" => 1})
  end

  test "the task files that ship are complete" do
    for path <- Path.wildcard("tasks/*.json") do
      type = path |> File.read!() |> Jason.decode!() |> Type.check!()
      assert Type.needs(type).cores > 0
    end
  end

  # A hidden desktop hides the window, not the sound.
  test "no game test plays through the speakers" do
    lines =
      for path <- Path.wildcard("tasks/*.{json,ps1}"),
          line <- path |> File.read!() |> String.split("\n"),
          line =~ "res://tests/",
          do: line

    assert length(lines) == 2
    for line <- lines, do: assert(line =~ ~r/--audio-driver"?,? "?Dummy/)
  end

  test "a PC can have its own programs and environment" do
    json = %{
      "pool" => %{"web_port" => 1, "tools" => %{"x" => "all", "y" => "all"}},
      "nodes" => [
        %{"alias" => "a", "pool" => %{"port" => 1, "tools" => %{"y" => "own"}, "env" => %{"E" => "1"}}},
        %{"alias" => "b", "pool" => %{"port" => 2}}
      ]
    }

    assert %{tools: %{"x" => "all", "y" => "own"}, env: %{"E" => "1"}} = Pool.Config.parse(json, "a", "h")
    assert %{tools: %{"y" => "all"}, env: %{}} = Pool.Config.parse(json, "b", "h")
  end

  test "programs for preparing count as needed" do
    type = %{"name" => "t", "files" => [], "run" => ["{tool:a}"], "needs" => %{"cores" => 1, "ram_mb" => 1}}
    prepared = Map.put(type, "prepare", %{"cache" => "c", "run" => ["{tool:b}", "{tool:a}"]})
    assert Type.needs(Type.check!(prepared)).tools |> Enum.sort() == ["a", "b"]
    assert_raise ArgumentError, fn -> Type.check!(Map.put(type, "prepare", %{"run" => ["x"]})) end
  end

  test "a load line is read" do
    Host.keys()
    assert %{cpu: 12, idle: 30} = Host.parse("cpu=12 idle=30")
    assert %{cpu_temp: 71, top: "my game.exe", top_cpu: 40} = Host.parse("cpu_temp=71 top_cpu=40 top=my%20game.exe")
    assert %{top: ""} = Host.parse("top=")
  end
end
