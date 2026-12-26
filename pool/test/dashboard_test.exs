defmodule Pool.DashboardTest do
  use ExUnit.Case, async: true

  test "every state can be drawn" do
    report = %{cpu: 40, gpu: 3, ram_free: 4000, ram_total: 16000, cores: 8, cpu_temp: 91, gpu_temp: 47}
    node = %{name: "main", hostname: "HP-ENVY", cpu: "Ryzen", online: true, on: true, mode: :free, link: nil, report: report}
    node = Map.merge(node, %{jobs: 1, cores_used: 2, cores_may: 7, paused: 0})

    task = %{
      item: "<b>x@1</b>",
      status: :done,
      stage: nil,
      seconds: 2,
      error: nil,
      drops: 0,
      fails: 0,
      node: "main",
      paused: false
    }

    batch = %{
      id: "main-1",
      home: "main",
      owed: false,
      finisher: "main",
      name: "one",
      status: :done,
      made: 1,
      ended: 5,
      result: "E:/x.png",
      error: nil,
      count: 1,
      type: "t",
      tasks: [task],
      done: 1
    }

    modes = for m <- [:free, :light, :busy, :battery], on <- [true, false], do: %{node | mode: m, on: on}
    away = %{node | mode: :away, report: nil}
    states = [{:queued, nil}, {:running, :files}, {:running, :running}, {:failed, nil}, {:cancelled, nil}]
    tasks = [task, %{task | paused: true, status: :running} | for({s, g} <- states, do: %{task | status: s, stage: g, drops: 1})]
    batches = for s <- [:done, :working, :finishing, :failed, :cancelled], do: %{batch | status: s, tasks: tasks}
    view = %{lead: "main", nodes: modes ++ [away, %{away | online: false}], batches: batches, events: [%{at: 1, text: "hello"}]}

    html = %{view: view, open: MapSet.new(["main-1"]), sure: "main-1"} |> draw()
    assert html =~ "HP-ENVY"
    assert html =~ "91 °C, hot"
    refute html =~ "Open MSI Afterburner"
    refute html =~ "°Cfalse"
    assert html =~ "Not in the pool yet"
    assert html =~ "handed out again 1x"
    refute html =~ "<b>x@1</b>"
    assert draw(%{view: %{lead: nil, nodes: [], batches: [], events: []}, open: MapSet.new(), sure: nil}) =~ "Nothing yet"
  end

  defp draw(assigns),
    do:
      assigns
      |> Map.put(:__changed__, nil)
      |> Pool.Web.Dashboard.render()
      |> Phoenix.HTML.Safe.to_iodata()
      |> IO.iodata_to_binary()
end
