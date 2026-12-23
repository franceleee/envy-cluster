defmodule Pool.Merge do
  @moduledoc """
  Makes one work list of two, when PCs that worked apart meet again. Pure functions.

  What got furthest wins: work that is done is not done again. `ours` wins when it makes no difference.
  """

  def merge(ours, theirs) do
    batches = Map.merge(ours.batches, theirs.batches, fn _, a, b -> if rank(b) > rank(a), do: b, else: a end)

    tasks =
      Map.merge(ours.tasks, theirs.tasks, fn {id, _}, a, b ->
        {x, y} = {rank(ours.batches[id]), rank(theirs.batches[id])}

        cond do
          # The tasks belong to the list that ended the batch.
          x > y -> a
          y > x -> b
          newer(b) > newer(a) -> later(b, a)
          true -> later(a, b)
        end
      end)

    %{
      batches: batches,
      tasks: tasks,
      seconds: Map.merge(theirs.seconds, ours.seconds),
      off: ours.off,
      events: (ours.events ++ theirs.events) |> Enum.uniq() |> Enum.sort_by(&elem(&1, 0), :desc) |> Enum.take(100),
      next: max(ours.next, theirs.next)
    }
  end

  defp rank(%{status: :cancelled}), do: 5
  defp rank(%{status: :done, owed: false}), do: 4
  defp rank(%{status: :done}), do: 3
  defp rank(%{status: :failed}), do: 2
  defp rank(_), do: 1

  # Done is done. Otherwise the latest try counts, and one that runs before one that waits.
  defp newer(%{status: status, turn: turn}),
    do: {status == :done, turn, %{done: 4, running: 3, failed: 2, cancelled: 2, queued: 1}[status]}

  # The number of the try goes on from the highest, so that no two tries are ever taken for each other.
  defp later(t, other), do: %{t | turn: max(t.turn, other.turn), fails: max(t.fails, other.fails)}
end
