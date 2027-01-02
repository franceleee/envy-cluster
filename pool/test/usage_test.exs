defmodule Pool.UsageTest do
  use ExUnit.Case
  alias Pool.Usage

  test "minutes and jobs are kept and read back" do
    dir = Path.expand("envy-pool-usage-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf!(dir) end)
    Pool.Config.put(%{me: "a", web_port: 0, tools: %{}, env: %{}, nodes: %{}, home: dir})
    pid = start_supervised!(Usage)
    r = %{cpu: 50, user_cpu: 20, gpu: 10, user_gpu: 10, ram_free: 5000, ram_total: 10000, own_ram: 1000, cores: 8}
    warm = Map.merge(r, %{cpu_temp: 70, gpu_temp: 0, top: "game.exe", top_cpu: 30})
    Usage.sample(warm, 2, 5)
    Usage.sample(%{warm | cpu: 30, cpu_temp: 80}, 0, 6)
    send(pid, :minute)

    Usage.job(
      %{batch: "shots", type: "t", item: "x \"1\"", home: "b", id: "b-1", made: 7, gpu: true},
      2,
      3.14,
      "failed",
      "no\nluck"
    )

    :sys.get_state(pid)
    [file] = Usage.files()
    # Half a line, as after a crash, and one after it.
    File.write!(Path.join([dir, "data/usage", file]), "[\"m\",12", [:append])
    Usage.sample(r, 0)
    send(pid, :minute)
    :sys.get_state(pid)
    today = NaiveDateTime.local_now() |> NaiveDateTime.to_date()
    assert %{"a" => %{minutes: [{at, one}, _], more: more, jobs: [job]}} = Usage.read(today, today)
    # The graphics card did not tell its temperature, so there is none, instead of 0 degrees.
    assert is_map_key(more, at)
    [first | _] = Path.join([dir, "data/usage", file]) |> File.read!() |> String.split("\n", trim: true)
    known = first |> Jason.decode!() |> List.last()
    assert %{"cpu_temp" => 75, "cpu_max" => 80, "may" => 5.5, "top" => ["game.exe", 30]} = known
    refute is_map_key(known, "gpu_temp")
    assert one == [20.0, 20.0, 0.0, 10.0, 10.0, 40.0, 1.0, 8.0]
    assert %{pc: "a", home: "b", item: "x \"1\"", seconds: 3.1, result: "failed", cores: 2, id: "b-1", made: 7, gpu: true} = job
    from = Usage.unix(today)
    parts = Usage.parts([{at, one}], from, 900, 100)
    assert [{i, ^one}] = Enum.filter(parts, &elem(&1, 1))
    assert i == div(at - from, 900)
    assert Usage.tail(file, 0) |> byte_size() == Usage.sizes()[file]
    # In the first days of a month there is no file for the days before.
    assert Map.get(Usage.read(Date.add(today, -2), Date.add(today, -1)), "a", %{jobs: []}).jobs == []
  end

  test "the page says how many lanes were at work, and what held them back" do
    dir = Path.expand("envy-pool-usage-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(Path.join(dir, "data/usage"))
    pc = %{cpu: "", gpu_slots: 2, gpu_gb: 0, thirst: 0, online: true}

    pcs =
      for {n, h, p} <- [{"main", "HP-ENVY", 1}, {"worker", "OTHER", 2}],
          into: %{},
          do: {n, Map.merge(pc, %{name: n, hostname: h, port: p})}

    Pool.Config.put(%{me: "main", web_port: 0, tools: %{}, env: %{}, nodes: pcs, home: dir})
    nodes = Pool.Queue.view(start_supervised!({Pool.Queue, name: :usage_q, file: Path.join(dir, "queue.bin")})).nodes
    assert page(nodes) =~ "No work was handed in"

    today = NaiveDateTime.local_now() |> NaiveDateTime.to_date()
    at = Usage.unix(today) + 60
    month = Calendar.strftime(today, "%Y-%m")

    write = fn pc, lines ->
      File.write!(Path.join(dir, "data/usage/#{pc}-#{month}.jsonl"), Enum.map(lines, &[Jason.encode!(&1), "\n"]))
    end

    j = fn i, till, id, made ->
      ["j", at + till, "check-tests", "phloem-tests", "<b>#{i}", "main", 2, 60, "done", nil, id, at + made, false]
    end

    # Both did the same before, so that their speeds are known.
    before = for i <- 1..5, do: j.(i, 1000 + i * 60, "main-0", 1000)
    more = %{cpu_temp: 71, cpu_max: 93, gpu_temp: 50, gpu_max: 55, may: 1.0, top: ["game & co.exe", 40]}
    minutes = for i <- 0..25, do: ["m", at + i * 60, 10, 50, 0, 0, 5, 40, 1, 4, more]
    write.("main", minutes ++ before ++ for(i <- 1..5, do: j.(i, i * 60, "main-1", 0)))
    bad = ["j", at + 200, "check-godot", "phloem-godot", "verify_x", "main", 2, 60, "failed", "stopped after 300 seconds", "main-1", at, true, "the more economical PCs are full"]
    write.("worker", minutes ++ before ++ [bad] ++ for(i <- 1..5, do: j.(i + 5, i * 60, "main-1", 0)))
    html = page(nodes)
    # A tenth of 8 lanes for the pool, half for other programs.
    for text <- [
          "0.8 of your 8 lanes were at work",
          "In use by your own programs",
          "All 2 PCs at once",
          "game &amp; co.exe used about 40% of it",
          "highest 93 °C, hot",
          "Phloem check",
          "11 pieces on HP-ENVY and OTHER",
          "1 of 11 failed",
          "What still fails",
          "Who did the work, and why",
          "1 piece: the more economical PCs are full",
          "verify_x"
        ],
        do: assert(html =~ text)

    refute html =~ "<b>1"
    refute html =~ "°Cfalse"
    assert page(nodes, %{"day" => "month", "show" => "ram", "pc" => "main", "result" => "failed"}) =~ "Nothing matches"
    assert page(nodes, %{"show" => "temp"}) =~ "CPU 71 °C, GPU 50 °C"
  end

  defp page(nodes, params \\ %{}) do
    socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, nodes: nodes)
    {:noreply, %{assigns: assigns}} = Pool.Web.Usage.handle_params(params, nil, socket)
    assigns |> Pool.Web.Usage.render() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
  end
end
