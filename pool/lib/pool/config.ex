defmodule Pool.Config do
  @moduledoc """
  Who is in the pool. Read once from `cluster.json`, which install.ps1 puts next to the app.

  POOL_HOME is the installed folder, POOL_NODE this PC's alias in cluster.json.
  """

  def load! do
    home = System.fetch_env!("POOL_HOME") |> Path.expand()
    json = home |> Path.join("cluster.json") |> File.read!() |> Jason.decode!()
    put(parse(json, System.fetch_env!("POOL_NODE"), home))
  end

  def put(config), do: :persistent_term.put(__MODULE__, config)
  def get, do: :persistent_term.get(__MODULE__)

  def parse(json, me, home) do
    nodes =
      for %{"pool" => p} = n <- json["nodes"], into: %{} do
        {n["alias"],
         %{
           name: n["alias"],
           hostname: if(n["hostname"] in [nil, "TBD"], do: String.capitalize(n["alias"]), else: n["hostname"]),
           known: n["hostname"] not in [nil, "TBD"],
           cpu: n["cpu"],
           ip: if(n["ip"] in [nil, "TBD"], do: nil, else: n["ip"]),
           ssh: p["ssh"] || n["alias"],
           home: p["home"],
           # How much graphics memory it has of its own. Only used to compare PCs.
           gpu_gb: p["gpu_gb"] || 0,
           # When it makes no difference, the PC that uses less electricity gets the work.
           thirst: if(p["laptop"], do: 0, else: 1),
           port: p["port"],
           gpu_slots: p["gpu_slots"] || 0,
           battery_min: p["battery_min"],
           tools: p["tools"] || %{},
           env: p["env"] || %{},
           web_port: p["web_port"],
           online: n["status"] == "online"
         }}
      end

    Map.has_key?(nodes, me) || raise "#{me} has no \"pool\" part in cluster.json"

    %{
      me: me,
      web_port: nodes[me].web_port || json["pool"]["web_port"],
      tools: Map.merge(json["pool"]["tools"], nodes[me].tools),
      env: nodes[me].env,
      nodes: nodes,
      home: home
    }
  end

  def me, do: get().me
  def home(parts), do: Path.join([get().home | List.wrap(parts)])
  def data(parts), do: home(["data" | List.wrap(parts)])
  def helper, do: home("pool-helper.exe")

  def node_name(name), do: :"#{name}@127.0.0.1"
  def short(node), do: node |> to_string() |> String.split("@") |> hd()

  @doc "The programs this PC has, by the names the task files use."
  def tools do
    # A PC without a drive E: has the same folders on the drive of the pool.
    <<drive::binary-size(1), _::binary>> = get().home

    for {name, <<_, rest::binary>> = pattern} <- get().tools,
        [path | _] <- [Path.wildcard(pattern) ++ Path.wildcard(drive <> rest)],
        into: %{},
        do: {name, path}
  end
end
