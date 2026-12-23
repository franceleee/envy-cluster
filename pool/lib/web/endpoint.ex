defmodule Pool.Web.Endpoint do
  @moduledoc "The dashboard and the interface for pool.ps1. Listens on 127.0.0.1 only."
  use Phoenix.Endpoint, otp_app: :pool

  @session [store: :cookie, key: "_envy_pool", signing_salt: "envy-pool", same_site: "Strict"]

  socket "/live", Phoenix.LiveView.Socket, websocket: [connect_info: [session: @session]], longpoll: false

  plug :only_local
  plug Plug.Static, at: "/js", from: {:phoenix, "priv/static"}, only: ~w(phoenix.min.js)
  plug Plug.Static, at: "/js", from: {:phoenix_live_view, "priv/static"}, only: ~w(phoenix_live_view.min.js)
  plug Plug.Parsers, parsers: [:urlencoded, :json], json_decoder: Jason, length: 1_000_000
  plug Plug.Session, @session
  plug Pool.Web.Router

  # A web page elsewhere can point its own name at 127.0.0.1. It does not get in.
  defp only_local(%{host: host} = conn, _) when host in ["127.0.0.1", "localhost"], do: conn
  defp only_local(conn, _), do: conn |> Plug.Conn.send_resp(403, "local use only") |> Plug.Conn.halt()
end
