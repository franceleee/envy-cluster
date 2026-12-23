defmodule Pool.UsageTest do
  use ExUnit.Case
  alias Pool.Usage

  test "minutes and jobs are kept and read back" do
    dir = Path.expand("envy-pool-usage-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf!(dir) end)
    Pool.Config.put(%{me: "a", web_port: 0, tools: %{}, env: %{}, nodes: %{}, home: dir})
    pid = start_supervised!(Usage)
    r = %{cpu: 50, user_cpu: 20, gpu: 10, user_gpu: 10, ram_free: 5000, ram_total: 10000, own_ram: 1000}
    Usage.sample(r, 2)
    Usage.sample(%{r | cpu: 30}, 0)
    send(pid, :minute)
    Usage.job(%{batch: "shots", type: "t", item: "x \"1\"", home: "b"}, 2, 3.14, "failed", "no\nluck")
    :sys.get_state(pid)
    [file] = Usage.files()
    # Half a line, as after a crash, and one after it.
    File.write!(Path.join([dir, "data/usage", file]), "[\"m\",12", [:append])
    Usage.sample(r, 0)
    send(pid, :minute)
    :sys.get_state(pid)
    today = NaiveDateTime.local_now() |> NaiveDateTime.to_date()
    assert %{"a" => %{minutes: [{at, one}, _], jobs: [job]}} = Usage.read(today, today)
    assert one == [20.0, 20.0, 0.0, 10.0, 10.0, 40.0, 1.0]
    assert %{pc: "a", home: "b", item: "x \"1\"", seconds: 3.1, result: "failed", cores: 2} = job
    from = Usage.unix(today)
    parts = Usage.parts([{at, one}], from, 900, 100)
    assert [{i, ^one}] = Enum.filter(parts, &elem(&1, 1))
    assert i == div(at - from, 900)
    assert Usage.tail(file, 0) |> byte_size() == Usage.sizes()[file]
    assert Usage.read(Date.add(today, -2), Date.add(today, -1))["a"].jobs == []
  end
end
