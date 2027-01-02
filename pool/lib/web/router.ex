defmodule Pool.Web.Errors do
  def render(template, _), do: Phoenix.Controller.status_message_from_template(template)
end

defmodule Pool.Web.Token do
  @moduledoc "The interface starts programs, so it only answers who can read the token file in the installed folder."
  import Plug.Conn

  def init(o), do: o

  def call(conn, _) do
    token = Pool.Config.data("token") |> File.read!() |> String.trim()
    given = conn |> get_req_header("x-pool-token") |> List.first("")

    if byte_size(token) >= 40 and Plug.Crypto.secure_compare(given, token),
      do: conn,
      else: conn |> put_status(401) |> Phoenix.Controller.json(%{error: "wrong token"}) |> halt()
  end
end

defmodule Pool.Web.Api do
  use Phoenix.Controller, formats: [:json]

  def state(conn, params) do
    if id = params["wanted"], do: Pool.Queue.wanted(id)
    view = Pool.Queue.view()
    nodes = Enum.map(view.nodes, &Map.update!(&1, :report, fn r -> r && Map.delete(r, :tools) end))
    json(conn, %{view | nodes: nodes})
  end

  def submit(conn, order), do: answer(conn, Pool.Queue.submit(order))

  def cancel(conn, %{"id" => id}), do: answer(conn, Pool.Queue.cancel(id))

  def node(conn, %{"name" => name, "on" => on}) when is_boolean(on), do: answer(conn, Pool.Queue.take_jobs(name, on))

  @doc "Stops this PC, or with `all` every PC. The others do not start it again until its next sign-in."
  def stop(conn, params) do
    if params["all"] == true, do: for(n <- Node.list(), do: :erpc.cast(n, __MODULE__, :stop_here, []))
    spawn(&stop_here/0)
    answer(conn, :ok)
  end

  def stop_here do
    File.write!(Pool.Config.data("stopped"), "")
    # The answer still has to get out.
    Process.sleep(500)
    System.stop()
  end

  defp answer(conn, :ok), do: json(conn, %{ok: true})
  defp answer(conn, {:ok, id}), do: json(conn, %{ok: true, id: id})
  defp answer(conn, {:error, why}), do: conn |> put_status(422) |> json(%{error: why})
end

defmodule Pool.Web.Router do
  use Phoenix.Router
  import Phoenix.LiveView.Router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {Pool.Web.Layout, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug Pool.Web.Token
  end

  scope "/", Pool.Web do
    pipe_through :browser
    live "/", Dashboard
    live "/usage", Usage
  end

  scope "/api", Pool.Web do
    pipe_through :api
    get "/state", Api, :state
    post "/batches", Api, :submit
    post "/batches/:id/cancel", Api, :cancel
    post "/nodes/:name", Api, :node
    post "/stop", Api, :stop
  end
end
