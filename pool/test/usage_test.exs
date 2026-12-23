defmodule Pool.UsageTest do
  use ExUnit.Case
  alias Pool.Usage

  test "minutes and jobs are kept and read back" do
    dir = Path.expand("envy-pool-usage-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf!(dir) end)
    Pool.Config.put(%{me: "a", web_port: 0, tools: %{}, env: %{}, nodes: %{}, home: dir})
    pid = start_supervised!(Usage)
    r = %{cpu: 50, user_cpu: 20, gpu: 10, user_gpu: 10, ram_free: 5000, ram_total: 10000, own_ram: 1000, cores: 8}
    Usage.sample(r, 2)
    Usage.sample(%{r | cpu: 30}, 0)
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
    assert %{"a" => %{minutes: [{at, one}, _], jobs: [job]}} = Usage.read(today, today)
    assert one == [20.0, 20.0, 0.0, 10.0, 10.0, 40.0, 1.0, 8.0]
    assert %{pc: "a", home: "b", item: "x \"1\"", seconds: 3.1, result: "failed", cores: 2, id: "b-1", made: 7, gpu: true} = job
    from = Usage.unix(today)
    parts = Usage.parts([{at, one}], from, 900, 100)
    assert [{i, ^one}] = Enum.filter(parts, &elem(&1, 1))
    assert i == div(at - from, 900)
    assert Usage.tail(file, 0) |> byte_size() == Usage.sizes()[file]
    assert Usage.read(Date.add(today, -2), Date.add(today, -1))["a"].jobs == []
  end

  test "the page says what the pool saved" do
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
    minutes = for i <- 0..25, do: ["m", at + i * 60, 10, 50, 0, 0, 5, 40, 1, 4]
    write.("main", minutes ++ before ++ for(i <- 1..5, do: j.(i, i * 60, "main-1", 0)))
    write.("worker", minutes ++ before ++ for(i <- 1..5, do: j.(i + 5, i * 60, "main-1", 0)))
    html = page(nodes)
    # 5 pieces of a minute on each: 5 minutes together, 10 here alone.
    for text <- [
          "The pool saved you about 5 min today",
          "5 min saved",
          "Phloem check",
          "about 10 min",
          "OTHER did 50%",
          "10 pieces on HP-ENVY and OTHER"
        ],
        do: assert(html =~ text)

    refute html =~ "<b>1"
    assert page(nodes, %{"day" => "month", "show" => "ram", "pc" => "worker", "result" => "failed"}) =~ "Nothing matches"
  end

  defp page(nodes, params \\ %{}) do
    socket = Phoenix.Component.assign(%Phoenix.LiveView.Socket{}, nodes: nodes)
    {:noreply, %{assigns: assigns}} = Pool.Web.Usage.handle_params(params, nil, socket)
    assigns |> Pool.Web.Usage.render() |> Phoenix.HTML.Safe.to_iodata() |> IO.iodata_to_binary()
  end
end
