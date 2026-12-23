defmodule Pool.PureTest do
  use ExUnit.Case, async: true
  alias Pool.{Load, Plan, Policy, Type}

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
  defp after_reports(list), do: Enum.reduce(list, Policy.new(), &Policy.update(&2, Map.merge(@quiet, &1))).mode

  test "the mode follows what the owner does" do
    assert after_reports([%{}]) == :free
    assert after_reports([%{idle: 3}]) == :light
    assert after_reports([%{ac: 0}]) == :battery
    assert after_reports([%{full: 1}]) == :busy
  end

  test "a short peak does not count as busy, a long one does, and it takes a while to calm down" do
    peak = %{user_cpu: 90}
    assert after_reports([peak, peak, %{}]) == :free
    assert after_reports([peak, peak, peak]) == :busy
    assert after_reports([%{user_gpu: 80}, %{user_gpu: 80}, %{user_gpu: 80}]) == :busy
    assert after_reports(List.duplicate(peak, 3) ++ List.duplicate(%{}, 4)) == :busy
    assert after_reports(List.duplicate(peak, 3) ++ List.duplicate(%{}, 5)) == :free
  end

  test "load by the pool itself does not make a PC busy" do
    assert after_reports(List.duplicate(%{cpu: 100, user_cpu: 4, gpu: 100, user_gpu: 1}, 10)) == :free
  end

  test "the owner always keeps something" do
    assert Policy.cores(:free, 8) == 7
    assert Policy.cores(:light, 8) == 4
    assert Policy.cores(:busy, 8) == 0
    assert Policy.ram(%{ram_free: 1000}) == 0
  end

  defp task(id, opts \\ []) do
    needs = Map.merge(%{cores: 2, ram_mb: 1000, gpu: false, tools: []}, Map.new(opts[:needs] || []))
    %{id: id, type: "t", needs: needs, avoid: opts[:avoid] || []}
  end

  defp pc(name, opts \\ []) do
    Map.merge(%{name: name, cores: 8, total: 8, ram: 8000, gpu: 1, gpu_slots: 1, tools: ["godot"]}, Map.new(opts))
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

  test "a retry goes elsewhere, and waits for it, unless there is no other PC" do
    assert [{1, "b"}] = Plan.assign([task(1, avoid: ["a"])], [pc("a"), pc("b")], %{})
    assert Plan.assign([task(1, avoid: ["a"])], [pc("a"), pc("b", cores: 0)], %{}) == []
    assert [{1, "a"}] = Plan.assign([task(1, avoid: ["a"])], [pc("a")], %{})
    assert [{1, "a"}] = Plan.assign([task(1, avoid: ["a", "b"])], [pc("a"), pc("b", cores: 0)], %{})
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

  test "a PC can have its own programs and environment" do
    json = %{
      "pool" => %{"main" => "a", "web_port" => 1, "tools" => %{"x" => "all", "y" => "all"}},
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
    Load.keys()
    assert %{cpu: 12, idle: 30} = Load.parse("cpu=12 idle=30")
  end
end
