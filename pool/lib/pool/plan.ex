defmodule Pool.Plan do
  @moduledoc """
  Chooses which task goes to which PC. Pure functions.

  A node here is `%{name, cores, ram, gpu, tools, total, cache, own}`: what is still free on it now.
  `cache` is what is compiled there now and in use: `%{"phloem" => copy}`. Another copy has to wait until nobody uses it.
  `own` is what the PC wants to compile for work that was handed in on it. That goes first there.
  `open` is false for a PC that somebody uses or that was turned off, `gentle` is for when that is so everywhere: then only small work goes on.

  Tasks are taken in order. The fastest PC does not simply win, because that would always be the desktop. For each task:
  1. Only PCs that can do it, and that nobody is using.
  2. The PC that needs the least electricity for the whole task: how long it takes there, times what a busy thread costs there (`watts`).
  3. Where that is nearly the same, the PC that worked least in the last week (`worn`), so that all of them age alike.
  A PC that needs much more electricity only helps when the others are full and it would really take long without it.
  """

  # Nearly the same use of electricity.
  @close 1.15
  # So much more than the most economical PC, that waiting for that one is better if it does not take long.
  @dear 1.5
  @wait 120
  # More than this part of the work of a week is too much for one PC, if another one can do it too. Counts from an hour of work.
  @share 0.55
  @share_from 3600
  # A piece nobody knows yet.
  @unknown 600
  # What a PC needs more when all its threads are busy, if cluster.json does not say.
  @watts {20, 45}
  # When somebody is using every PC.
  @small_cores 2
  @small_seconds 120

  @doc "Which task goes to which PC: `[{task, pc}]`."
  def assign(tasks, nodes, seconds, worn \\ %{}), do: for({id, name, _} <- decide(tasks, nodes, seconds, worn), do: {id, name})

  @doc "The same, and why that PC: `[{task, pc, why}]`."
  def decide(tasks, nodes, seconds, worn \\ %{}) do
    left = tasks |> Enum.map(&(guess(&1, seconds) * &1.needs.cores)) |> Enum.sum()

    {picks, _, _} =
      Enum.reduce(tasks, {[], Map.new(nodes, &{&1.name, &1}), left}, fn task, {picks, free, left} ->
        now = Map.values(free)

        case pick(task, now, seconds, worn, left) do
          nil ->
            {picks, free, left}

          {n, why} ->
            {[{task.id, n.name, why} | picks], Map.put(free, n.name, take(n, task)), left - guess(task, seconds) * task.needs.cores}
        end
      end)

    Enum.reverse(picks)
  end

  defp pick(task, nodes, seconds, worn, left) do
    fitting = Enum.filter(nodes, &fits?(task, &1))
    # After a failure another PC gets the next try, if there is one.
    fresh = Enum.reject(fitting, &(&1.name in task.avoid))
    usable = if fresh == [] and not elsewhere?(task, nodes), do: fitting, else: fresh

    if usable != [] do
      cost = Map.new(nodes, &{&1.name, energy(task, &1, seconds)})
      # Also the ones that are full now: it may be better to wait for those.
      could = Enum.filter(nodes, &(open?(&1) and &1.name not in task.avoid and &1.name not in task.unable and able?(task.needs, &1)))
      least = (usable ++ could) |> Enum.map(&cost[&1.name]) |> Enum.min()
      good = Enum.filter(usable, &(cost[&1.name] <= least * @dear))

      cond do
        good != [] -> good |> rested(nodes, worn) |> among(cost, worn) |> explain(task, nodes, cost)
        long?(task, left, could, cost, least) -> usable |> among(cost, worn) |> explain(task, nodes, cost)
        true -> nil
      end
    end
  end

  # Would it take long if only the economical PCs did it?
  defp long?(task, left, could, cost, least) do
    threads = could |> Enum.filter(&(cost[&1.name] <= least * @dear)) |> Enum.map(& &1.total) |> Enum.sum()
    Map.get(task, :waited, 0) > @wait or left / max(threads, 1) > @wait
  end

  # Without the PC that did too much of the work already, if there is another one.
  defp rested(good, nodes, worn) do
    all = nodes |> Enum.map(&Map.get(worn, &1.name, 0)) |> Enum.sum()

    case Enum.reject(good, &(all > @share_from and Map.get(worn, &1.name, 0) > all * @share)) do
      [] -> good
      some -> some
    end
  end

  defp among(list, cost, worn) do
    least = list |> Enum.map(&cost[&1.name]) |> Enum.min()
    all = worn |> Map.values() |> Enum.sum() |> max(1)
    # What it is doing now counts too, so that several pieces at once are spread.
    tired = &(Map.get(worn, &1.name, 0) / all + 1 - &1.cores / max(&1.total, 1))
    list |> Enum.filter(&(cost[&1.name] <= least * @close)) |> Enum.min_by(&{tired.(&1), cost[&1.name], &1.name})
  end

  defp explain(n, task, nodes, cost) do
    cheaper = Enum.filter(nodes, &(cost[&1.name] < cost[n.name]))
    able = Enum.filter(cheaper, &(able?(task.needs, &1) and &1.name not in task.unable))
    open = Enum.filter(able, &open?/1)

    why =
      cond do
        length(nodes) == 1 -> "the other PCs are off"
        cheaper == [] -> "uses the least electricity for this"
        able == [] -> "only this PC can do it"
        Enum.all?(able, &(&1.name in task.avoid)) -> "it failed on the others"
        open == [] -> "the more economical PCs are in use"
        not Enum.any?(open, &fits?(task, &1)) -> "the more economical PCs are full"
        true -> "worked less than the others this week"
      end

    {n, why}
  end

  defp open?(n), do: Map.get(n, :open, true)

  # How much electricity the task needs there, compared with the other PCs.
  defp energy(task, n, seconds), do: speed(task, n, seconds) * watts(n) / max(n.total, 1)
  defp watts(n), do: n[:watts] || elem(@watts, n.thirst)

  defp guess(task, seconds) do
    known = for {{type, _}, s} <- seconds, type == task.type, do: s
    task[:usual] || if(known != [], do: Enum.sum(known) / length(known), else: @unknown)
  end

  @doc """
  The order in which waiting tasks get their turn. Work handed in on different PCs shares the pool evenly:
  who has the least running goes first.

  Of the work from one PC, the job with the least left goes first, so that a short one does not wait for hours of another.
  `waited` says how many seconds each job is there already: that brings a long one forward, so its turn always comes.
  Of one job the longest pieces go first (`usual`). A long one that starts last would keep everybody waiting at the end.
  """
  def fair(queued, running, waited \\ %{}) do
    counts = Enum.frequencies_by(running, & &1.home)

    queued
    |> Enum.group_by(& &1.home)
    |> Enum.flat_map(fn {home, tasks} ->
      tasks |> in_turn(waited) |> Enum.with_index(fn t, i -> {i + Map.get(counts, home, 0), t.id, t} end)
    end)
    |> Enum.sort_by(fn {turn, id, _} -> {turn, id} end)
    |> Enum.map(&elem(&1, 2))
  end

  defp in_turn(tasks, waited) do
    tasks
    |> Enum.group_by(&elem(&1.id, 0))
    |> Enum.map(fn {job, list} ->
      known = for t <- list, s = t[:usual], do: s
      typical = if known == [], do: @unknown, else: Enum.sum(known) / length(known)
      long = &(&1[:usual] || typical)
      left = list |> Enum.map(long) |> Enum.sum()
      {left - 4 * Map.get(waited, job, 0), job, Enum.sort_by(list, &{-long.(&1), &1.id})}
    end)
    |> Enum.sort_by(fn {left, job, _} -> {left, job} end)
    |> Enum.flat_map(&elem(&1, 2))
  end

  def fits?(%{needs: needs} = task, n) do
    n.name not in task.unable and needs.cores <= n.cores and needs.ram_mb <= n.ram and (not needs.gpu or n.gpu > 0) and
      nvidia?(needs, n) and needs.tools -- n.tools == [] and
      (not Map.get(n, :gentle, false) or small?(task)) and
      compiled?(task.cache, n)
  end

  @doc "Small enough to do it while somebody is using the PC."
  def small?(%{needs: needs} = task), do: needs.cores <= @small_cores and not needs.gpu and (task[:usual] || 0) <= @small_seconds

  defp nvidia?(needs, n), do: not Map.get(needs, :nvidia, false) or Map.get(n, :gpu_gb, 0) > 0

  defp compiled?(nil, _), do: true
  defp compiled?({name, copy}, n), do: Map.get(n.cache, name, copy) == copy and Map.get(n.own, name, copy) == copy

  @doc "Could this PC ever run it, if it were free?"
  def able?(needs, n), do:
      needs.tools -- n.tools == [] and needs.cores <= n.total and (not needs.gpu or n.gpu_slots > 0) and nvidia?(needs, n) and
        needs.ram_mb <= Map.get(n, :ram_total, needs.ram_mb)

  defp elsewhere?(task, nodes),
    do: Enum.any?(nodes, &(&1.name not in task.avoid and &1.name not in task.unable and able?(task.needs, &1)))

  defp take(n, %{needs: needs, cache: cache}) do
    n = %{n | cores: n.cores - needs.cores, ram: n.ram - needs.ram_mb, gpu: if(needs.gpu, do: n.gpu - 1, else: n.gpu)}
    if cache, do: put_in(n.cache[elem(cache, 0)], elem(cache, 1)), else: n
  end

  # How long it takes there, compared with the other PCs. Against how long the same pieces usually take, if that is known:
  # otherwise a PC that got the long ones would seem slow. For a new kind of work: how the PC did with other kinds.
  defp speed(task, n, seconds) do
    here = for {{:speed, type, pc}, s} <- seconds, type == task.type, into: %{}, do: {pc, s}
    here = if here == %{}, do: for({{type, pc}, s} <- seconds, type == task.type, into: %{}, do: {pc, s}), else: here

    if here == %{} do
      other = for {{:speed, _, pc}, s} <- seconds, pc == n.name, do: s
      if other == [], do: 1.0, else: Enum.sum(other) / length(other)
    else
      Map.get(here, n.name, Enum.sum(Map.values(here)) / map_size(here))
    end
  end
end
