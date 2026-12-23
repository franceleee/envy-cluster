defmodule Pool.QueueTest do
  use ExUnit.Case
  alias Pool.Queue

  @report %{
    cpu: 5,
    user_cpu: 5,
    gpu: 0,
    user_gpu: 0,
    ram_free: 9000,
    ram_total: 16000,
    idle: 600,
    full: 0,
    ac: 1,
    battery: 100,
    cores: 4,
    tools: []
  }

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

    nodes = Map.new(["a", "b"], &{&1, %{name: &1, hostname: &1, cpu: "", port: 1, gpu_slots: 0, online: true}})
    Pool.Config.put(%{me: "a", main: "a", web_port: 0, tools: %{}, nodes: nodes, home: dir})
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, project: project, q: start(dir)}
  end

  # Jobs are not started: the test gets them and answers as the PC would.
  defp start(dir) do
    me = self()
    launch = fn node, spec, _ -> send(me, {:given, node, spec}) end
    start_supervised!({Queue, name: :q, file: Path.join(dir, "queue.bin"), launch: launch}, restart: :temporary)
  end

  defp report(q, node, more \\ %{}), do: GenServer.cast(q, {:report, node, Map.merge(@report, more)})
  defp order(c, items), do: %{"type" => "t", "name" => "test", "project" => c.project, "items" => items}

  defp given(n) do
    for _ <- 1..n//1 do
      assert_receive {:given, node, spec}
      {node, spec}
    end
  end

  defp done(q, spec), do: send(q, {:job, spec.key, {:done, [], 1.0}})
  defp batch(q), do: hd(Queue.view(q).batches)

  defp settled(q) do
    Enum.find_value(1..50, fn _ -> (batch(q).status not in [:working, :finishing] && batch(q)) || (Process.sleep(20) && nil) end)
  end

  test "a batch goes to both PCs and ends", c do
    report(c.q, "a")
    report(c.q, "b")
    assert {:ok, 1} = Queue.submit(order(c, ~w(1 2 3 4 5 6 7 8)), c.q)
    first = given(6)
    refute_receive {:given, _, _}, 50
    assert Enum.frequencies_by(first, &elem(&1, 0)) == %{"a" => 3, "b" => 3}
    for {_, spec} <- first, do: done(c.q, spec)
    for {_, spec} <- given(2), do: done(c.q, spec)
    assert %{status: :done, done: 8} = settled(c.q)
  end

  test "a PC that drops out loses its tasks to the other, and its late answers do not count", c do
    report(c.q, "a")
    report(c.q, "b")
    {:ok, _} = Queue.submit(order(c, ~w(1 2 3 4)), c.q)
    jobs = given(4)
    {gone, stay} = Enum.split_with(jobs, &(elem(&1, 0) == "b"))
    assert gone != []
    send(c.q, {:nodedown, :"b@127.0.0.1"})
    for {_, spec} <- gone, do: done(c.q, spec)
    assert batch(c.q).done == 0
    for {_, spec} <- stay, do: done(c.q, spec)
    again = given(length(gone))
    assert Enum.all?(again, &(elem(&1, 0) == "a"))
    for {_, spec} <- again, do: done(c.q, spec)
    assert %{status: :done, tasks: tasks} = settled(c.q)
    assert Enum.count(tasks, &(&1.drops == 1)) == length(gone)
    assert Enum.all?(tasks, &(&1.node == "a"))
  end

  test "a failed task is tried once more on the other PC, then the batch fails", c do
    report(c.q, "a")
    report(c.q, "b")
    {:ok, _} = Queue.submit(order(c, ["1"]), c.q)
    [{one, spec}] = given(1)
    send(c.q, {:job, spec.key, {:failed, "exit code 1"}})
    [{two, spec}] = given(1)
    assert one != two
    send(c.q, {:job, spec.key, {:failed, "exit code 1"}})
    assert %{status: :failed, error: error} = settled(c.q)
    assert error =~ "exit code 1"
  end

  test "a busy PC gets nothing and its jobs are paused, then go on", c do
    report(c.q, "a")
    {:ok, _} = Queue.submit(order(c, ~w(1 2 3 4)), c.q)
    [{_, spec} | _] = given(3)
    send(c.q, {:launched, spec.key, {:ok, self()}})
    report(c.q, "a", %{full: 1})
    assert_receive {:"$gen_cast", {:pause, true}}
    assert Enum.find(Queue.view(c.q).nodes, &(&1.name == "a")).paused == 3
    done(c.q, spec)
    refute_receive {:given, _, _}, 50
    [_ | _] = for _ <- 1..5, do: report(c.q, "a")
    given(1)
    assert Enum.find(Queue.view(c.q).nodes, &(&1.name == "a")).paused == 0
  end

  test "a PC that was turned off gets nothing", c do
    :ok = Queue.take_jobs("a", false, c.q)
    report(c.q, "a")
    {:ok, _} = Queue.submit(order(c, ["1"]), c.q)
    refute_receive {:given, _, _}, 50
    :ok = Queue.take_jobs("a", true, c.q)
    given(1)
  end

  test "cancelling stops the jobs", c do
    report(c.q, "a")
    {:ok, id} = Queue.submit(order(c, ["1"]), c.q)
    [{_, spec}] = given(1)
    send(c.q, {:launched, spec.key, {:ok, self()}})
    :ok = Queue.cancel(id, c.q)
    assert_receive {:"$gen_cast", :stop}
    assert batch(c.q).status == :cancelled
    assert {:error, _} = Queue.cancel(id, c.q)
  end

  test "a restart loses nothing", c do
    report(c.q, "a")
    {:ok, _} = Queue.submit(order(c, ~w(1 2 3 4)), c.q)
    [{_, one} | _] = given(3)
    done(c.q, one)
    given(1)
    stop_supervised!(Queue)
    q = start(c.dir)
    assert %{done: 1, status: :working} = batch(q)
    report(q, "b")

    for {node, spec} <- given(3),
        do:
          (
            assert(node == "b")
            done(q, spec)
          )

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
    {:ok, dir} = Pool.Files.ensure({id, entries}, node())
    assert File.read!(Path.join(dir, "sub/big.bin")) == big
    assert File.read!(Path.join(dir, "sub/empty")) == ""
    assert Pool.Files.send_results(dir, "1-1-1", node()) |> Enum.sort() == ["sub/big.bin", "sub/empty"]
    assert File.read!(Path.join(c.dir, "data/results/1-1-1/sub/big.bin")) == big
    assert_raise RuntimeError, fn -> Pool.Files.safe!("../x") end
  end
end
