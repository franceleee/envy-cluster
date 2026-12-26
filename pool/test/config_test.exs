defmodule Pool.ConfigTest do
  # Not at the same time as others: all of them use the same settings.
  use ExUnit.Case

  test "only what is on this PC counts" do
    dir = Path.expand("envy-pool-config-#{System.unique_integer([:positive])}", System.tmp_dir!())
    on_exit(fn -> File.rm_rf!(dir) end)
    File.mkdir_p!(dir)
    File.write!(dir <> "/b.exe", "")
    gone = dir <> "/a.exe"
    tools = %{"x" => [gone, dir <> "/b.*"], "y" => gone, "z" => dir <> "/b.exe"}
    Pool.Config.put(%{tools: tools, env: %{"A" => gone, "B" => dir, "C" => "1"}, home: dir})
    assert Pool.Config.tools() == %{"x" => dir <> "/b.exe", "z" => dir <> "/b.exe"}
    assert Pool.Config.env() == %{"B" => dir, "C" => "1"}
  end
end
