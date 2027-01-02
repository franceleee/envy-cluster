defmodule Pool.QueueTest do
  use ExUnit.Case
  alias Pool.Queue

  @may %{mode: :free, cores: 3, limit: 4, gpu: 0, ram: 8000}
  @report %{cores: 4, ram_total: 16000, ram_free: 9000, tools: [], jobs: %{}, lead: "a", may: @may}

  setup do
    dir = Path.expand("envy-pool-test-#{System.unique_integer([:positive])}", System.tmp_dir!())
    project = Path.join(dir, "project [1]")
    File.mkdir_p!(Path.join(project, "sub"))
    File.write!(Path.join(project, "sub/a.txt"), "hello")
    File.mkdir_p!(Path.join(dir, "tasks"))

    File.write!(
      Path.join(dir, "tasks/t.json"),
      Jason.encode!(%{name: "t", files: ["sub/**"], run: ["x", "{item}"], needs: %{cores: 1, ram_mb: 100}})
    )

    nodes =
      Map.new(["a", "b"], &{&1, %{name: &1, hostname: &1, cpu: "", port: 1, gpu_slots: 0, gpu_gb: 0, thirst: 0, online: true}})

    Pool.Config.put(%{me: "a", web_port: 0, tools: %{}, env: %{}, nodes: nodes, home: dir})
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, project: project, q: start(dir)}
  end

  # Jobs are not started: the test gets them and answers as the PC would.
  defp start(dir) do
    me = self()
    launch = fn node, spec, _, _ -> send(me, {:given, node, spec}) end
    to_host = fn node, what -> send(me, {:host, node, what}) end
    options = [name: :q, file: Path.join(dir, "queue.bin"), wait: 0, launch: launch, host: to_host, post: fn _, _ -> :ok end]
    q = start_supervised!({Queue, options}, restart: :temporary)
    send(q, :tick)
    q
  end

  # A PC says how it is. The first time it joins.
  defp report(q, node, may \\ %{}, more \\ %{}) do
    unless node == "a",
      do: GenServer.cast(q, {:join, node, %{batches: %{}, tasks: %{}, seconds: %{}, off: MapSet.new(), events: [], next: 1}})

    GenServer.cast(q, {:report, node, Map.merge(%{@report | may: Map.merge(@may, may)}, more)})
  end

  defp order(c, items), do: %{"type" => "t", "name" => "test", "project" => c.project, "items" => items}

  defp given(n) do
    for _ <- 1..n//1 do
      assert_receive {:given, node, spec}
      {node, spec}
    end
  end

  defp job({node, spec}, q, what), do: GenServer.cast(q, {:job, spec.key, node, what})
  defp done(q, given), do: job(given, q, {:done, [], 1.0})
  defp batch(q), do: hd(Queue.view(q).batches)

  defp settled(q) do
    Enum.find_value(1..50, fn _ -> (batch(q).status not in [:working, :finishing] && batch(q)) || (Process.sleep(20) && nil) end)
  end

  test "a batch goes to both PCs and ends", c do
    report(c.q, "a")
    report(c.q, "b")
    assert {:ok, "a-1"} = Queue.submit(order(c, ~w(1 2 3 4 5 6 7 8)), c.q)
    first = given(6)
    refute_receive {:given, _, _}, 50
    assert Enum.frequencies_by(first, &elem(&1, 0)) == %{"a" => 3, "b" => 3}
    for x <- first, do: done(c.q, x)
    for x <- given(2), do: done(c.q, x)
    assert %{status: :done, done: 8} = settled(c.q)
  end

  test "a batch that somebody waited for stops when they are gone, others go on", c do
    stop_supervised!(Queue)
    me = self()
    launch = fn node, spec, _, _ -> send(me, {:given, node, spec}) end
    options = [name: :q, file: Path.join(c.dir, "other.bin"), wait: 0, unwanted_after: 700, launch: launch, host: fn _, _ -> :ok end, post: fn _, _ -> :ok end]
    q = start_supervised!({Queue, options}, restart: :temporary)
    send(q, :tick)
    report(q, "a")
    {:ok, left} = Queue.submit(order(c, ["1"]), q)
    {:ok, other} = Queue.submit(order(c, ["2"]), q)
    given(2)
    status = fn id -> Enum.find(Queue.view(q).batches, &(&1.id == id)).status end
    for _ <- 1..6, do: {Queue.wanted(left, q), Process.sleep(200)}
    assert status.(left) == :working
    Process.sleep(1600)
    assert status.(left) == :cancelled
    assert status.(other) == :working
  end

  test "projects that are alike share a folder, others do not", c do
    File.write!(Path.join(c.dir, "tasks/o.json"), Jason.encode!(%{name: "o", files: ["**"], prune: ["target"], own: true, run: ["x"], needs: %{cores: 1, ram_mb: 100}}))
    report(c.q, "a")
    o = %{"type" => "o", "name" => "o", "project" => c.project, "items" => ["1"]}
    {:ok, _} = Queue.submit(Map.put(o, "like", "github.com/x/y"), c.q)
    {:ok, _} = Queue.submit(o, c.q)
    names = for {_, spec} <- given(2), do: spec.own.project
    assert "github.com/x/y" in names
    assert Enum.any?(names, &String.contains?(&1, "project [1]"))
  end

  test "a PC that drops out loses its tasks to the other, and its late answers do not count", c do
    report(c.q, "a")
    report(c.q, "b")
    {:ok, _} = Queue.submit(order(c, ~w(1 2 3 4)), c.q)
    {gone, stay} = Enum.split_with(given(4), &(elem(&1, 0) == "b"))
    assert gone != []
    send(c.q, {:nodedown, :"b@127.0.0.1"})
    for x <- gone, do: done(c.q, x)
    assert batch(c.q).done == 0
    for x <- stay, do: done(c.q, x)
    again = given(length(gone))
    assert Enum.all?(again, &(elem(&1, 0) == "a"))
    for x <- again, do: done(c.q, x)
    assert %{status: :done, tasks: tasks} = settled(c.q)
    assert Enum.count(tasks, &(&1.drops == 1)) == length(gone)
    assert Enum.all?(tasks, &(&1.node == "a"))
  end

  test "a failed task is tried once more on the other PC, then the batch fails", c do
    report(c.q, "a")
    report(c.q, "b")
    {:ok, _} = Queue.submit(order(c, ["1"]), c.q)
    [{one, _} = x] = given(1)
    job(x, c.q, {:failed, "exit code 1"})
    [{two, _} = x] = given(1)
    assert one != two
    job(x, c.q, {:failed, "exit code 1"})
    assert %{status: :failed, error: error} = settled(c.q)
    assert error =~ "exit code 1"
  end

  test "a failure that would only come back is not tried again", c do
    type = %{name: "t", files: ["sub/**"], run: ["x"], needs: %{cores: 1, ram_mb: 100}, final: ["stopped after"]}
    File.write!(Path.join(c.dir, "tasks/t.json"), Jason.encode!(type))
    report(c.q, "a")
    report(c.q, "b")
    {:ok, _} = Queue.submit(order(c, ["1", "2"]), c.q)
    [one, two] = given(2)
    job(one, c.q, {:failed, "stopped after 300 seconds"})
    refute_receive {:given, _, _}, 100
    # Another failure still gets its second try.
    job(two, c.q, {:failed, "exit code 1"})
    done(c.q, hd(given(1)))
    assert %{status: :failed, done: 1} = settled(c.q)
  end

  test "pieces that took longest before are handed out first", c do
    today = NaiveDateTime.local_now() |> NaiveDateTime.to_date()
    File.mkdir_p!(Path.join(c.dir, "data/usage"))
    line = fn item, s -> ["j", System.os_time(:second) - 5, "x", "t", item, "a", 1, s, "done", nil, "a-0", 1, false] end
    lines = for {item, s} <- [{"1", 3}, {"2", 80}, {"3", 20}], do: [Jason.encode!(line.(item, s)), "\n"]
    File.write!(Path.join(c.dir, "data/usage/a-#{Calendar.strftime(today, "%Y-%m")}.jsonl"), lines)
    {:ok, _} = Queue.submit(order(c, ~w(1 2 3)), c.q)
    report(c.q, "a", %{cores: 1})
    [{_, spec} = x] = given(1)
    assert spec.vars["item"] == "2"
    done(c.q, x)
    [{_, spec}] = given(1)
    assert spec.vars["item"] == "3"
  end

  test "a failure on one PC only is remembered, and what the last try left is kept", c do
    report(c.q, "a")
    report(c.q, "b")
    {:ok, _} = Queue.submit(order(c, ["1", "2"]), c.q)
    [one, two] = given(2)
    job(one, c.q, {:failed, "no", ["log.txt"]})
    [{other, _} = again] = given(1)
    done(c.q, again)
    done(c.q, two)
    b = settled(c.q)
    assert b.status == :done

    assert [%{status: :done, node: ^other, earlier: earlier, log: nil}, %{earlier: nil}] =
             Enum.sort_by(b.tasks, & &1.item) |> Enum.map(&Map.put_new(&1, :earlier, nil))

    assert earlier =~ ": no"

    {:ok, _} = Queue.submit(order(c, ["3"]), c.q)
    for _ <- 1..2, do: job(hd(given(1)), c.q, {:failed, "no", ["log.txt"]})
    assert %{status: :failed, tasks: [%{log: log}]} = settled(c.q)
    assert log =~ "results/a-2-0-2"
  end

  defp prepared(c) do
    type = %{name: "t", files: ["sub/**"], run: ["x"], needs: %{cores: 1, ram_mb: 100}, prepare: %{cache: "c", run: ["y"]}}
    File.write!(Path.join(c.dir, "tasks/t.json"), Jason.encode!(type))
  end

  test "a task that waits for a PC to prepare goes to one that is ready", c do
    prepared(c)
    report(c.q, "a", %{cores: 1})
    report(c.q, "b", %{cores: 1})
    {:ok, _} = Queue.submit(order(c, ["1", "2"]), c.q)
    [{fast, _} = one, {slow, _} = two] = given(2)
    for x <- [one, two], do: job(x, c.q, :preparing)
    refute_receive {:given, _, _}, 700
    job(one, c.q, :running)
    done(c.q, one)
    assert fast != slow
    assert_receive {:given, ^fast, again}, 2000
    done(c.q, {fast, again})
    assert settled(c.q).status == :done
  end

  test "what an earlier batch prepared does not make a waiting task move", c do
    prepared(c)
    report(c.q, "a", %{cores: 1})
    report(c.q, "b", %{cores: 1})
    {:ok, _} = Queue.submit(order(c, ["1", "2"]), c.q)
    for x <- given(2), do: done(c.q, x)
    assert settled(c.q).status == :done
    {:ok, _} = Queue.submit(order(c, ["3"]), c.q)
    [x] = given(1)
    job(x, c.q, :preparing)
    refute_receive {:given, _, _}, 1300
    done(c.q, x)
    assert settled(c.q).status == :done
  end

  test "a PC gets as much as it has room for now, and paused jobs are shown", c do
    report(c.q, "a", %{cores: 0})
    {:ok, _} = Queue.submit(order(c, ~w(1 2 3 4)), c.q)
    refute_receive {:given, _, _}, 50
    report(c.q, "a", %{cores: 2})
    jobs = given(2)
    refute_receive {:given, _, _}, 50
    report(c.q, "a", %{cores: 0}, %{jobs: Map.new(jobs, fn {_, spec} -> {spec.key, true} end)})
    assert hd(Queue.view(c.q).nodes).paused == 2
    report(c.q, "a", %{cores: 3}, %{jobs: Map.new(jobs, fn {_, spec} -> {spec.key, false} end)})
    given(1)
    assert hd(Queue.view(c.q).nodes).paused == 0
  end

  test "a job that is gone is done again, and one that should not run is stopped", c do
    report(c.q, "a")
    {:ok, _} = Queue.submit(order(c, ["1"]), c.q)
    [{_, spec}] = given(1)
    for _ <- 1..3, do: report(c.q, "a", %{}, %{jobs: %{"old" => false}})
    assert_receive {:host, "a", {:stop, "old"}}
    assert_receive {:given, _, again}, 4000
    assert again.key != spec.key
  end

  test "a PC that was turned off gets nothing", c do
    :ok = Queue.take_jobs("a", false, c.q)
    report(c.q, "a")
    {:ok, _} = Queue.submit(order(c, ["1"]), c.q)
    refute_receive {:given, _, _}, 50
    :ok = Queue.take_jobs("a", true, c.q)
    given(1)
  end

  test "a heavy job leaves the PC that somebody starts to use, and the reason is known", c do
    report(c.q, "a")
    report(c.q, "b")
    {:ok, _} = Queue.submit(order(c, ["1"]), c.q)
    [{first, spec}] = given(1)
    assert is_binary(spec.about.why)
    other = if first == "a", do: "b", else: "a"
    used = %{mode: :light, cores: 0, limit: 0, gentle: 0, used: "you are using it"}
    report(c.q, first, used, %{jobs: %{spec.key => true}})
    # Not at once: somebody may only look for a moment.
    refute_receive {:given, _, _}, 1000
    :sys.replace_state(c.q, fn s -> %{s | tasks: Map.new(s.tasks, fn {id, t} -> {id, %{t | paused: t.paused - 21_000}} end)} end)
    key = spec.key
    assert_receive {:host, ^first, {:stop, ^key}}, 2000
    assert_receive {:given, ^other, _}, 2000
    assert Enum.find(Queue.view(c.q).nodes, &(&1.name == first)).used == "you are using it"
  end

  test "small work goes on gently when somebody uses every PC, heavy work waits", c do
    used = %{mode: :light, cores: 0, limit: 2, gentle: 2, used: "you are using it"}
    report(c.q, "a", used)
    {:ok, _} = Queue.submit(Map.put(order(c, ["1"]), "needs", %{"cores" => 3}), c.q)
    refute_receive {:given, _, _}, 100
    {:ok, _} = Queue.submit(order(c, ["2"]), c.q)
    assert [{"a", %{vars: %{"item" => "2"}}}] = given(1)
  end

  test "a job that made sound is not tried on the next PC", c do
    report(c.q, "a")
    report(c.q, "b")
    {:ok, _} = Queue.submit(order(c, ["1"]), c.q)
    job(hd(given(1)), c.q, {:failed, "exit code 9003: stopped because it made sound"})
    refute_receive {:given, _, _}, 200
    assert settled(c.q).status == :failed
  end

  test "cancelling stops the jobs", c do
    report(c.q, "a")
    {:ok, id} = Queue.submit(order(c, ["1"]), c.q)
    [{_, %{key: key}}] = given(1)
    :ok = Queue.cancel(id, c.q)
    assert_receive {:host, "a", {:stop, ^key}}
    assert batch(c.q).status == :cancelled
    assert {:error, _} = Queue.cancel(id, c.q)
    assert {:error, _} = Queue.cancel("a-99", c.q)
  end

  test "a restart loses nothing", c do
    report(c.q, "a")
    {:ok, _} = Queue.submit(order(c, ~w(1 2 3 4)), c.q)
    [one | _] = given(3)
    done(c.q, one)
    given(1)
    stop_supervised!(Queue)
    q = start(c.dir)
    assert %{done: 1, status: :working} = batch(q)
    report(q, "b")

    for {node, _} = x <- given(3) do
      assert node == "b"
      done(q, x)
    end

    assert %{status: :done, done: 4} = settled(q)
  end

  test "a damaged queue file is put aside, not overwritten", c do
    stop_supervised!(Queue)
    File.write!(Path.join(c.dir, "queue.bin"), "rubbish")
    q = start(c.dir)
    assert Queue.view(q).batches == []
    assert [aside] = Path.wildcard(Path.join(c.dir, "queue.bin.damaged-*"))
    assert File.read!(aside) == "rubbish"
  end

  test "a type can put several items in one task", c do
    type = %{name: "t", files: ["sub/**"], run: ["x", "{items}"], needs: %{cores: 1, ram_mb: 100}, per_task: 2}
    File.write!(Path.join(c.dir, "tasks/t.json"), Jason.encode!(type))
    report(c.q, "a")
    {:ok, _} = Queue.submit(order(c, ~w(1 2 3)), c.q)
    assert [["1", "2"], ["3"]] = for({_, spec} <- given(2), do: spec.vars["items"])
    assert %{count: 2, tasks: [%{item: "1 and 1 more"}, %{item: "3"}]} = batch(c.q)
  end

  test "bad orders are refused with a reason", c do
    bad = fn change -> Queue.submit(Map.merge(order(c, ["1"]), change), c.q) end
    assert {:error, _} = bad.(%{"type" => "nope"})
    assert {:error, _} = bad.(%{"name" => "../up"})
    assert {:error, _} = bad.(%{"project" => "C:/no/such/folder"})
    assert {:error, _} = bad.(%{"items" => []})
    assert {:error, _} = bad.(%{"params" => %{"x" => 1}})
  end

  test "a copy of the project arrives whole, and only what is missing is fetched", c do
    big = :crypto.strong_rand_bytes(1_300_000)
    File.write!(Path.join(c.project, "sub/big.bin"), big)
    File.write!(Path.join(c.project, "sub/empty"), "")
    {id, entries} = Pool.Files.snapshot(c.project, ["sub/**"], ["sub/a*"])
    assert Enum.map(entries, &elem(&1, 0)) == ["sub/big.bin", "sub/empty"]
    start_supervised!(Pool.Files)
    {:ok, dir} = Pool.Files.ensure({id, entries})
    assert File.read!(Path.join(dir, "sub/big.bin")) == big
    assert File.read!(Path.join(dir, "sub/empty")) == ""
    out = Path.join(c.dir, "out")
    File.cp_r!(dir, out)
    assert Pool.Files.keep_result(out, "a-1-1-1") |> Enum.sort() == ["sub/big.bin", "sub/empty"]
    refute File.exists?(out)
    assert File.read!(Path.join(c.dir, "data/results/a-1-1-1/sub/big.bin")) == big
    assert_raise RuntimeError, fn -> Pool.Files.safe!("../x") end
    assert Pool.Files.fetch_result("a-1-1-1", ["sub/big.bin"])
    refute Pool.Files.fetch_result("a-1-1-1", ["sub/other"])

    # From another PC, large files come in parts.
    for size <- [0, 1000, 512 * 1024, 1_300_000] do
      data = :crypto.strong_rand_bytes(size)
      File.write!(Path.join(c.dir, "data/results/a-1-1-1/from.bin"), data)
      to = Path.join(c.dir, "copy/to.bin")
      File.rm(to)
      assert Pool.Files.pull("a-1-1-1", "from.bin", to, node())
      assert File.read!(to) == data
    end

    File.rm_rf!(Pool.Config.data("blobs"))
    File.rm_rf!(Pool.Config.data("work"))
    assert {:nowhere, _} = Pool.Files.ensure({id, entries})
  end
end
