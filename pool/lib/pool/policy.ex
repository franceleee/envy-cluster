defmodule Pool.Policy do
  @moduledoc """
  What the pool may use of a PC, from what is really free on it now. Pure functions.

  A PC that somebody uses is left alone (`used`): it was touched in the last 3 minutes, it plays sound, a full screen app such as
  a game is open, or a heavy program of its owner runs, such as a render. It gets no new jobs, and the heavy ones that run there stop.
  Only when somebody uses every PC, small jobs go on where just the keyboard or sound is in use: `gentle` says on how many threads.

  Processor: what others leave free, less one thread, or a quarter of them for `gentle`.
  Graphics: fewer jobs at a time the more others use it, none when they use half of it.
  Memory: what is free, less 1.5 GB, or 2.5 GB under a full screen app.
  On battery: nothing.

  Who is away while a render runs still uses the PC, and when it ends the PC takes work again.
  """

  @idle 180
  # Percent of the processor or the graphics card that a program of the owner needs to count as heavy, and for how many reports.
  @heavy_cpu 35
  @heavy_gpu 30
  @heavy_for 5
  # Reports after the last sound: music has quiet parts.
  @sound_for 30
  # A job that needs more threads than this stops when somebody starts to use the PC.
  @small 2
  # In reports of 2 seconds: how long running jobs may be in the way before some are paused.
  # They run below normal priority, so a short peak does not need it.
  @patience 3

  def new, do: %{cpu: 0, gpu: 0, over: 0, heavy: 0, sound: 0}

  @doc "Follows a report. A rise in use by others counts at once, a fall only gradually."
  def update(p, r) do
    p = %{p | cpu: level(p.cpu, r.user_cpu), gpu: level(p.gpu, r.user_gpu)}
    heavy? = p.cpu >= @heavy_cpu or p.gpu >= @heavy_gpu
    sound = if Map.get(r, :sound, 0) == 1, do: @sound_for, else: max(p.sound - 1, 0)
    %{p | heavy: if(heavy?, do: p.heavy + 1, else: 0), sound: sound}
  end

  @doc "Why this PC is left alone, or nil when nobody uses it."
  def used(p, r) do
    cond do
      r.full == 1 -> "a full screen app is open"
      p.heavy >= @heavy_for -> "a heavy program of yours is running"
      r.idle < @idle -> "you are using it"
      p.sound > 0 -> "it is playing sound"
      true -> nil
    end
  end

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
    ram = max(r.ram_free - if(r.full == 1, do: 2500, else: 1500), 0)

    case used(p, r) do
      nil ->
        cores = max(left - 1, 0)
        gpu = max(round(gpu_slots * (1 - p.gpu / 60)), 0)
        %{mode: if(cores == 0, do: :busy, else: :free), cores: cores, limit: left, gpu: gpu, ram: ram, used: nil, gentle: 0}

      why ->
        alone? = r.full == 1 or p.heavy >= @heavy_for
        gentle = if alone?, do: 0, else: max(left - max(ceil(r.cores / 4), 2), 0)
        %{mode: :light, cores: 0, limit: gentle, gpu: 0, ram: ram, used: why, gentle: gentle}
    end
  end

  @doc """
  Which jobs have to wait now, and the new state. `jobs` are `%{key, cores, gpu, paused}`, the oldest first: those go on longest.
  """
  def pause(p, may, jobs) do
    active = Enum.reject(jobs, & &1.paused)
    # Somebody uses this PC. Small jobs may end, if there is room for them.
    never? = &(may[:used] != nil and (&1.cores > @small or &1.gpu))
    over? = cores(active) > may.limit or Enum.count(active, & &1.gpu) > may.gpu or Enum.any?(active, never?)
    p = %{p | over: if(over?, do: p.over + 1, else: 0)}
    act? = p.over >= @patience or may.mode == :battery

    {_, _, wait} =
      Enum.reduce(jobs, {0, 0, []}, fn j, {cores, gpu, wait} ->
        c = cores + j.cores
        g = gpu + if(j.gpu, do: 1, else: 0)

        fits? =
          cond do
            (act? or j.paused) and never?.(j) -> false
            j.paused -> c <= max(may.cores, may[:gentle] || 0) and (not j.gpu or g <= may.gpu)
            act? -> c <= may.limit and (not j.gpu or g <= may.gpu)
            true -> true
          end

        if fits?, do: {c, g, wait}, else: {cores, gpu, [j.key | wait]}
      end)

    {%{p | over: if(act?, do: 0, else: p.over)}, wait}
  end

  defp cores(jobs), do: jobs |> Enum.map(& &1.cores) |> Enum.sum()
end
