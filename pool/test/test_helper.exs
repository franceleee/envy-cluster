Application.put_env(:elixir, :ansi_enabled, false)
{:ok, _} = Task.Supervisor.start_link(name: Pool.Tasks)
ExUnit.start()
