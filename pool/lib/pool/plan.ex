defmodule Pool.Plan do
  @moduledoc """
  Chooses which task goes to which PC. Pure functions.

  A node here is `%{name, cores, ram, gpu, tools, total, cache, own}`: what is still free on it now.
  `cache` is what is compiled there now and in use: `%{"phloem" => copy}`. Another copy has to wait until nobody uses it.
  `own` is what the PC wants to compile for work that was handed in on it. That goes first there.
  Tasks are taken in order. Each goes to the PC that should finish it first, by how long such tasks took there before.
  When that makes little difference, a laptop goes before a desktop (`thirst`): it needs less electricity.
  """

  def assign(tasks, nodes, seconds) do
    {picks, _} =
      Enum.reduce(tasks, {[], Map.new(nodes, &{&1.name, &1})}, fn task, {picks, free} ->
        fitting = free |> Map.values() |> Enum.filter(&fits?(task, &1))
        # After a failure another PC gets the next try, if there is one.
        fresh = Enum.reject(fitting, &(&1.name in task.avoid))
        usable = if fresh == [] and not elsewhere?(task, nodes), do: fitting, else: fresh

        case usable do
          [] ->
            {picks, free}

          _ ->
            best = best(usable, &expected(task, &1, seconds))
            {[{task.id, best.name} | picks], Map.put(free, best.name, take(best, task))}
        end
      end)

    Enum.reverse(picks)
  end

  defp best(nodes, expected) do
    timed = Enum.map(nodes, &{expected.(&1), &1})
    {first, _} = Enum.min_by(timed, &elem(&1, 0))
    timed |> Enum.filter(fn {s, _} -> s <= first * 1.15 end) |> Enum.min_by(fn {s, n} -> {n.thirst, s, n.name} end) |> elem(1)
  end

  @doc """
  The order in which waiting tasks get their turn. Work handed in on different PCs shares the pool evenly:
  who has the least running goes first. Work from one PC goes in the order it was handed in.
  """
  def fair(queued, running) do
    counts = Enum.frequencies_by(running, & &1.home)

    queued
    |> Enum.group_by(& &1.home)
    |> Enum.flat_map(fn {home, tasks} ->
      tasks |> Enum.sort_by(& &1.id) |> Enum.with_index(fn t, i -> {i + Map.get(counts, home, 0), t.id, t} end)
    end)
    |> Enum.sort_by(fn {turn, id, _} -> {turn, id} end)
    |> Enum.map(&elem(&1, 2))
  end

  def fits?(%{needs: needs} = task, n) do
    n.name not in task.unable and needs.cores <= n.cores and needs.ram_mb <= n.ram and (not needs.gpu or n.gpu > 0) and
      needs.tools -- n.tools == [] and
      compiled?(task.cache, n)
  end

  defp compiled?(nil, _), do: true
  defp compiled?({name, copy}, n), do: Map.get(n.cache, name, copy) == copy and Map.get(n.own, name, copy) == copy

  @doc "Could this PC ever run it, if it were free?"
  def able?(needs, n), do: needs.tools -- n.tools == [] and needs.cores <= n.total and (not needs.gpu or n.gpu_slots > 0)

  defp elsewhere?(task, nodes),
    do: Enum.any?(nodes, &(&1.name not in task.avoid and &1.name not in task.unable and able?(task.needs, &1)))

  defp take(n, %{needs: needs, cache: cache}) do
    n = %{n | cores: n.cores - needs.cores, ram: n.ram - needs.ram_mb, gpu: if(needs.gpu, do: n.gpu - 1, else: n.gpu)}
    if cache, do: put_in(n.cache[elem(cache, 0)], elem(cache, 1)), else: n
  end

  # The fuller a PC is, the slower it gets.
  defp expected(task, n, seconds) do
    known = for {{type, _}, s} <- seconds, type == task.type, do: s
    typical = if known == [], do: 1.0, else: Enum.sum(known) / length(known)
    Map.get(seconds, {task.type, n.name}, typical) * (2 - n.cores / max(n.total, 1))
  end
end
