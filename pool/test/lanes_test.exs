defmodule Pool.LanesTest do
  use ExUnit.Case, async: true
  alias Pool.Lanes

  defp job(pc, made, start, stop, more \\ %{}) do
    Map.merge(%{pc: pc, made: made, at: stop, seconds: stop - start, item: "1", batch: "b", type: "t", result: "done", why: nil}, more)
  end

  defp pc(cores, values, more, minutes \\ 1..10),
    do: %{cores: cores, minutes: for(i <- minutes, do: {i * 60 + 5, values}), more: Map.new(minutes, &{&1 * 60 + 5, more})}

  test "jobs at the same time count once" do
    jobs = [job("a", 0, 0, 100), job("b", 50, 60, 200), job("a", 300, 300, 310)]
    assert Lanes.open(jobs) == [{0, 200}, {300, 310}]
    assert jobs |> Lanes.open() |> Lanes.seconds() == 210
    assert Lanes.together(jobs) == %{1 => 60 + 100 + 10 - 0, 2 => 40}
    assert Lanes.together([]) == %{}
  end

  test "every lane is in one place at a time" do
    # Pieces wait during the first 5 minutes of 10.
    jobs = [job("a", 0, 0, 600), job("a", 0, 300, 600)]
    pcs = %{"a" => pc(10, [20.0, 30.0], %{"may" => 6.0}), "b" => pc(4, [0.0, 0.0], %{}, 1..5)}
    lanes = Lanes.count(jobs, pcs)
    assert %{total: 14, minutes: 10, pool: 2.0, own: 3.0} = lanes
    # a may use 6 of the 7 that others leave. It uses 2, so 4 were missed, and 4 of b. Then nothing waits, and b is gone.
    assert_in_delta lanes.kept, 0.5, 0.01
    assert_in_delta lanes.missed, 4.0, 0.01
    # The last minute of b counts a minute longer: the clock of those is not exact.
    assert_in_delta lanes.nothing, 2.9, 0.01
    assert_in_delta lanes.away, 1.6, 0.01
    assert_in_delta Lanes.kinds() |> Enum.map(&lanes[&1]) |> Enum.sum(), 14, 0.01
    assert Lanes.count([], pcs) == nil
    assert Lanes.count(jobs, %{}) == nil
  end

  test "what fails is what did not pass the last time" do
    failed = %{result: "failed", why: "no"}
    jobs = [job("a", 0, 0, 10, failed), job("b", 0, 10, 20), job("a", 0, 0, 10, Map.put(failed, :item, "2")), job("b", 0, 10, 30, Map.put(failed, :item, "2"))]
    assert [{%{item: "2", at: 30}, 2}] = Lanes.failing(jobs)
  end

  test "temperatures, and the program that was in the way" do
    assert Lanes.heat(%{1 => %{"cpu_temp" => 60, "cpu_max" => 90}, 2 => %{"cpu_temp" => 70, "cpu_max" => 75}, 3 => %{}}) == %{cpu: {65, 90}, gpu: nil}
    busy = pc(4, [0.0, 80.0], %{"top" => ["x.exe", 80]})
    assert [{"a", "x.exe", 80, 5}] = Lanes.crowders([job("a", 0, 300, 600)], %{"a" => busy})
  end
end
