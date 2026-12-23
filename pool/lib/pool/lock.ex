defmodule Pool.Lock do
  @moduledoc """
  Who may use a cache folder on this PC. What is prepared in it is for one copy of the files, so only jobs with that copy
  can use it together. The first of them prepares, the others wait. Jobs with another copy wait until all of them are gone.

  Whoever stops, for whatever reason, is gone.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The caller gets `{:cache, :prepare}` when it has to prepare it, and `{:cache, :ready}` when it can be used."
  def take(cache, copy), do: GenServer.cast(__MODULE__, {:take, cache, copy, self()})

  @doc "The caller has prepared it, and goes on using it."
  def ready(cache), do: GenServer.cast(__MODULE__, {:ready, cache, self()})

  @impl true
  def init(_), do: {:ok, %{}}

  # For each cache: the copy it is for, if that is ready, who uses it (at first only the one that prepares), and who waits.
  @impl true
  def handle_cast({:take, cache, copy, pid}, s) do
    Process.monitor(pid)
    c = Map.get(s, cache, %{copy: nil, ready: false, users: [], line: []})
    {:noreply, Map.put(s, cache, next(%{c | line: c.line ++ [{pid, copy}]}))}
  end

  def handle_cast({:ready, cache, pid}, s) do
    case s[cache] do
      %{users: [^pid]} = c -> {:noreply, Map.put(s, cache, next(%{c | ready: true}))}
      _ -> {:noreply, s}
    end
  end

  @impl true
  def handle_info({:DOWN, _, _, pid, _}, s) do
    gone = fn c -> next(%{c | users: List.delete(c.users, pid), line: Enum.reject(c.line, &(elem(&1, 0) == pid))}) end
    {:noreply, Map.new(s, fn {cache, c} -> {cache, gone.(c)} end)}
  end

  defp next(%{users: [], line: [{pid, copy} | line]} = c) do
    # Also when the copy is the same as before: the folder says itself if it is ready.
    send(pid, {:cache, :prepare})
    %{c | copy: copy, ready: false, users: [pid], line: line}
  end

  defp next(%{ready: true} = c) do
    {same, line} = Enum.split_with(c.line, fn {_, copy} -> copy == c.copy end)
    for {pid, _} <- same, do: send(pid, {:cache, :ready})
    %{c | users: c.users ++ Enum.map(same, &elem(&1, 0)), line: line}
  end

  defp next(c), do: c
end
