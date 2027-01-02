defmodule Pool.Web.Layout do
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>Envy Pool</title>
        <link rel="icon" href="data:," />
        <style>
          <%= Phoenix.HTML.raw(css()) %>
        </style>
        <script defer src="/js/phoenix.min.js"></script>
        <script defer src="/js/phoenix_live_view.min.js"></script>
        <script>
          addEventListener("DOMContentLoaded", () => {
            const token = document.querySelector("meta[name=csrf-token]").content;
            new LiveView.LiveSocket("/live", Phoenix.Socket, {params: {_csrf_token: token}}).connect();
          });
        </script>
      </head>
      <body>{@inner_content}</body>
    </html>
    """
  end

  @external_resource Path.join(__DIR__, "dashboard.css")
  @css File.read!(Path.join(__DIR__, "dashboard.css"))
  defp css, do: @css
end

defmodule Pool.Web.Dashboard do
  @moduledoc "One page: the PCs, the batches and what happened. Changes by itself."
  use Phoenix.LiveView

  @impl true
  def mount(_, _, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Pool.PubSub, "pool")
    {:ok, assign(socket, view: Pool.Queue.view(), open: MapSet.new(), sure: nil)}
  end

  @impl true
  def handle_info({:pool, view}, socket), do: {:noreply, assign(socket, view: view)}

  @impl true
  def handle_event("take", %{"node" => node, "on" => on}, socket) do
    Pool.Queue.take_jobs(node, on == "true")
    {:noreply, assign(socket, view: Pool.Queue.view())}
  end

  def handle_event("ask", %{"id" => id}, socket), do: {:noreply, assign(socket, sure: id)}
  def handle_event("keep", _, socket), do: {:noreply, assign(socket, sure: nil)}

  def handle_event("cancel", %{"id" => id}, socket) do
    Pool.Queue.cancel(id)
    {:noreply, assign(socket, view: Pool.Queue.view(), sure: nil)}
  end

  def handle_event("open", %{"id" => id}, socket) do
    open = socket.assigns.open
    {:noreply, assign(socket, open: if(id in open, do: MapSet.delete(open, id), else: MapSet.put(open, id)))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <main>
      <header class="top">
        <div class="grow">
          <h1>Envy Pool</h1>
          <p>{summary(@view)}</p>
        </div>
        <.link navigate="/usage">Usage and temperatures</.link>
      </header>
      <p class="offline" role="status">The pool service does not answer. Open Envy Pool from the desktop to start it.</p>

      <section class="nodes" aria-label="PCs">
        <article :for={n <- @view.nodes} class={["node", n.mode == :away && "away"]}>
          <div class="top">
            <h2><i class={"key k-" <> n.name} aria-hidden="true"></i>{n.hostname}</h2>
            <button :if={n.online or n.report} phx-click="take" phx-value-node={n.name} phx-value-on={to_string(!n.on)}>
              {if n.on, do: "Stop giving jobs", else: "Give jobs again"}
            </button>
          </div>
          <p class="state">{state(n)}</p>
          <div :if={n.report} class="meters">
            <.meter name="Processor" value={n.report.cpu} text={"#{n.report.cpu}%"} />
            <.meter name="Memory" value={ram(n.report)} text={"#{gb(n.report.ram_free)} GB free of #{gb(n.report.ram_total)}"} />
            <.meter name="Graphics" value={n.report.gpu} text={"#{n.report.gpu}%"} />
          </div>
          <p :if={n.report} class="heat">
            <span>Temperature</span>
            <span :for={{what, t, limit} <- [{"CPU", n.report[:cpu_temp], 90}, {"GPU", n.report[:gpu_temp], 85}]} class="num">
              {what} <%= if t in [nil, 0] do %><b>–</b><% else %><b class={t >= limit && "error"}>{t} °C{if t >= limit, do: ", hot"}</b><% end %>
            </span>
          </p>
          <p :if={n.report && n.report[:cpu_temp] in [nil, 0]} class="small">Open MSI Afterburner on this PC to see its temperature.</p>
          <p class="small">{n.cpu}</p>
          <p :if={n.link} class="small">{n.link}</p>
        </article>
      </section>

      <section aria-label="Batches">
        <h2>Batches</h2>
        <p :if={@view.batches == []} class="empty">
          Nothing yet. Hand in work with <code>pool run</code> in the folder of a project.
        </p>
        <article :for={b <- @view.batches} class="batch">
          <div class="top">
            <h3>{b.name}</h3>
            <span class={"status s-#{b.status}"}>{status(b)}</span>
            <span class="grow"></span>
            <%= if b.status == :working do %>
              <button :if={@sure != b.id} phx-click="ask" phx-value-id={b.id}>Cancel</button>
              <button :if={@sure == b.id} class="danger" phx-click="cancel" phx-value-id={b.id}>Cancel this batch</button>
              <button :if={@sure == b.id} phx-click="keep">Keep it</button>
            <% end %>
            <button phx-click="open" phx-value-id={b.id} aria-expanded={to_string(b.id in @open)}>
              {if b.id in @open, do: "Hide tasks", else: "Show tasks"}
            </button>
          </div>
          <div class="cells" role="img" aria-label={"#{b.done} of #{b.count} tasks done"}>
            <i :for={t <- b.tasks} class={cell(t)} title={"#{t.item}: #{task(t, @view)}"}></i>
          </div>
          <p class="small">
            <span :for={{name, count} <- by_node(b)} class="legend"><i class={"key k-" <> name}></i>{host(@view, name)} {count}</span>
            <span :if={b.result && b.status == :done}>{if b.owed, do: "Waits on #{host(@view, b.finisher)} until #{host(@view, b.home)} is back:", else: "Saved to"} {b.result}</span>
          </p>
          <p :if={b.error} class="error">{b.error}</p>
          <table :if={b.id in @open}>
            <thead><tr><th>Task</th><th>PC</th><th>State</th><th class="num">Seconds</th></tr></thead>
            <tbody>
              <tr :for={t <- b.tasks}>
                <td>{t.item}</td>
                <td>{t.node && host(@view, t.node)}<span :if={t.node && t[:why]} class="small">{t.why}</span></td>
                <td>{task(t, @view)}</td>
                <td class="num">{t.seconds && Float.round(t.seconds / 1, 1)}</td>
              </tr>
            </tbody>
          </table>
        </article>
      </section>

      <section aria-label="What happened">
        <h2>What happened</h2>
        <p :if={@view.events == []} class="empty">Nothing yet.</p>
        <ol>
          <li :for={e <- Enum.take(@view.events, 25)}><time>{clock(e.at)}</time><span>{e.text}</span></li>
        </ol>
      </section>
    </main>
    """
  end

  attr :name, :string, required: true
  attr :value, :integer, required: true
  attr :text, :string, required: true

  defp meter(assigns) do
    ~H"""
    <div class="meter">
      <span>{@name}</span><span class="num">{@text}</span>
      <div class="track" role="meter" aria-label={@name} aria-valuenow={@value} aria-valuemin="0" aria-valuemax="100" aria-valuetext={@text}>
        <i style={"width:#{@value}%"}></i>
      </div>
    </div>
    """
  end

  defp summary(v) do
    here = Enum.filter(v.nodes, & &1.report)
    tasks = for b <- v.batches, t <- b.tasks, do: t.status
    running = Enum.count(tasks, &(&1 == :running))
    queued = Enum.count(tasks, &(&1 == :queued))
    "#{count(length(here), "PC")} connected, #{count(running, "task")} running, #{queued} waiting. #{who(v)}"
  end

  defp who(%{lead: nil}), do: "Looking who hands out the work"
  defp who(v), do: "#{host(v, v.lead)} hands out the work"

  defp count(1, what), do: "1 #{what}"
  defp count(n, what), do: "#{n} #{what}s"

  defp state(%{online: false, mode: :away}), do: "Not in the pool yet"
  defp state(%{mode: :away}), do: "Not connected"
  defp state(%{on: false, jobs: 0}), do: "Gets no jobs, because you turned it off"
  defp state(%{on: false} = n), do: "Finishing #{count(n.jobs, "job")}, then off"
  defp state(%{mode: :busy} = n), do: "In heavy use" <> waits(n)
  defp state(%{mode: :battery} = n), do: "On battery" <> waits(n)
  defp state(%{mode: :light} = n), do: "Left alone, because #{n[:used] || "somebody uses it"}" <> jobs(n) <> if(n.paused > 0, do: ", #{n.paused} paused", else: "")
  defp state(%{mode: :free} = n), do: "Free, the pool may take #{n.cores_may} of #{n.report.cores} threads" <> jobs(n)

  defp waits(%{paused: 0}), do: ", gets no jobs now"
  defp waits(%{paused: n}), do: ", #{count(n, "job")} paused"
  defp jobs(%{jobs: 0}), do: ""
  defp jobs(%{jobs: n}), do: ". Runs #{count(n, "job")}"

  defp status(%{status: :working} = b), do: "#{b.done} of #{b.count} done"
  defp status(%{status: :finishing}), do: "Putting it together"
  defp status(%{status: :done} = b), do: "Done, #{b.count} tasks in #{b.ended - b.made} s"
  defp status(%{status: :failed}), do: "Failed"
  defp status(%{status: :cancelled}), do: "Cancelled"

  defp task(t, v) do
    again = if t.drops > 0, do: " (handed out again #{t.drops}x)", else: ""

    case t do
      %{paused: true} -> "Paused"
      %{status: :running, stage: :files} -> "Getting the files"
      %{status: :running, stage: :preparing} -> "Preparing on #{host(v, t.node)}"
      %{status: :running} -> "Running on #{host(v, t.node)}"
      %{status: :queued} -> "Waiting"
      %{status: :done} -> "Done"
      %{status: :failed} -> "Failed: #{t.error}"
      %{status: :cancelled} -> "Cancelled"
    end <> again
  end

  defp cell(%{status: :done} = t), do: "done k-#{t.node}"
  defp cell(%{status: :running} = t), do: "running k-#{t.node}"
  defp cell(t), do: to_string(t.status)

  defp by_node(b), do: for(t <- b.tasks, t.status == :done, do: t.node) |> Enum.frequencies() |> Enum.sort()
  defp host(v, name), do: Enum.find_value(v.nodes, name, &(&1.name == name && &1.hostname))
  defp ram(r), do: 100 - div(r.ram_free * 100, r.ram_total)
  defp gb(mb), do: :erlang.float_to_binary(mb / 1024, decimals: 1)

  defp clock(at) do
    {{_, m, d}, {h, min, s}} =
      at |> DateTime.from_unix!() |> DateTime.to_naive() |> NaiveDateTime.to_erl() |> :calendar.universal_time_to_local_time()

    pad = &String.pad_leading(to_string(&1), 2, "0")
    "#{pad.(m)}-#{pad.(d)} #{pad.(h)}:#{pad.(min)}:#{pad.(s)}"
  end
end
