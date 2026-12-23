defmodule Pool.Policy do
  @moduledoc """
  What the pool may use of a PC, from what is really free on it now. Pure functions.

  Processor: what others leave free, less a margin for whoever sits there: one thread when nobody touched the PC for
  2 minutes, a quarter of them when somebody did, a third under a full screen app such as a game.
  Graphics: fewer jobs at a time the more others use it, none when they use half of it.
  Memory: what is free, less 1.5 GB, or 2.5 GB under a full screen app.
  On battery: nothing.

  So a light game leaves room for some jobs, a heavy one for none, and when it ends the PC takes work again within seconds.
  """

  @idle 120
  # In reports of 2 seconds: how long running jobs may be in the way before some are paused.
  # They run below normal priority, so a short peak does not need it.
  @patience 3

  def new, do: %{cpu: 0, gpu: 0, over: 0}

  @doc "Follows a report. A rise in use by others counts at once, a fall only gradually."
  def update(p, r), do: %{p | cpu: level(p.cpu, r.user_cpu), gpu: level(p.gpu, r.user_gpu)}

  defp level(old, new) when new >= old, do: new
  defp level(old, new), do: old * 0.7 + new * 0.3

  @doc "What jobs may use now. `limit` is for jobs that already run: only above it some have to pause."
  def may(p, r, gpu_slots, battery_min \\ nil)

  def may(_, %{ac: 0}, _, nil), do: %{mode: :battery, cores: 0, limit: 0, gpu: 0, ram: 0}

  def may(_, %{ac: 0, battery: b}, _, min) when is_integer(min) and b < min do
    %{mode: :battery, cores: 0, limit: 0, gpu: 0, ram: 0}
  end

  def may(p, r, gpu_slots, _battery_min) do
    left = round(r.cores * (1 - p.cpu / 100))
    cores = max(left - margin(r), 0)

    mode =
      cond do
        cores == 0 -> :busy
        r.idle >= @idle and r.full == 0 -> :free
        true -> :light
      end

    %{
      mode: mode,
      cores: cores,
      limit: if(r.full == 1, do: cores, else: left),
      gpu: max(round(gpu_slots * (1 - p.gpu / 60)), 0),
      ram: max(r.ram_free - if(r.full == 1, do: 2500, else: 1500), 0)
    }
  end

  defp margin(%{full: 1, cores: n}), do: ceil(n / 3)
  defp margin(%{idle: idle}) when idle >= @idle, do: 1
  defp margin(%{cores: n}), do: max(ceil(n / 4), 2)

  @doc """
  Which jobs have to wait now, and the new state. `jobs` are `%{key, cores, gpu, paused}`, the oldest first: those go on longest.
  """
  def pause(p, may, jobs) do
    active = Enum.reject(jobs, & &1.paused)
    over? = cores(active) > may.limit or Enum.count(active, & &1.gpu) > may.gpu
    p = %{p | over: if(over?, do: p.over + 1, else: 0)}
    act? = p.over >= @patience or may.mode == :battery

    {_, _, wait} =
      Enum.reduce(jobs, {0, 0, []}, fn j, {cores, gpu, wait} ->
        c = cores + j.cores
        g = gpu + if(j.gpu, do: 1, else: 0)

        fits? =
          cond do
            j.paused -> c <= may.cores and (not j.gpu or g <= may.gpu)
            act? -> c <= may.limit and (not j.gpu or g <= may.gpu)
            true -> true
          end

        if fits?, do: {c, g, wait}, else: {cores, gpu, [j.key | wait]}
      end)

    {%{p | over: if(act?, do: 0, else: p.over)}, wait}
  end

  defp cores(jobs), do: jobs |> Enum.map(& &1.cores) |> Enum.sum()
end
