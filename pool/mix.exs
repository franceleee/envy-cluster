defmodule Pool.MixProject do
  use Mix.Project

  def project do
    [
      app: :pool,
      version: "0.2.2",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      releases: [pool: [include_executables_for: [:windows], strip_beams: true]]
    ]
  end

  def application, do: [mod: {Pool.Application, []}, extra_applications: [:logger, :crypto]]

  defp deps do
    [
      {:phoenix, "~> 1.8"},
      {:phoenix_live_view, "~> 1.1"},
      {:bandit, "~> 1.8"},
      {:jason, "~> 1.4"}
    ]
  end
end
