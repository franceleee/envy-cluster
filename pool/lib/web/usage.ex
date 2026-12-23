defmodule Pool.Web.Usage do
  @moduledoc """
  What the pool was worth in a day or in 30: the work done, how long it took, and about how long without the pool (Pool.Saved).
  Below that how busy every PC was, and every piece of work.
  """
  use Phoenix.LiveView
  alias Pool.{Saved, Usage}

  @metrics [{"cpu", "Processor", 0}, {"gpu", "Graphics", 2}, {"ram", "Memory", 4}]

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

    pcs =
      for n <- socket.assigns.nodes, data = since(month[n.name], from) do
        %{
          name: n.name,
          hostname: n.hostname,
          parts: Usage.parts(data.minutes, from, length, count),
          total: Usage.parts(data.minutes, from, (count + 1) * length, 1) |> hd() |> elem(1),
          hours: length(data.minutes) / 60,
          jobs: data.jobs
        }
      end

    known = for {name, data} <- month, n = Enum.find(socket.assigns.nodes, &(&1.name == name)), into: %{}, do: {name, size(n, data)}
    history = Enum.flat_map(month, fn {_, data} -> data.jobs end)
    minutes = Map.new(month, fn {name, data} -> {name, data.minutes} end)
    runs = pcs |> Enum.flat_map(& &1.jobs) |> Saved.runs(history, minutes, known)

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
      runs: Enum.take(runs, 100),
      more: max(length(runs) - 100, 0),
      total: Saved.total(runs),
      found: length(jobs),
      jobs: jobs |> Enum.sort_by(& &1.at, :desc) |> Enum.take(200)
    )
  end

  defp since(nil, _), do: nil
  defp since(data, from), do: %{minutes: Enum.filter(data.minutes, &(elem(&1, 0) >= from)), jobs: Enum.filter(data.jobs, &(&1.at >= from))}

  # The PC wrote its number of threads down each minute, except before 0.2.1.
  defp size(n, data) do
    written = Enum.find_value(Enum.reverse(data.minutes), fn {_, values} -> Enum.at(values, 7) end)
    cores = written || (n.report && n.report.cores)
    if cores, do: %{cores: cores, gpu_slots: n.gpu_slots}
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, metrics: @metrics, at: List.keyfind(@metrics, assigns.show, 0) |> elem(2))

    ~H"""
    <main>
      <header class="top">
        <div class="grow">
          <h1>Usage</h1>
          <p>What sharing the work between your PCs was worth</p>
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

      <section :if={@runs != []} class="batch worth" aria-label="What the pool was worth">
        <p class="big">{headline(@total, when_was(@day, @today))}</p>
        <dl>
          <div><dt>Work done</dt><dd>{long(@total.work)}</dd><dd class="small">all pieces added up</dd></div>
          <div><dt>You waited</dt><dd>{long(@total.waited)}</dd><dd class="small">pieces run side by side</dd></div>
          <div>
            <dt>Without the pool</dt>
            <dd>{if @total.alone, do: "about " <> about(@total.alone + @total.waited - @total.known_waited), else: "not known"}</dd>
            <dd class="small">the same work on one PC</dd>
          </div>
        </dl>
        <div class="share" role="img" aria-label={who(@total, @nodes)}>
          <i :for={{pc, s} <- by(@total)} class={"k-" <> pc} style={"flex-grow:#{s}"}></i>
        </div>
        <p class="small">
          <span :for={{pc, s} <- by(@total)} class={"legend k-" <> pc}><i class="key"></i>{host(@nodes, pc)} did {share(s, @total.work)}, {long(s)}</span>
        </p>
        <p :if={@total.unknown > 0 and @total.known > 0} class="small">
          {count(@total.unknown, "job")} could not be estimated, and {if @total.unknown == 1, do: "counts", else: "count"} as no time saved.
        </p>
      </section>

      <section :if={@runs != []} aria-label="Jobs">
        <h2>Jobs</h2>
        <table>
          <thead>
            <tr><th>Handed in</th><th>Job</th><th class="num">Work</th><th class="num">You waited</th><th class="num">Without the pool</th><th class="num">Difference</th></tr>
          </thead>
          <tbody>
            <tr :for={r <- @runs}>
              <td class="time">{time(round(r.from), if(@day == "month", do: 60, else: 900))}</td>
              <td>
                {title(r)}
                <span class={["small", r.failed > 0 && "error"]}>{what(r, @nodes)}</span>
              </td>
              <td class="num">{long(r.work)}</td>
              <td class="num">{long(r.waited)}</td>
              <td class="num">{if r.alone, do: "about " <> about(r.alone), else: "–"}</td>
              <td class="num">{difference(r)}</td>
            </tr>
          </tbody>
        </table>
        <p :if={@more > 0} class="empty">And {@more} before that. They are in the numbers above.</p>
        <details phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])} id="how">
          <summary>How is this estimated?</summary>
          <p class="small">
            "Without the pool" is the same pieces on only the PC where you handed them in, as many side by side as fit in what your
            other programs left free at that moment. For a piece that ran elsewhere it uses how much faster or slower your PC
            usually is with the same pieces. It is rather too low than too high. A dash means that there is too little to compare
            with, or that the job was stopped.
          </p>
        </details>
      </section>

      <section :if={@pcs != []} aria-label="How busy each PC was">
        <div class="top">
          <h2 class="grow">How busy each PC was</h2>
          <form phx-change="pick" class="filters">
            <input type="hidden" name="day" value={@day} />
            <label>Show
              <select name="show"><option :for={{id, name, _} <- @metrics} value={id} selected={@show == id}>{name}</option></select>
            </label>
          </form>
        </div>
        <p class="small">The height is how full the PC was: the line is half, the top is all of it. Without a bar the pool was off.</p>
        <section :for={p <- @pcs} class={"batch k-" <> p.name} aria-label={p.hostname}>
          <div class="top">
            <h3 class="grow">{p.hostname}</h3>
            <span class="small"><i class="key"></i>Pool</span><span class="small"><i class="key other"></i>Your own programs</span>
          </div>
          <div class="chart" role="img" aria-label={"#{p.hostname}, use in percent. The numbers are in the table below."}>
            <div :for={{i, v} <- p.parts} class="col" data-tip={tip(assigns, i, v)}>
              <%= if v do %>
                <i class="rest" style={"height:#{Enum.at(v, @at + 1)}%"}></i><i style={"height:#{Enum.at(v, @at)}%"}></i>
              <% end %>
            </div>
          </div>
          <div class="axis"><span :for={t <- axis(@day, @from, @length)}>{t}</span></div>
          <p class="small">{used(p, @at)}</p>
          <details phx-mounted={Phoenix.LiveView.JS.ignore_attributes(["open"])} id={"numbers-" <> p.name}>
            <summary>Numbers</summary>
            <table>
              <thead><tr><th>From</th><th class="num">Pool %</th><th class="num">Your own programs %</th><th class="num">Pieces at a time</th></tr></thead>
              <tbody>
                <tr :for={{i, v} <- p.parts} :if={v}>
                  <td>{time(@from + i * @length, @length)}</td>
                  <td class="num">{Enum.at(v, @at)}</td><td class="num">{Enum.at(v, @at + 1)}</td><td class="num">{Enum.at(v, 6)}</td>
                </tr>
              </tbody>
            </table>
          </details>
        </section>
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

  # ---- in words ----

  defp headline(%{saved: nil}, _), do: "Too little to compare with yet to say what it saved"

  defp headline(t, day) do
    cond do
      small?(t.saved, t.known_waited) -> "The pool made no real difference #{day}"
      t.saved > 0 -> "The pool saved you about #{about(t.saved)} #{day}"
      true -> "The pool took about #{about(-t.saved)} longer than one PC would have #{day}"
    end
  end

  defp when_was("month", _), do: "in 30 days"
  defp when_was(today, today), do: "today"
  defp when_was(day, _), do: "on #{day}"

  defp difference(%{alone: nil}), do: "–"

  defp difference(r) do
    saved = r.alone - r.waited

    cond do
      small?(saved, r.waited) -> "none"
      saved > 0 -> "#{about(saved)} saved"
      true -> "#{about(-saved)} longer"
    end
  end

  # An estimate is not exact enough to call this a difference.
  defp small?(saved, waited), do: abs(saved) < max(waited * 0.1, 3)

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

  defp what(r, nodes) do
    problem = %{"done" => "", "failed" => ", #{r.failed} failed", "stopped" => ", stopped before the end"}[r.result]
    pcs = r.by |> Map.keys() |> Enum.sort() |> Enum.map_join(" and ", &host(nodes, &1))
    "#{count(r.pieces, "piece")} on #{pcs}#{problem}"
  end

  defp by(total), do: total.by |> Enum.filter(fn {_, s} -> s > 0 end) |> Enum.sort()
  defp who(total, nodes), do: Enum.map_join(by(total), ", ", fn {pc, s} -> "#{host(nodes, pc)} did #{share(s, total.work)}" end)
  defp share(s, all), do: "#{round(100 * s / max(all, 1))}%"
  defp count(1, what), do: "1 #{what}"
  defp count(n, what), do: "#{n} #{what}s"

  # An estimate in steps, so that it does not look exact.
  defp about(s) when s < 5, do: long(max(s, 1))
  defp about(s) when s < 60, do: long(max(round(s / 5) * 5, 5))
  defp about(s) when s < 600, do: long(round(s / 10) * 10)
  defp about(s) when s < 3600, do: long(round(s / 60) * 60)
  defp about(s), do: long(round(s / 300) * 300)

  defp long(s) do
    s = round(s)

    cond do
      s < 1 -> "under 1 s"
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
