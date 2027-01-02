defmodule Pool.Usage do
  @moduledoc """
  Remembers how every PC is used: each minute the load, split in the pool's own and the rest, and every job that ended.

  Each PC writes only about itself, in `data/usage/PC-YEAR-MONTH.jsonl`, and only adds lines. The others copy what they lack,
  also from each other. So every PC has the whole history, and nothing gets lost while a PC is off.
  """
  use GenServer
  require Logger

  @keep_days 400

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "What pool-helper measured, every 2 seconds."
  def sample(report, jobs, may \\ nil), do: GenServer.cast(__MODULE__, {:sample, report, jobs, may})

  @doc "A job ended: `about` says what it was."
  def job(about, cores, seconds, result, why), do: GenServer.cast(__MODULE__, {:job, about, cores, seconds, result, why})

  @impl true
  def init(_) do
    File.mkdir_p!(Pool.Config.data("usage"))
    for f <- files(), old?(f), do: File.rm(path(f))
    :timer.send_interval(60_000, :minute)
    {:ok, []}
  end

  defp old?(f), do: match?({:ok, %{mtime: t}} when t != 0, File.stat(path(f), time: :posix)) and age(f) > @keep_days * 86_400
  defp age(f), do: now() - File.stat!(path(f), time: :posix).mtime

  @impl true
  def handle_cast({:sample, r, jobs, may}, list) do
    ram = 100 * (r.ram_total - r.ram_free) / max(r.ram_total, 1)
    own = min(100 * Map.get(r, :own_ram, 0) / max(r.ram_total, 1), ram)
    values = [r.cpu - r.user_cpu, r.user_cpu, r.gpu - r.user_gpu, r.user_gpu, own, ram - own, jobs, r.cores]
    {:noreply, [{values, r |> Map.take([:cpu_temp, :gpu_temp, :top, :top_cpu]) |> Map.put(:may, may)} | list]}
  end

  def handle_cast({:job, a, cores, seconds, result, why}, list) do
    add([
      "j",
      now(),
      a.batch,
      a.type,
      a.item,
      a.home,
      cores,
      Float.round(seconds / 1, 1),
      result,
      why && String.slice(why, 0, 200),
      a.id,
      a.made,
      a.gpu,
      # Why this PC got it, since 0.4.0.
      a[:why]
    ])

    {:noreply, list}
  end

  @impl true
  def handle_info(:minute, list) do
    if list != [] do
      {values, more} = Enum.unzip(list)
      add(["m", now()] ++ average(values) ++ [more(more)])
    end

    fetch()
    {:noreply, []}
  end

  def handle_info(_, list), do: {:noreply, list}

  # What not every PC can tell, and what came in 0.3.0: temperatures, the threads the pool was allowed to use,
  # and the other program that used the processor most.
  defp more(list) do
    heat =
      for {kind, average, highest} <- [{:cpu_temp, "cpu_temp", "cpu_max"}, {:gpu_temp, "gpu_temp", "gpu_max"}],
          known = for(%{^kind => t} when t > 0 <- list, do: t),
          known != [],
          pair <- [{average, round(Enum.sum(known) / length(known))}, {highest, Enum.max(known)}],
          into: %{},
          do: pair

    may = for %{may: n} when is_number(n) <- list, do: n
    heat = if may != [], do: Map.put(heat, "may", Float.round(Enum.sum(may) / length(may), 1)), else: heat
    tops = for %{top: name, top_cpu: percent} when name != "" <- list, do: {name, percent}

    case tops |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Enum.map(fn {name, l} -> {Enum.sum(l) / length(list), name} end) |> Enum.max(fn -> nil end) do
      {percent, name} when percent >= 5 -> Map.put(heat, "top", [name, round(percent)])
      _ -> heat
    end
  end

  defp average(list), do: list |> Enum.zip_with(&Float.round(Enum.sum(&1) / length(&1), 1))

  defp add(line) do
    {{y, m, _}, _} = :calendar.local_time()
    file = path("#{Pool.Config.me()}-#{y}-#{String.pad_leading("#{m}", 2, "0")}.jsonl")
    # The break comes first as well: a line that was cut off by a crash must not spoil the next one.
    File.write!(file, "\n" <> Jason.encode!(line) <> "\n", [:append])
  end

  # ---- between the PCs ----

  def files, do: Pool.Config.data("usage/*.jsonl") |> Path.wildcard() |> Enum.map(&Path.basename/1)
  def sizes, do: Map.new(files(), &{&1, File.stat!(path(&1)).size})

  def tail(file, from) do
    {:ok, f} = :file.open(path(Path.basename(file)), [:read, :raw, :binary])
    data = :file.pread(f, from, 2_000_000)
    :file.close(f)
    if match?({:ok, _}, data), do: elem(data, 1), else: ""
  end

  defp fetch do
    for pc <- Node.list() do
      mine = sizes()

      for {file, size} <- :erpc.call(pc, __MODULE__, :sizes, [], 5_000),
          file == Path.basename(file) and not String.starts_with?(file, Pool.Config.me() <> "-"),
          have = Map.get(mine, file, 0),
          size > have do
        File.write!(path(file), :erpc.call(pc, __MODULE__, :tail, [file, have], 10_000), [:append])
      end
    end
  catch
    kind, why -> Logger.info("usage of another PC could not be read: #{kind} #{inspect(why, limit: 3)}")
  end

  defp path(file), do: Pool.Config.data(["usage", file])
  defp now, do: System.os_time(:second)

  # ---- reading ----

  @doc """
  What there is of the days from `first` to `last`: `%{pc => %{minutes: [...], more: %{at => ...}, jobs: [...]}}`, in order of time.
  """
  def read(%Date{} = first, %Date{} = last) do
    {from, to} = {unix(first), unix(Date.add(last, 1))}
    months = for d <- Date.range(first, last), uniq: true, do: Calendar.strftime(d, "%Y-%m")

    for file <- files(), [_, pc, month] <- [Regex.run(~r/^(.+)-(\d{4}-\d\d)\.jsonl$/, file)], month in months, reduce: %{} do
      all ->
        lines =
          for line <- File.stream!(path(file)), {:ok, [kind, at | rest]} <- [Jason.decode(line)], at >= from and at < to do
            {kind, at, rest}
          end

        old = Map.get(all, pc, %{minutes: [], more: %{}, jobs: []})
        minutes = for {"m", at, values} <- lines, do: {at, Enum.filter(values, &is_number/1)}
        more = for {"m", at, values} <- lines, m = List.last(values), is_map(m), into: %{}, do: {at, m}

        jobs =
          for {"j", at, [batch, type, item, home, cores, seconds, result, why | more]} <- lines do
            # Up to 0.2.0 this was not written down.
            [id, made, gpu | rest] = if more == [], do: [nil, nil, type in ["phloem-godot", "godot-shots"]], else: more

            %{
              at: at,
              pc: pc,
              batch: batch,
              type: type,
              item: item,
              home: home,
              cores: cores,
              seconds: seconds,
              result: result,
              why: why,
              id: id,
              made: made,
              gpu: gpu,
              here: List.first(rest)
            }
          end

        Map.put(all, pc, %{minutes: old.minutes ++ minutes, more: Map.merge(old.more, more), jobs: old.jobs ++ jobs})
    end
  end

  @doc """
  How long each piece usually takes, from the last 30 days: `%{item => seconds}`. A piece of a command is only compared with
  the same one under the same name. One that failed counts too: it takes as long the next time.
  """
  def usual(type, name) do
    today = NaiveDateTime.local_now() |> NaiveDateTime.to_date()

    for {_, %{jobs: jobs}} <- read(Date.add(today, -29), today),
        %{type: ^type, result: result, seconds: s} = j when result != "stopped" and s >= 1 <- jobs,
        type != "run" or j.batch == name do
      j
    end
    |> Enum.group_by(& &1.item)
    |> Map.new(fn {item, list} ->
      last = list |> Enum.sort_by(& &1.at, :desc) |> Enum.take(5) |> Enum.map(& &1.seconds) |> Enum.sort()
      {item, Enum.at(last, div(length(last), 2))}
    end)
  end

  @doc "How much each PC worked for the pool in the last 7 days, in seconds of all its threads: `%{pc => seconds}`."
  def worn do
    today = NaiveDateTime.local_now() |> NaiveDateTime.to_date()

    for {pc, data} <- read(Date.add(today, -6), today), into: %{} do
      threads = Enum.find_value(Enum.reverse(data.minutes), 8, fn {_, values} -> Enum.at(values, 7) end)
      {pc, work(data.jobs) / max(threads, 1)}
    end
  end

  @doc "Seconds of work, times the threads it was given."
  def work(jobs), do: jobs |> Enum.map(&(&1.seconds * &1.cores)) |> Enum.sum()

  @doc "The start of a day here, in unix time."
  def unix(%Date{} = d) do
    [utc | _] = :calendar.local_time_to_universal_time_dst({Date.to_erl(d), {0, 0, 0}})
    :calendar.datetime_to_gregorian_seconds(utc) - 62_167_219_200
  end

  @doc "Averages per part of the time: a list of `{part, [cpu pool, cpu rest, gpu pool, gpu rest, ram pool, ram rest, jobs, threads] | nil}`."
  def parts(minutes, from, length, count) do
    groups = Enum.group_by(minutes, fn {at, _} -> div(at - from, length) end, &elem(&1, 1))
    for i <- 0..(count - 1), do: {i, groups[i] && average(groups[i])}
  end
end
