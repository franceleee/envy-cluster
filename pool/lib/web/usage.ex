defmodule Pool.Web.Usage do
  @moduledoc "How every PC was used: a day in quarters of an hour, or 30 days, and the jobs in it."
  use Phoenix.LiveView
  alias Pool.Usage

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
    read = Usage.read(first, last)
    from = Usage.unix(first)
    {length, count} = if month?, do: {86_400, 30}, else: {900, 96}

    pcs =
      for n <- socket.assigns.nodes, data = read[n.name] do
        %{
          name: n.name,
          hostname: n.hostname,
          parts: Usage.parts(data.minutes, from, length, count),
          total: Usage.parts(data.minutes, from, (count + 1) * length, 1) |> hd() |> elem(1),
          hours: length(data.minutes) / 60,
          jobs: data.jobs
        }
      end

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
      found: length(jobs),
      jobs: jobs |> Enum.sort_by(& &1.at, :desc) |> Enum.take(200)
    )
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, metrics: @metrics, at: List.keyfind(@metrics, assigns.show, 0) |> elem(2))

    ~H"""
    <main>
      <header class="top">
        <div class="grow">
          <h1>Usage</h1>
          <p>What each PC did, for the pool and for everything else</p>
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
        <label>Show
          <select name="show"><option :for={{id, name, _} <- @metrics} value={id} selected={@show == id}>{name}</option></select>
        </label>
        <label>Jobs on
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

      <p :if={@pcs == []} class="empty">Nothing recorded in this period.</p>

      <section :for={p <- @pcs} class={"batch k-" <> p.name} aria-label={p.hostname}>
        <div class="top">
          <h2><i class="key" aria-hidden="true"></i>{p.hostname}</h2>
          <span class="grow"></span>
          <span class="small"><i class="key"></i>Pool</span><span class="small"><i class="key other"></i>Everything else</span>
        </div>
        <div class="chart" role="img" aria-label={"#{p.hostname}, use in percent. The numbers are in the table below."}>
          <div :for={{i, v} <- p.parts} class="col" data-tip={tip(assigns, i, v)}>
            <%= if v do %>
              <i class="rest" style={"height:#{Enum.at(v, @at + 1)}%"}></i><i style={"height:#{Enum.at(v, @at)}%"}></i>
            <% end %>
          </div>
        </div>
        <div class="axis"><span :for={t <- axis(@day, @from, @length)}>{t}</span></div>
        <p class="small">{about(p, @at)}</p>
        <details>
          <summary>Numbers</summary>
          <table>
            <thead><tr><th>From</th><th class="num">Pool %</th><th class="num">Everything else %</th><th class="num">Jobs at a time</th></tr></thead>
            <tbody>
              <tr :for={{i, v} <- p.parts} :if={v}>
                <td>{time(@from + i * @length, @length)}</td>
                <td class="num">{Enum.at(v, @at)}</td><td class="num">{Enum.at(v, @at + 1)}</td><td class="num">{Enum.at(v, 6)}</td>
              </tr>
            </tbody>
          </table>
        </details>
      </section>

      <section aria-label="Jobs">
        <h2>Jobs</h2>
        <p :if={@jobs == []} class="empty">No jobs in this period.</p>
        <p :if={@found > length(@jobs)} class="empty">The last {length(@jobs)} of {@found}.</p>
        <table :if={@jobs != []}>
          <thead><tr><th>Ended</th><th>Work</th><th>Piece</th><th>Ran on</th><th>Handed in on</th><th class="num">Threads</th><th class="num">Seconds</th><th>Result</th></tr></thead>
          <tbody>
            <tr :for={j <- @jobs}>
              <td class="time">{time(j.at, 60)}</td><td>{j.batch}</td><td>{j.item}</td><td>{host(@nodes, j.pc)}</td><td>{host(@nodes, j.home)}</td>
              <td class="num">{j.cores}</td><td class="num">{j.seconds}</td>
              <td class={j.result == "failed" && "error"}>{j.result}{j.why && ": #{j.why}"}</td>
            </tr>
          </tbody>
        </table>
      </section>
    </main>
    """
  end

  defp days(today), do: for(i <- 1..60, do: today |> Date.from_iso8601!() |> Date.add(-i) |> Date.to_iso8601())
  defp host(nodes, name), do: Enum.find_value(nodes, name, &(&1.name == name && &1.hostname))

  defp tip(a, i, nil), do: time(a.from + i * a.length, a.length) <> ": off"
  defp tip(a, i, v), do: "#{time(a.from + i * a.length, a.length)}: pool #{Enum.at(v, a.at)}%, everything else #{Enum.at(v, a.at + 1)}%"

  defp axis("month", from, length), do: for(i <- 0..29//5, do: time(from + i * length, length))
  defp axis(_, _, _), do: for(h <- 0..21//3, do: String.pad_leading("#{h}:00", 5, "0"))

  defp about(p, at) do
    done = Enum.count(p.jobs, &(&1.result == "done"))
    failed = Enum.count(p.jobs, &(&1.result == "failed"))
    work = p.jobs |> Enum.map(& &1.seconds) |> Enum.sum()
    use = if p.total, do: ", on average #{Enum.at(p.total, at)}% for the pool and #{Enum.at(p.total, at + 1)}% for everything else", else: ""
    "On for #{hours(p.hours * 3600)}#{use}. #{done} jobs done, #{failed} failed, #{hours(work)} of work."
  end

  defp hours(s) when s < 60, do: "#{round(s)} s"
  defp hours(s) when s < 3600, do: "#{round(s / 60)} min"
  defp hours(s), do: "#{Float.round(s / 3600, 1)} h"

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
