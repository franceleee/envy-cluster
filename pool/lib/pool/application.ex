defmodule Pool.Application do
  @moduledoc """
  One program, two roles. The coordinator (HP-ENVY) has the queue, the dashboard and the tunnels.
  Every PC, the coordinator too, reports its load and runs jobs.
  """
  use Application

  @impl true
  def start(_type, _args) do
    children = if Application.get_env(:pool, :start, true), do: children(), else: []
    Supervisor.start_link(children, strategy: :one_for_one, max_restarts: 10, max_seconds: 60, name: Pool.Supervisor)
  end

  defp children do
    Pool.Config.load!()
    join_network!()
    File.mkdir_p!(Pool.Config.data([]))

    worker = [
      {Task.Supervisor, name: Pool.Tasks},
      Pool.Files,
      Pool.Lock,
      {DynamicSupervisor, name: Pool.Jobs, strategy: :one_for_one, max_restarts: 1000},
      Pool.Load
    ]

    if Pool.Config.main?() do
      links = for {name, n} <- Pool.Config.get().nodes, name != Pool.Config.me(), n.online, do: {Pool.Link, name}
      web = configure_web()
      worker ++ [{Phoenix.PubSub, name: Pool.PubSub}, {Pool.Queue, []}] ++ links ++ [web]
    else
      worker ++ [Pool.Lifeline]
    end
  end

  defp join_network! do
    cookie = Pool.Config.data("cookie") |> File.read!() |> String.trim()
    byte_size(cookie) >= 40 || raise "the cookie file is damaged"
    {:ok, _} = Node.start(Pool.Config.node_name(Pool.Config.me()), :longnames)
    Node.set_cookie(String.to_atom(cookie))
  end

  defp configure_web do
    cookie = File.read!(Pool.Config.data("cookie"))
    port = Pool.Config.get().web_port

    options = [
      server: true,
      http: [ip: {127, 0, 0, 1}, port: port],
      check_origin: ["http://127.0.0.1:#{port}", "http://localhost:#{port}"],
      secret_key_base: Base.encode16(:crypto.hash(:sha512, "web" <> cookie))
    ]

    Application.put_env(:pool, Pool.Web.Endpoint, Keyword.merge(Application.get_env(:pool, Pool.Web.Endpoint), options))
    Pool.Web.Endpoint
  end
end
