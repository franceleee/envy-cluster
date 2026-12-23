defmodule Pool.SavedTest do
  use ExUnit.Case, async: true
  alias Pool.Saved

  @pcs %{"a" => %{cores: 8, gpu_slots: 1}, "b" => %{cores: 8, gpu_slots: 1}}
  # Others use half of the processor all the time: 4 threads are free.
  @minutes %{"a" => for(i <- 0..40, do: {i * 60, [10.0, 50.0]}), "b" => for(i <- 0..40, do: {i * 60, [0.0, 50.0]})}

  defp job(pc, item, from, to, more \\ %{}) do
    base = %{pc: pc, home: "a", batch: "check-tests", type: "t", item: item, id: "a-1", made: 100, cores: 2, gpu: false, result: "done"}
    Map.merge(base, Map.merge(%{at: to, seconds: to - from}, more))
  end

  # b needs twice as long as a for the same.
  defp history, do: for(i <- 1..5, {pc, s} <- [{"a", 10}, {"b", 20}], do: job(pc, "h#{i}", 0, s))

  defp runs(jobs, history \\ history()), do: Saved.runs(jobs, history, @minutes, @pcs)

  test "what one PC would have needed" do
    # Handed in at 100, the first starts at 105. Six pieces of 20 s on each PC, here two side by side.
    jobs = for i <- 0..2, pc <- ["a", "b"], n <- 1..2, do: job(pc, "#{i}#{pc}#{n}", 105 + i * 20, 125 + i * 20)
    assert [r] = runs(jobs)
    assert %{waited: 65, work: 240, pieces: 12, by: %{"a" => 120, "b" => 120}, result: "done"} = r
    # 6 of 20 s and 6 of 10 s, two at a time, and the 5 s before the first.
    assert r.alone == 5 + (120 + 60) / 2
    assert %{saved: 30.0, known: 1, unknown: 0} = Saved.total([r])
  end

  test "one long piece cannot be divided, and the graphics card takes one at a time" do
    assert [%{alone: 100}] = runs([job("a", "1", 100, 200), job("a", "2", 100, 110)])
    assert [%{alone: 40.0}] = runs([job("a", "1", 100, 120, %{gpu: true}), job("a", "2", 120, 140, %{gpu: true})])
  end

  test "no estimate without something to compare with" do
    jobs = [job("b", "1", 100, 120)]
    assert [%{alone: nil}] = runs(jobs, Enum.take(history(), 8))
    assert [%{alone: 10.0}] = runs(jobs)
    assert [%{alone: nil, waited: 20}] = Saved.runs(jobs, history(), %{}, @pcs)
    assert [%{alone: nil}] = Saved.runs(jobs, history(), @minutes, %{})
    assert [%{alone: nil, result: "stopped"}] = runs([job("a", "1", 100, 120, %{result: "stopped"})])
    assert %{saved: nil, waited: 20, unknown: 1} = jobs |> runs([]) |> Saved.total()
    assert %{saved: nil, work: 0} = Saved.total([])
  end

  test "a second try counts as work, but not for the PC alone" do
    jobs = [job("b", "1", 100, 120, %{result: "failed"}), job("a", "1", 120, 130)]
    assert [%{result: "done", failed: 0, pieces: 1, work: 30, waited: 30, alone: alone}] = runs(jobs)
    # The first start is still when it began.
    assert alone == 10
    # It hung here first: that would also have happened alone.
    hung = [job("a", "1", 100, 400, %{result: "failed"}), job("b", "1", 400, 420)]
    assert [%{alone: 300, waited: 320, result: "done"}] = runs(hung)
    assert [%{result: "failed", failed: 1}] = runs([job("a", "1", 100, 120, %{result: "failed"})])
  end

  test "batches at the same time are one wait, others are not" do
    two = job("a", "g", 100, 150, %{batch: "check-godot", id: "a-2"})
    later = job("a", "1", 400, 410, %{id: "a-3", made: 399})
    other = job("b", "1", 100, 110, %{home: "b", id: "b-1"})
    runs = runs([job("a", "1", 100, 120), two, later, other])
    assert [{"a", 11, 1}, {"a", 50, 2}, {"b", 10, 1}] == runs |> Enum.map(&{&1.home, &1.waited, &1.pieces}) |> Enum.sort()
    # From before it was written down when work was handed in.
    old = %{id: nil, made: nil}
    assert [_, %{waited: 45, pieces: 2}] = runs([job("a", "1", 100, 120, old), job("a", "2", 135, 145, old), job("a", "1", 300, 310, old)])
  end
end
