defmodule Pool.Saved do
  @moduledoc """
  What the pool was worth: how long whoever handed in work waited for it, and about how long it would have taken on that PC alone.
  Pure functions.

  A *run* is work from one PC without a pause in between. A check of Phloem is two batches at the same time, but one wait.

  Alone, that PC would do the same pieces with all that others left free on it then, as many side by side as fit. What ran
  elsewhere counts with the time it would take there, from pieces that both PCs did before. Without enough of those there is
  no estimate. Two things make it rather too low than too high: running more side by side does not make the pieces slower in it,
  and a piece that had to be done twice counts once.
  """

  # How many pieces two PCs must both have done before their speeds can be compared.
  @enough 5

  @doc """
  The runs in `jobs`, the latest first. `history` are the jobs to compare speeds with, `minutes` is `%{pc => minutes}` as
  Pool.Usage reads them, and `pcs` is `%{pc => %{cores, gpu_slots}}`.
  """
  def runs(jobs, history, minutes, pcs) do
    took = took(history)

    jobs
    |> Enum.group_by(& &1.home)
    |> Enum.flat_map(fn {home, list} -> for pieces <- waits(list), do: run(home, pieces, took, minutes[home] || [], pcs[home]) end)
    |> Enum.sort_by(& &1.to, :desc)
  end

  @doc "All runs together. The estimate is only about the ones that have one."
  def total(runs) do
    known = Enum.filter(runs, & &1.alone)

    %{
      work: sum(runs, & &1.work),
      waited: sum(runs, & &1.waited),
      by: Enum.reduce(runs, %{}, fn r, all -> Map.merge(all, r.by, fn _, a, b -> a + b end) end),
      known: length(known),
      unknown: length(runs) - length(known),
      known_waited: sum(known, & &1.waited),
      alone: if(known != [], do: sum(known, & &1.alone)),
      saved: if(known != [], do: sum(known, &(&1.alone - &1.waited)))
    }
  end

  # Pieces of which the times touch belong to one wait. Older records do not say when the work was handed in.
  defp waits(jobs) do
    jobs
    |> Enum.sort_by(&from/1)
    |> Enum.reduce([], fn j, acc ->
      with [{till, pieces} | rest] <- acc, true <- from(j) <= till + if(j.made, do: 1, else: 20) do
        [{max(till, j.at), [j | pieces]} | rest]
      else
        _ -> [{j.at, [j]} | acc]
      end
    end)
    |> Enum.map(&elem(&1, 1))
  end

  defp from(j), do: j.made || j.at - j.seconds

  defp run(home, pieces, took, minutes, pc) do
    from = pieces |> Enum.map(&from/1) |> Enum.min()
    to = pieces |> Enum.map(& &1.at) |> Enum.max()
    tries = pieces |> Enum.sort_by(& &1.at) |> Enum.group_by(&{&1.id || &1.batch, &1.item}) |> Map.values()
    last = Enum.map(tries, &List.last/1)
    # A try that failed on that PC itself would have done so without the pool as well.
    there = for t <- tries, do: Enum.find(t, List.last(t), &(&1.pc == home and &1.result != "stopped"))

    result =
      cond do
        Enum.any?(last, &(&1.result == "stopped")) -> "stopped"
        Enum.any?(last, &(&1.result == "failed")) -> "failed"
        true -> "done"
      end

    # Sending files and compiling, before the first piece. That has to be done on one PC as well.
    lead = max((pieces |> Enum.map(&(&1.at - &1.seconds)) |> Enum.min()) - from, 0)

    %{
      home: home,
      from: from,
      to: to,
      names: pieces |> Enum.sort_by(&from/1) |> Enum.map(&{&1.type, &1.batch}) |> Enum.uniq(),
      pieces: length(last),
      failed: Enum.count(last, &(&1.result == "failed")),
      result: result,
      work: sum(pieces, & &1.seconds),
      waited: to - from,
      by: pieces |> Enum.group_by(& &1.pc) |> Map.new(fn {pc, list} -> {pc, sum(list, & &1.seconds)} end),
      alone: if(result != "stopped", do: alone(there, home, lead, took, rest(minutes, from, to), pc))
    }
  end

  defp alone(_, _, _, _, rest, pc) when rest == nil or pc == nil, do: nil

  defp alone(pieces, home, lead, took, rest, pc) do
    times = for j <- pieces, do: at_home(j, home, took)

    if nil not in times do
      free = pc.cores * (1 - rest / 100)

      side_by_side =
        for {s, j} <- Enum.zip(times, pieces), reduce: 0 do
          all ->
            fit = max(trunc(free / max(j.cores, 1)), 1)
            all + s / if(j.gpu, do: min(fit, max(pc.gpu_slots, 1)), else: fit)
        end

      lead + max(side_by_side, Enum.max(times))
    end
  end

  defp at_home(%{pc: home} = j, home, _), do: j.seconds

  defp at_home(j, home, took) do
    ratios = for {_, %{^home => a} = pcs} <- took, b = pcs[j.pc], b && b > 0, do: a / b
    if length(ratios) >= @enough, do: j.seconds * median(ratios)
  end

  # How long each piece usually takes on each PC.
  defp took(history) do
    history
    |> Enum.filter(&(&1.result == "done" and &1.seconds >= 1))
    |> Enum.group_by(&{&1.type, if(&1.type == "run", do: &1.batch), &1.item})
    |> Map.new(fn {piece, list} ->
      {piece, list |> Enum.group_by(& &1.pc, & &1.seconds) |> Map.new(fn {pc, s} -> {pc, median(s)} end)}
    end)
  end

  # What others used of the processor in that time, in percent.
  defp rest(minutes, from, to) do
    case for({at, [_, rest | _]} <- minutes, at >= from and at <= to + 60, do: rest) do
      [] -> nil
      list -> Enum.sum(list) / length(list)
    end
  end

  defp median(list), do: list |> Enum.sort() |> Enum.at(div(length(list), 2))
  defp sum(list, f), do: list |> Enum.map(f) |> Enum.sum()
end
