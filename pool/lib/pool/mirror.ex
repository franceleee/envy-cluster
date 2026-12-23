defmodule Pool.Mirror do
  @moduledoc """
  Fetches what other PCs have and this one may need when they disappear: the files of a batch, and what its tasks made.
  One at a time, in the background. What cannot be fetched now is asked for again when it is needed.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  def files(snapshot), do: GenServer.cast(__MODULE__, {:files, snapshot})
  def results(key, files), do: GenServer.cast(__MODULE__, {:results, key, files})

  @impl true
  def init(_), do: {:ok, nil}

  @impl true
  def handle_cast({:files, snapshot}, s) do
    Pool.Files.prefetch(snapshot)
    {:noreply, s}
  end

  def handle_cast({:results, key, files}, s) do
    Pool.Files.fetch_result(key, files)
    {:noreply, s}
  end
end
