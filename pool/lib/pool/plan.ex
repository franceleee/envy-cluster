defmodule Pool.Plan do
  @moduledoc """
  Chooses which task goes to which PC. Pure functions.

  A node here is `%{name, cores, ram, gpu, tools, total}`: what is still free on it now.
  Tasks are taken in order. Each goes to the PC that should finish it first, by how long such tasks took there before.
  """

  def assign(tasks, nodes, seconds) do
    {picks, _} =
      Enum.reduce(tasks, {[], Map.new(nodes, &{&1.name, &1})}, fn task, {picks, free} ->
        fitting = free |> Map.values() |> Enum.filter(&fits?(task.needs, &1))
        # After a failure another PC gets the next try, if there is one.
        fresh = Enum.reject(fitting, &(&1.name in task.avoid))
        usable = if fresh == [] and not elsewhere?(task, nodes), do: fitting, else: fresh

        case usable do
          [] ->
            {picks, free}

          _ ->
            best = Enum.min_by(usable, &{expected(task, &1, seconds), &1.name})
            {[{task.id, best.name} | picks], Map.put(free, best.name, take(best, task.needs))}
        end
      end)

    Enum.reverse(picks)
  end

  def fits?(needs, n) do
    needs.cores <= n.cores and needs.ram_mb <= n.ram and (not needs.gpu or n.gpu > 0) and needs.tools -- n.tools == []
  end

  @doc "Could this PC ever run it, if it were free?"
  def able?(needs, n), do: needs.tools -- n.tools == [] and needs.cores <= n.total and (not needs.gpu or n.gpu_slots > 0)

  defp elsewhere?(task, nodes), do: Enum.any?(nodes, &(&1.name not in task.avoid and able?(task.needs, &1)))

  defp take(n, needs) do
    %{n | cores: n.cores - needs.cores, ram: n.ram - needs.ram_mb, gpu: if(needs.gpu, do: n.gpu - 1, else: n.gpu)}
  end

  # The fuller a PC is, the slower it gets.
  defp expected(task, n, seconds) do
    known = for {{type, _}, s} <- seconds, type == task.type, do: s
    typical = if known == [], do: 1.0, else: Enum.sum(known) / length(known)
    Map.get(seconds, {task.type, n.name}, typical) * (2 - n.cores / max(n.total, 1))
  end
end
