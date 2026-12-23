defmodule Pool.JobTest do
  # Real jobs with the real helper, on this PC. The test is the queue.
  use ExUnit.Case
  alias Pool.{Files, Job, Lock}

  setup_all do
    dir = Path.expand("envy-pool-job-#{System.unique_integer([:positive])}", System.tmp_dir!())
    File.mkdir_p!(Path.join(dir, "project"))
    File.write!(Path.join(dir, "project/a.txt"), "hello")
    csc = "C:/Windows/Microsoft.NET/Framework64/v4.0.30319/csc.exe"
    source = Path.expand("helper/pool-helper.cs") |> String.replace("/", "\\")
    out = Path.join(dir, "pool-helper.exe") |> String.replace("/", "\\")
    {_, 0} = System.cmd(csc, ["/nologo", "/target:exe", "/out:" <> out, "/r:System.Drawing.dll", source])
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  setup c do
    File.rm_rf!(Path.join(c.dir, "data"))
    Pool.Config.put(%{me: "a", main: "a", web_port: 0, tools: %{}, env: %{"OWN" => "of this PC"}, nodes: %{}, home: c.dir})
    start_supervised!(Files)
    start_supervised!(Lock)
    %{snapshot: Files.snapshot(Path.join(c.dir, "project"), ["**"], [])}
  end

  defp cmd(line), do: ["cmd.exe", "/d", "/c", line]

  defp job(c, key, more) do
    spec = %{
      key: key,
      queue: self(),
      snapshot: c.snapshot,
      batch: 1,
      prepare: nil,
      env: %{},
      timeout: 30,
      expect: [],
      fail_on: [],
      vars: %{}
    }

    {:ok, pid} = Job.start_link(Map.merge(spec, Map.new(more)))
    pid
  end

  defp ended(key) do
    receive do
      {:job, ^key, result} when is_tuple(result) -> result
    after
      20_000 -> flunk("#{key} did not end")
    end
  end

  defp result(c, key, file), do: File.read!(Path.join([c.dir, "data/results", key, file])) |> String.trim()

  # Leaves one line in the cache for every time it runs.
  @env %{"CACHE" => "{cache}", "FROM" => "{files}", "OUT" => "{out}"}
  defp prepare do
    line = "cd /d %CACHE% && echo x>>count.txt && ping -n 2 127.0.0.1 >nul && copy /y %FROM:/=\\%\\a.txt m.txt >nul"
    %{"cache" => "c", "run" => cmd(line)}
  end

  defp prepared(c), do: File.read!(Path.join(c.dir, "data/cache/c/count.txt")) |> String.split() |> length()

  test "a batch is prepared once, however many jobs start together, and jobs get their environment", c do
    run = cmd("cd /d %CACHE% && type m.txt > %OUT%\\r.txt && echo %OWN%> %OUT%\\o.txt")
    for k <- ["1", "2", "3"], do: job(c, k, prepare: prepare(), env: @env, run: run)
    for k <- ["1", "2", "3"], do: assert({:done, _, _} = ended(k))
    assert result(c, "2", "r.txt") == "hello"
    assert result(c, "3", "o.txt") == "of this PC"
    assert prepared(c) == 1
  end

  test "another copy waits until the first is no longer used, and prepares again", c do
    File.write!(Path.join(c.dir, "project/a.txt"), "changed")
    other = Files.snapshot(Path.join(c.dir, "project"), ["**"], [])
    File.write!(Path.join(c.dir, "project/a.txt"), "hello")
    run = cmd("cd /d %CACHE% && ping -n 3 127.0.0.1 >nul && type m.txt > %OUT%\\r.txt")
    for k <- ["1", "2"], do: job(c, k, prepare: prepare(), env: @env, run: run)
    assert_receive {:job, "1", :running}, 5000
    job(c, "3", snapshot: other, prepare: prepare(), env: @env, run: run)
    for k <- ["1", "2", "3"], do: assert({:done, _, _} = ended(k))
    assert Enum.map(["1", "2", "3"], &result(c, &1, "r.txt")) == ["hello", "hello", "changed"]
    assert prepared(c) == 2
  end

  test "when the one that prepares is stopped, the next one does it", c do
    first = job(c, "1", prepare: prepare(), env: @env, run: cmd("exit 0"))
    assert_receive {:job, "1", :preparing}, 5000
    job(c, "2", prepare: prepare(), env: @env, run: cmd("exit 0"))
    assert_receive {:job, "2", :preparing}, 5000
    GenServer.cast(first, :stop)
    assert {:done, _, _} = ended("2")
  end

  test "failed preparing is told to the rest of the batch, and tried again for the next one", c do
    bad = %{"cache" => "c", "run" => cmd("cd /d %CACHE% && echo x>>count.txt && echo it is broken && exit 1")}
    for k <- ["1", "2"], do: job(c, k, prepare: bad, env: @env, run: cmd("exit 0"))
    for k <- ["1", "2"], do: assert({:failed, "preparing failed (1): it is broken" <> _} = ended(k))
    assert prepared(c) == 1
    job(c, "3", batch: 2, prepare: prepare(), env: @env, run: cmd("exit 0"))
    assert {:done, _, _} = ended("3")
  end

  test "a failed job sends back what it wrote", c do
    job(c, "1", env: %{"OUT" => "{out}"}, run: cmd("echo details> %OUT%\\log.txt& echo went wrong& exit 3"))
    assert {:failed, "exit code 3: went wrong", ["log.txt"]} = ended("1")
    assert result(c, "1", "log.txt") == "details"
  end
end
