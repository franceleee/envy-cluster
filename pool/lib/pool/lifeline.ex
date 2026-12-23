defmodule Pool.Lifeline do
  @moduledoc "Ends the service on a worker when the coordinator has been away for 5 minutes, so it never lingers. The coordinator starts it again."
  use GenServer
  require Logger

  @check 15_000
  @patience 300_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    Process.send_after(self(), :check, @check)
    {:ok, System.monotonic_time(:millisecond)}
  end

  @impl true
  def handle_info(:check, seen) do
    now = System.monotonic_time(:millisecond)
    Process.send_after(self(), :check, @check)

    cond do
      Pool.Config.node_name(Pool.Config.get().main) in Node.list() ->
        {:noreply, now}

      now - seen > @patience ->
        Logger.info("the coordinator is gone, stopping")
        System.stop()
        {:noreply, now}

      true ->
        {:noreply, seen}
    end
  end
end
