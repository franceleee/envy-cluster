defmodule Pool.Web.Usage do
  @moduledoc """
  How well the PCs worked as one in a day or in 30: how many of all their lanes were at work, and what kept the others from it
  (Pool.Lanes). Then each PC with its temperatures, the jobs, what keeps failing, and how busy and warm every PC was.
  """
  use Phoenix.LiveView
  alias Pool.{Lanes, Saved, Usage}

  @metrics [{"cpu", "Processor", 0}, {"gpu", "Graphics", 2}, {"ram", "Memory", 4}, {"temp", "Temperature", nil}]
  # What the temperature chart shows, in degrees.
  @cold 20
  @warm 100

  @impl true
  def mount(_, _, socket) do
    if connected?(socket), do: :timer.send_interval(60_000, :again)
    {:ok, assign(socket, nodes: Pool.Queue.view().nodes)}
  end

  @impl true
  def handle_params(params, _, socket), do: {:noreply, load(socket, params)}

  @impl true
  def handle_info(:again, socket), do: {:noreply, load(socket, socket.assigns.params)}

  @impl true
  def handle_event("pick", params, socket) do
    picked = params |> Map.take(~w(day show pc result)) |> Map.reject(fn {_, v} -> v == "" end)
    {:noreply, push_patch(socket, to: "/usage?" <> URI.encode_query(picked))}
  end

  defp load(socket, params) do
    today = NaiveDateTime.local_now() |> NaiveDateTime.to_date()
    month? = params["day"] == "month"
    day = with text when is_binary(text) <- params["day"], {:ok, d} <- Date.from_iso8601(text), do: d, else: (_ -> today)
    show = if List.keymember?(@metrics, params["show"], 0), do: params["show"], else: "cpu"
    first = if month?, do: Date.add(today, -29), else: day
    last = if month?, do: today, else: day
    # Speeds are compared over a month, also when the page shows a day.
    month = Usage.read(Date.add(last, -29), last)
    from = Usage.unix(first)
    {length, count} = if month?, do: {86_400, 30}, else: {900, 96}
    known = for {name, data} <- month, n = Enum.find(socket.assigns.nodes, &(&1.name == name)), into: %{}, do: {name, size(n, data)}
    shown = for n <- socket.assigns.nodes, data = since(month[n.name], from), do: {n, data}
    all = Enum.flat_map(shown, fn {_, data} -> data.jobs end)
    # Only PCs of which the number of threads is known have lanes.
    lanes = for {n, data} <- shown, size = known[n.name], into: %{}, do: {n.name, Map.put(data, :cores, size.cores)}

    pcs =
      for {n, data} <- shown do
        done = &(data.jobs |> Enum.filter(fn j -> j.result in &1 end))

        %{
          name: n.name,
          hostname: n.hostname,
          parts: Usage.parts(data.minutes, from, length, count),
          heat_parts: heat_parts(data.more, from, length, count),
          total: Usage.parts(data.minutes, from, (count + 1) * length, 1) |> hd() |> elem(1),
          hours: length(data.minutes) / 60,
          heat: Lanes.heat(data.more),
          lanes: lanes[n.name] && Lanes.count(all, Map.take(lanes, [n.name])),
          finished: done.(["done"]),
          lost: done.(["failed", "stopped"]),
          jobs: data.jobs
        }
      end

    history = Enum.flat_map(month, fn {_, data} -> data.jobs end)
    minutes = Map.new(month, fn {name, data} -> {name, data.minutes} end)
    runs = Saved.runs(all, history, minutes, known)

    jobs =
      for p <- pcs, params["pc"] in [nil, p.name], j <- p.jobs, params["result"] in [nil, j.result], do: j

    assign(socket,
      params: params,
      day: if(month?, do: "month", else: Date.to_iso8601(day)),
      today: Date.to_iso8601(today),
      show: show,
      from: from,
      length: length,
      pcs: pcs,
      open: all |> Lanes.open() |> Lanes.seconds(),
      together: Lanes.together(all),
      lanes: Lanes.count(all, lanes),
      crowders: all |> Lanes.crowders(lanes) |> Enum.take(3),
      failing: Lanes.failing(all),
      shares: shares(pcs),
      runs: Enum.take(runs, 100),
      more: max(length(runs) - 100, 0),
      found: length(jobs),
      jobs: jobs |> Enum.sort_by(& &1.at, :desc) |> Enum.take(200)
    )
  end

  defp shares(pcs) do
    all = pcs |> Enum.map(&Usage.work(&1.jobs)) |> Enum.sum()

    for p <- pcs, all > 0 do
      reasons = p.jobs |> Enum.map(&(&1[:here] || "not written down")) |> Enum.frequencies() |> Enum.sort_by(&{-elem(&1, 1), elem(&1, 0)})
      %{name: p.name, hostname: p.hostname, percent: round(100 * Usage.work(p.jobs) / all), reasons: reasons}
    end
  end

  defp since(nil, _), do: nil

  defp since(data, from) do
    %{
      minutes: Enum.filter(data.minutes, &(elem(&1, 0) >= from)),
      more: Map.filter(data.more, fn {at, _} -> at >= from end),
      jobs: Enum.filter(data.jobs, &(&1.at >= from))
    }
  end

  # The PC wrote its number of threads down each minute, except before 0.2.1.
  defp size(n, data) do
    written = Enum.find_value(Enum.reverse(data.minutes), fn {_, values} -> Enum.at(values, 7) end)
    cores = written || (n.report && n.report.cores)
    if cores, do: %{cores: round(cores), gpu_slots: n.gpu_slots}
  end

  defp heat_parts(more, from, length, count) do
    groups = Enum.group_by(more, fn {at, _} -> div(at - from, length) end)
    for i <- 0..(count - 1), do: {i, Lanes.heat(groups[i] || [])}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, metrics: @metrics, at: List.keyfind(@metrics, assigns.show, 0) |> elem(2))

    ~H"""
    <main>
      <header class="top">
        <div class="grow">
          <h1>Usage</h1>
          <p>Did your PCs work as one, and what held them back?</p>
        </div>
        <.link navigate="/">Back to the pool</.link>
      </header>

      <form phx-change="pick" class="filters">
        <label>Period
          <select name="day">
            <option value={@today} selected={@day == @today}>Today</option>
            <option value="month" selected={@day == "month"}>Last 30 days</option>
            <option :for={d <- days(@today)} value={d} selected={@day == d}>{d}</option>
          </select>
        </label>
        <input type="hidden" name="show" value={@show} />
      </form>

      <p :if={@runs == []} class="empty">No work was handed in in this period.</p>

      <section :if={@runs != []} class="batch worth" aria-label="How well the PCs worked as one">
        <div :if={@lanes}>
          <p class="big">{number(@lanes.pool)} of your {@lanes.total} lanes were at work</p>
          <p class="small">
            A lane is one thread of a processor. All your PCs together have {@lanes.total}. This is the average while there was work.
          </p>
        </div>
        <div :if={@lanes} class="lanes" role="img" aria-label={Enum.map_join(kinds(@lanes), ", ", fn {_, name, _, n} -> "#{name}: #{number(n)}" end)}>
          <i :for={{kind, name, _, n} <- kinds(@lanes)} class={"l-#{kind}"} style={"flex-grow:#{n}"} title={"#{name}: #{number(n)} of #{@lanes.total} lanes"}></i>
        </div>
        <table :if={@lanes} class="kinds">
          <tbody>
            <tr :for={{kind, name, why, n} <- kinds(@lanes)}>
              <td class="num">{number(n)}</td>
              <td><i class={"key l-#{kind}"}></i>{name}<span class="small">{why}</span></td>
            </tr>
          </tbody>
        </table>
        <dl>
          <div><dt>Jobs ran for</dt><dd>{long(@open)}</dd><dd class="small">jobs at the same time count once</dd></div>
          <div><dt>Work finished</dt><dd>{long(work(@pcs, :finished))}</dd><dd class="small">all pieces added up</dd></div>
          <div><dt>Failed or stopped</dt><dd>{long(work(@pcs, :lost))}</dd><dd class="small">work that was of no use</dd></div>
          <div>
            <dt>{if length(@pcs) > 1, do: "All #{length(@pcs)} PCs at once", else: "At work"}</dt>
            <dd>{long(Map.get(@together, length(@pcs), 0))}</dd>
            <dd class="small">{share(Map.get(@together, length(@pcs), 0), @open)} of the time there was work</dd>
          </div>
        </dl>
        <div :if={held(assigns) != []}>
          <h2>What held them back</h2>
          <ul class="held"><li :for={text <- held(assigns)}>{text}</li></ul>
        </div>
      </section>

      <section :if={@pcs != []} aria-label="Each PC">
        <h2>Each PC</h2>
        <div class="wide">
          <table>
            <thead>
              <tr>
                <th>PC</th><th class="num">Lanes at work</th><th class="num">Work finished</th><th class="num">Failed or stopped</th>
                <th class="num">CPU temperature</th><th class="num">GPU temperature</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={p <- @pcs}>
                <td><i class={"key k-" <> p.name}></i>{p.hostname}</td>
                <td class="num">{if p.lanes, do: "#{number(p.lanes.pool)} of #{p.lanes.total}", else: "–"}</td>
                <td class="num">{long(seconds(p.finished))}<span class="small">{count(length(p.finished), "piece")}</span></td>
                <td class="num">{long(seconds(p.lost))}<span class="small">{count(length(p.lost), "piece")}</span></td>
                <.degrees :for={{kind, limit} <- [cpu: 90, gpu: 85]} heat={p.heat[kind]} limit={limit} />
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <section :if={@shares != []} aria-label="Who did the work, and why">
        <h2>Who did the work, and why</h2>
        <p class="small">The part of all work each PC did: seconds, times the threads a piece was given. Why it got a piece is written down from version 0.4.0 on.</p>
        <div class="wide">
          <table>
            <thead><tr><th>PC</th><th class="num">Part of the work</th><th>Why it got its pieces</th></tr></thead>
            <tbody>
              <tr :for={s <- @shares}>
                <td><i class={"key k-" <> s.name}></i>{s.hostname}</td>
                <td class="num">{s.percent}%</td>
                <td><span :for={{why, n} <- s.reasons} class="small">{count(n, "piece")}: {why}</span></td>
              </tr>
            </tbody>
          </table>
        </div>
      </section>

      <section :if={@runs != []} aria-label="Jobs">
        <h2>Jobs</h2>
        <div class="wide">
          <table>
            <thead>
              <tr><th>Handed in</th><th>Job</th><th class="num">Took</th><th class="num">Work in it</th><th class="num">Pieces at once</th><th>Result</th></tr>
            </thead>
            <tbody>
              <tr :for={r <- @runs}>
                <td class="time">{time(round(r.from), if(@day == "month", do: 60, else: 900))}</td>
                <td>{title(r)}<span class="small">{what(r, @nodes)}</span></td>
                <td class="num">
                  {long(r.waited)}
                  <span :if={r.alone} class="small">one PC: about {about(r.alone)}</span>
                </td>
                <td class="num">{long(r.work)}</td>
                <td class="num">{number(r.work / max(r.waited, 1))}</td>
                <td class={r.result == "failed" && "error"}>{result(r)}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <p :if={@more > 0} class="empty">And {@more} before that. They are in the numbers above.</p>
        <details phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])} id="how">
          <summary>What is "one PC: about"?</summary>
          <p class="small">
            The only estimate on this page: about how long the same pieces would have taken on just the PC where you handed them in.
            It is only there when both PCs did enough of the same pieces before to compare them. Everything else is measured.
          </p>
        </details>
      </section>

      <section :if={@failing != []} aria-label="What still fails">
        <h2>What still fails</h2>
        <p class="small">Pieces that did not pass the last time they ran.</p>
        <div class="wide">
          <table>
            <thead><tr><th>Last</th><th>Piece</th><th class="num">Times failed</th><th>Why</th></tr></thead>
            <tbody>
              <tr :for={{j, times} <- Enum.take(@failing, 15)}>
                <td class="time">{time(j.at, if(@day == "month", do: 60, else: 900))}</td>
                <td>{j.item}<span class="small">{name({j.type, j.batch})}</span></td>
                <td class="num">{times}</td>
                <td class="why">{j.why}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <p :if={length(@failing) > 15} class="empty">And {length(@failing) - 15} more.</p>
      </section>

      <section :if={@pcs != []} aria-label="How busy and warm each PC was">
        <div class="top">
          <h2 class="grow">How busy and warm each PC was</h2>
          <form phx-change="pick" class="filters">
            <input type="hidden" name="day" value={@day} />
            <label>Show
              <select name="show"><option :for={{id, name, _} <- @metrics} value={id} selected={@show == id}>{name}</option></select>
            </label>
          </form>
        </div>
        <p :if={@show != "temp"} class="small">The height is how full the PC was: the line is half, the top is all of it. Without a bar the pool was off.</p>
        <p :if={@show == "temp"} class="small">From 20 °C at the bottom to 100 °C at the top, the line is 60 °C. Written down from version 0.3.0 on, while MSI Afterburner runs.</p>
        <%= for p <- @pcs do %>
          <.busy :if={@show != "temp"} p={p} at={@at} day={@day} from={@from} length={@length} />
          <.warm :if={@show == "temp"} p={p} day={@day} from={@from} length={@length} />
        <% end %>
      </section>

      <details :if={@runs != []} phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])} id="pieces">
        <summary>Every piece of work</summary>
        <form phx-change="pick" class="filters">
          <input type="hidden" name="day" value={@day} /><input type="hidden" name="show" value={@show} />
          <label>Ran on
            <select name="pc">
              <option value="">All PCs</option>
              <option :for={p <- @pcs} value={p.name} selected={@params["pc"] == p.name}>{p.hostname}</option>
            </select>
          </label>
          <label>Result
            <select name="result">
              <option value="">All</option>
              <option :for={r <- ~w(done failed stopped)} value={r} selected={@params["result"] == r}>{r}</option>
            </select>
          </label>
        </form>
        <p :if={@jobs == []} class="empty">Nothing matches.</p>
        <p :if={@found > length(@jobs)} class="empty">The last {length(@jobs)} of {@found}.</p>
        <table :if={@jobs != []}>
          <thead><tr><th>Ended</th><th>Job</th><th>Piece</th><th>Ran on</th><th>Handed in on</th><th class="num">Threads</th><th class="num">Seconds</th><th>Result</th></tr></thead>
          <tbody>
            <tr :for={j <- @jobs}>
              <td class="time">{time(j.at, 60)}</td><td>{j.batch}</td><td>{j.item}</td><td>{host(@nodes, j.pc)}</td><td>{host(@nodes, j.home)}</td>
              <td class="num">{j.cores}</td><td class="num">{j.seconds}</td>
              <td class={j.result == "failed" && "error"}>{j.result}{j.why && ": #{j.why}"}</td>
            </tr>
          </tbody>
        </table>
      </details>
    </main>
    """
  end

  # ---- parts of the page ----

  attr :heat, :any, required: true
  attr :limit, :integer, required: true

  defp degrees(assigns) do
    ~H"""
    <td class="num">
      <%= if @heat do %>
        {elem(@heat, 0)} °C<span class={["small", elem(@heat, 1) >= @limit && "error"]}>highest {elem(@heat, 1)} °C{if elem(@heat, 1) >= @limit, do: ", hot"}</span>
      <% else %>
        not known
      <% end %>
    </td>
    """
  end

  defp busy(assigns) do
    ~H"""
    <section class={"batch k-" <> @p.name} aria-label={@p.hostname}>
      <div class="top">
        <h3 class="grow">{@p.hostname}</h3>
        <span class="small"><i class="key"></i>Pool</span><span class="small"><i class="key other"></i>Your own programs</span>
      </div>
      <div class="chart" role="img" aria-label={"#{@p.hostname}, use in percent. The numbers are in the table below."}>
        <div :for={{i, v} <- @p.parts} class="col" data-tip={tip(assigns, i, v)}>
          <%= if v do %>
            <i class="rest" style={"height:#{Enum.at(v, @at + 1)}%"}></i><i style={"height:#{Enum.at(v, @at)}%"}></i>
          <% end %>
        </div>
      </div>
      <div class="axis"><span :for={t <- axis(@day, @from, @length)}>{t}</span></div>
      <p class="small">{used(@p, @at)}</p>
      <details phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])} id={"numbers-" <> @p.name}>
        <summary>Numbers</summary>
        <table>
          <thead><tr><th>From</th><th class="num">Pool %</th><th class="num">Your own programs %</th><th class="num">Pieces at a time</th></tr></thead>
          <tbody>
            <tr :for={{i, v} <- @p.parts} :if={v}>
              <td>{time(@from + i * @length, @length)}</td>
              <td class="num">{Enum.at(v, @at)}</td><td class="num">{Enum.at(v, @at + 1)}</td><td class="num">{Enum.at(v, 6)}</td>
            </tr>
          </tbody>
        </table>
      </details>
    </section>
    """
  end

  defp warm(assigns) do
    ~H"""
    <section class={"batch k-" <> @p.name} aria-label={@p.hostname}>
      <div class="top">
        <h3 class="grow">{@p.hostname}</h3>
        <span class="small"><i class="key"></i>CPU</span><span class="small"><i class="key other"></i>GPU</span>
      </div>
      <p :if={@p.heat == %{cpu: nil, gpu: nil}} class="empty">No temperature was written down in this period.</p>
      <div :if={@p.heat != %{cpu: nil, gpu: nil}} class="chart lines" role="img" aria-label={"#{@p.hostname}, temperature. The numbers are in the table below."}>
        <svg viewBox={"0 0 #{length(@p.heat_parts)} 100"} preserveAspectRatio="none" aria-hidden="true">
          <polyline :for={points <- lines(@p.heat_parts, :gpu)} class="gpu" points={points} />
          <polyline :for={points <- lines(@p.heat_parts, :cpu)} class="cpu" points={points} />
        </svg>
        <div :for={{i, h} <- @p.heat_parts} class="col" data-tip={"#{time(@from + i * @length, @length)}: CPU #{degree(h.cpu)}, GPU #{degree(h.gpu)}"}></div>
      </div>
      <div class="axis"><span :for={t <- axis(@day, @from, @length)}>{t}</span></div>
      <details :if={@p.heat != %{cpu: nil, gpu: nil}} phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])} id={"heat-" <> @p.name}>
        <summary>Numbers</summary>
        <table>
          <thead><tr><th>From</th><th class="num">CPU °C</th><th class="num">highest</th><th class="num">GPU °C</th><th class="num">highest</th></tr></thead>
          <tbody>
            <tr :for={{i, h} <- @p.heat_parts} :if={h.cpu || h.gpu}>
              <td>{time(@from + i * @length, @length)}</td>
              <td :for={n <- [h.cpu && elem(h.cpu, 0), h.cpu && elem(h.cpu, 1), h.gpu && elem(h.gpu, 0), h.gpu && elem(h.gpu, 1)]} class="num">{n || "–"}</td>
            </tr>
          </tbody>
        </table>
      </details>
    </section>
    """
  end

  # A line per stretch without a gap. A single point becomes a short line, or nobody would see it.
  defp lines(parts, kind) do
    parts
    |> Enum.chunk_by(fn {_, h} -> h[kind] != nil end)
    |> Enum.filter(fn [{_, h} | _] -> h[kind] end)
    |> Enum.map(fn
      [{i, h}] -> "#{i},#{height(h[kind])} #{i + 1},#{height(h[kind])}"
      list -> Enum.map_join(list, " ", fn {i, h} -> "#{i + 0.5},#{height(h[kind])}" end)
    end)
  end

  defp height({average, _}), do: Float.round(100 - 100 * (min(max(average, @cold), @warm) - @cold) / (@warm - @cold), 1)
  defp degree(nil), do: "not known"
  defp degree({average, _}), do: "#{average} °C"

  # ---- in words ----

  defp kinds(lanes) do
    [
      {:pool, "At work for the pool", ""},
      {:own, "In use by your own programs", ""},
      {:kept, "Kept free for you", "so that the PC you use stays quick"},
      {:missed, "Free, although pieces were waiting", "for files, for compiling, for the graphics card, or too small a gap for a piece"},
      {:nothing, "Free, nothing left to hand out", "the last pieces of a job were running"},
      {:away, "Of a PC that was not in the pool", ""}
    ]
    |> Enum.map(fn {kind, name, why} -> {kind, name, why, lanes[kind]} end)
    |> Enum.filter(fn {kind, _, _, n} -> kind == :pool or n >= 0.05 end)
  end

  defp held(a) do
    crowded = for {pc, program, percent, minutes} <- a.crowders, do: "#{host(a.nodes, pc)}: #{program} used about #{percent}% of it for #{long(minutes * 60)}, while pieces waited"

    away =
      for %{lanes: %{away: n} = l} = p <- a.pcs, minutes = round(n / l.total * l.minutes), minutes >= 2 do
        "#{p.hostname} was not in the pool for #{long(minutes * 60)} while there was work"
      end

    again = a.failing |> Enum.filter(fn {_, times} -> times > 1 end) |> length()
    failed = if again > 0, do: ["#{count(again, "piece")} failed more than once and still #{if again == 1, do: "does", else: "do"}. They are listed below"], else: []
    crowded ++ away ++ failed
  end

  defp work(pcs, kind), do: pcs |> Enum.flat_map(& &1[kind]) |> seconds()
  defp seconds(jobs), do: jobs |> Enum.map(& &1.seconds) |> Enum.sum()

  defp result(%{result: "done"}), do: "done"
  defp result(%{result: "failed"} = r), do: "#{r.failed} of #{r.pieces} failed"
  defp result(_), do: "stopped"

  defp title(%{names: names}) do
    named = names |> Enum.map(&name/1) |> Enum.uniq()
    if length(named) > 3, do: Enum.join(Enum.take(named, 3), ", ") <> " and #{length(named) - 3} more", else: Enum.join(named, ", ")
  end

  defp name({"phloem-build", name}), do: called("Phloem build", name, "build")
  defp name({"godot-shots", name}), do: called("Screenshots", name, nil)
  defp name({"phloem-" <> _, name}), do: called("Phloem check", String.replace(name, ~r/-(tests|godot)$/, ""), "check")
  defp name({_, name}), do: name
  defp called(what, usual, usual), do: what
  defp called(what, name, _), do: "#{what} (#{name})"

  defp what(r, nodes), do: "#{count(r.pieces, "piece")} on #{r.by |> Map.keys() |> Enum.sort() |> Enum.map_join(" and ", &host(nodes, &1))}"

  defp share(s, all), do: "#{round(100 * s / max(all, 1))}%"
  defp count(1, what), do: "1 #{what}"
  defp count(n, what), do: "#{n} #{what}s"
  defp number(n), do: :erlang.float_to_binary(n / 1, decimals: 1)

  # An estimate in steps, so that it does not look exact.
  defp about(s) when s < 5, do: long(max(s, 1))
  defp about(s) when s < 60, do: long(max(round(s / 5) * 5, 5))
  defp about(s) when s < 600, do: long(round(s / 10) * 10)
  defp about(s) when s < 3600, do: long(round(s / 60) * 60)
  defp about(s), do: long(round(s / 300) * 300)

  defp long(s) do
    s = round(s)

    cond do
      s < 1 -> "none"
      s < 60 -> "#{s} s"
      s < 600 and rem(s, 60) > 0 -> "#{div(s, 60)} min #{rem(s, 60)} s"
      round(s / 60) < 60 -> "#{round(s / 60)} min"
      rem(round(s / 60), 60) == 0 -> "#{div(round(s / 60), 60)} h"
      true -> "#{div(round(s / 60), 60)} h #{rem(round(s / 60), 60)} min"
    end
  end

  defp days(today), do: for(i <- 1..60, do: today |> Date.from_iso8601!() |> Date.add(-i) |> Date.to_iso8601())
  defp host(nodes, name), do: Enum.find_value(nodes, name, &(&1.name == name && &1.hostname))

  defp tip(a, i, nil), do: time(a.from + i * a.length, a.length) <> ": off"
  defp tip(a, i, v), do: "#{time(a.from + i * a.length, a.length)}: pool #{Enum.at(v, a.at)}%, your own programs #{Enum.at(v, a.at + 1)}%"

  defp axis("month", from, length), do: for(i <- 0..29//5, do: time(from + i * length, length))
  defp axis(_, _, _), do: for(h <- 0..21//3, do: String.pad_leading("#{h}:00", 5, "0"))

  defp used(p, at) do
    use =
      if p.total, do: " On average #{Enum.at(p.total, at)}% was for the pool and #{Enum.at(p.total, at + 1)}% for your own programs.", else: ""

    "The pool was on for #{long(p.hours * 3600)}.#{use}"
  end

  defp time(at, length) do
    {{_, m, d}, {h, min, _}} =
      at |> DateTime.from_unix!() |> DateTime.to_naive() |> NaiveDateTime.to_erl() |> :calendar.universal_time_to_local_time()

    pad = &String.pad_leading(to_string(&1), 2, "0")

    case length do
      86_400 -> "#{pad.(m)}-#{pad.(d)}"
      900 -> "#{pad.(h)}:#{pad.(min)}"
      _ -> "#{pad.(m)}-#{pad.(d)} #{pad.(h)}:#{pad.(min)}"
    end
  end
end
