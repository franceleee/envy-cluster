defmodule Pool.Policy do
  @moduledoc """
  What the pool may use of a PC, depending on what its owner is doing. Pure functions.

  mode      when                                         what the pool may use
  :free     nobody touched it for 2 minutes              all processors but one
  :light    somebody is working on it                    half the processors
  :busy     a full screen app, or heavy use by others    nothing, and running jobs are paused
  :battery  not plugged in                               nothing, and running jobs are paused
  """

  @idle 120
  @heavy_cpu 60
  @heavy_gpu 50
  # In reports of 2 seconds: how long it must be heavy to pause, and quiet to go on.
  @to_busy 3
  @to_calm 5

  # Memory that always stays free for whoever sits there.
  @reserve_mb 1500

  def new, do: %{mode: nil, heavy: 0, calm: 0}

  def update(state, r) do
    heavy? = r.user_cpu >= @heavy_cpu or r.user_gpu >= @heavy_gpu
    heavy = if heavy?, do: state.heavy + 1, else: 0
    calm = if heavy? or r.full == 1, do: 0, else: state.calm + 1
    busy? = r.full == 1 or heavy >= @to_busy or (state.mode == :busy and calm < @to_calm)

    mode =
      cond do
        r.ac == 0 -> :battery
        busy? -> :busy
        r.idle >= @idle -> :free
        true -> :light
      end

    %{state | mode: mode, heavy: heavy, calm: calm}
  end

  def may_run?(mode), do: mode in [:free, :light]

  def cores(:free, total), do: max(total - 1, 1)
  def cores(:light, total), do: max(div(total, 2), 1)
  def cores(_, _), do: 0

  def ram(r), do: max(r.ram_free - @reserve_mb, 0)
end
