import Config

config :phoenix, :json_library, Jason

config :pool, Pool.Web.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "127.0.0.1"],
  render_errors: [formats: [html: Pool.Web.Errors, json: Pool.Web.Errors], layout: false],
  pubsub_server: Pool.PubSub,
  live_view: [signing_salt: "envy-pool"]

config :logger, :default_formatter, format: "$date $time [$level] $message\n"

if config_env() == :prod, do: config(:logger, level: :info)

if config_env() == :test do
  config :pool, start: false
  config :logger, level: :warning
end
