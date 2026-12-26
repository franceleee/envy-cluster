defmodule Pool.Lanes do
  @moduledoc """
  How well the PCs worked as one. Pure functions, only from what was measured.

  Every thread of every PC is a *lane*. While there was work, each lane was at any moment in one of these:
  busy with the pool's work, busy with other programs, kept free for whoever sits there, free although pieces were waiting,
  free because there was nothing left to hand out, or of a PC that was not in the pool.
  """

  @kinds [:pool, :own, :kept, :missed, :nothing, :away]
  def kinds, do: @kinds

  @doc "Periods that touch or overlap become one: `[{from, to}]` in order of time."
  def merge(periods) do
    periods
    |> Enum.filter(fn {from, to} -> to > from end)
    |> Enum.sort()
    |> Enum.reduce([], fn
      {from, to}, [{a, b} | rest] when from <= b -> [{a, max(b, to)} | rest]
      period, all -> [period | all]
    end)
    |> Enum.reverse()
  end

  def seconds(merged), do: merged |> Enum.map(fn {a, b} -> b - a end) |> Enum.sum()

  @doc "When there was work: from when it was handed in until its last piece ended. Two jobs at the same time count once."
  def open(jobs), do: jobs |> Enum.map(&{made(&1), &1.at}) |> merge()

  @doc "How long how many PCs worked at the same time: `%{number => seconds}`."
  def together(jobs) do
    steps =
      for {_, list} <- Enum.group_by(jobs, & &1.pc), {from, to} <- list |> Enum.map(&{start(&1), &1.at}) |> merge() do
        [{from, 1}, {to, -1}]
      end

    {_, _, all} =
      steps
      |> List.flatten()
      |> Enum.sort()
      |> Enum.reduce({nil, 0, %{}}, fn {at, step}, {last, n, all} ->
        all = if n > 0 and at > last, do: Map.update(all, n, at - last, &(&1 + at - last)), else: all
        {at, n + step, all}
      end)

    all
  end

  @doc """
  The lanes while there was work, on average: `%{total, minutes, pool, own, kept, missed, nothing, away}`, or nil if it was too short
  to say. `pcs` is `%{name => %{cores, minutes: [{at, values}], more: %{at => map}}}` as Pool.Usage reads it.
  """
  def count(jobs, pcs) do
    open = jobs |> open() |> slots()
    waiting = jobs |> Enum.map(&{made(&1), start(&1)}) |> merge() |> slots()

    parts =
      for {_, pc} <- pcs, by = Map.new(pc.minutes, fn {at, values} -> {div(at, 60), {values, pc.more[at] || %{}}} end), slot <- open do
        # A minute is written down when it ends, and the clock of that is not exact.
        lane(by[slot + 1] || by[slot] || by[slot + 2], pc.cores, slot in waiting)
      end

    n = MapSet.size(open)

    if n > 0 and parts != [] do
      sums = Enum.reduce(parts, Map.new(@kinds, &{&1, 0}), &Map.merge(&2, &1, fn _, a, b -> a + b end))
      sums |> Map.new(fn {kind, sum} -> {kind, sum / n} end) |> Map.merge(%{minutes: n, total: pcs |> Map.values() |> Enum.map(& &1.cores) |> Enum.sum()})
    end
  end

  defp lane(nil, cores, _), do: %{away: cores}

  defp lane({[pool, own | _], more}, cores, waiting?) do
    pool = cores * pool / 100
    own = min(cores * own / 100, cores - pool)
    free = max(cores - pool - own, 0)

    if waiting? do
      # What the pool was not allowed to use. Before 0.3.0 that was not written down.
      kept = if more["may"], do: (cores - own - more["may"]) |> max(0) |> min(free), else: 0
      %{pool: pool, own: own, kept: kept, missed: free - kept}
    else
      %{pool: pool, own: own, nothing: free}
    end
  end

  # The minutes of which the middle is in one of the periods.
  defp slots(merged) do
    for {from, to} <- merged, first = ceil((from - 30) / 60), last = ceil((to - 30) / 60) - 1, slot <- first..last//1, into: MapSet.new(), do: slot
  end

  @doc "The other programs that took most while pieces were waiting: `[{pc, name, percent of that PC, minutes}]`."
  def crowders(jobs, pcs) do
    waiting = jobs |> Enum.map(&{made(&1), start(&1)}) |> merge() |> slots()

    for {name, pc} <- pcs, {at, %{"top" => [program, percent]}} <- pc.more, percent >= 25, (div(at, 60) - 1) in waiting do
      {{name, program}, percent}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {{pc, program}, list} -> {pc, program, round(Enum.sum(list) / length(list)), length(list)} end)
    |> Enum.sort_by(fn {_, _, percent, minutes} -> -percent * minutes end)
  end

  @doc "Pieces of which the last try failed, the latest first: `[{job, times}]`. One that passed later is not in it."
  def failing(jobs) do
    jobs
    |> Enum.reject(&(&1.result == "stopped"))
    |> Enum.group_by(&{&1.type, &1.batch, &1.item})
    |> Enum.map(fn {_, list} -> {Enum.max_by(list, & &1.at), Enum.count(list, &(&1.result == "failed"))} end)
    |> Enum.filter(fn {job, _} -> job.result == "failed" end)
    |> Enum.sort_by(fn {job, _} -> -job.at end)
  end

  @doc "Average and highest temperature of `minutes`: `%{cpu: {average, highest} | nil, gpu: ...}`."
  def heat(more) do
    for kind <- [:cpu, :gpu], into: %{} do
      list = for {_, %{} = m} <- more, average = m["#{kind}_temp"], do: {average, m["#{kind}_max"] || average}
      {averages, highest} = Enum.unzip(list)
      {kind, if(list != [], do: {round(Enum.sum(averages) / length(averages)), round(Enum.max(highest))})}
    end
  end

  defp made(job), do: min(job.made || start(job), start(job))
  defp start(job), do: job.at - job.seconds
end
