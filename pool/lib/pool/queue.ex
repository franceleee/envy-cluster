defmodule Pool.Queue do
  @moduledoc """
  The list of work. Every PC has a copy of it, on disk too, and every PC can take over all of it.

  One of the connected PCs hands out the work, the *lead*. It sends every change of the list to the others at once.
  When it disappears, the most capable PC that is available goes on: jobs that run elsewhere just keep running, and what ran on
  the lost PC is divided over the ones that are left. The lead also passes this on when its owner needs all of it for a while.

  PCs that worked apart and meet again put their lists together (Pool.Merge), and the weaker lead joins the stronger one.

  Work can be handed in, stopped and followed on any PC. The PC it was handed in on is its *home*: the results go there.
  If that one is away when all is done, another puts them together and hands them over when it is back.
  """
  use GenServer
  require Logger
  alias Pool.{Files, Merge, Mirror, Plan, Type}

  @tries 2
  @drops 5
  @move_after 20_000
  @silent_after 15_000
  # What pool-helper says when it stopped a job that made sound. Another PC would make the same sound.
  @loud "stopped because it made sound"
  @keep_batches 50
  # How long after the last word of whoever waits for a batch it is stopped.
  @unwanted_after 60_000
  # After a start, first look who else is there: they may have gone on with this PC's work.
  @look_around 10_000
  # How long the lead may be in full use by its owner before another one takes over.
  @unwell_after 30_000
  @ask_again 10_000

  @list [:batches, :tasks, :seconds, :off, :events, :next]
  @ended [:done, :failed, :cancelled]

  # ---- what others call ----

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Hands in a batch: one task per item, or per few if the type says so. Returns `{:ok, id}` or `{:error, why}`."
  def submit(%{} = order, server \\ __MODULE__) do
    with {:ok, type} <- Type.fetch(order["type"] || ""),
         {:ok, params} <- Type.params(type, order["params"] || %{}),
         {:ok, name} <- name(order["name"]),
         {:ok, project} <- project(order["project"]),
         :ok <- allowed(type, project),
         {:ok, items} <- items(order["items"]) do
      type = adjust(type, order)
      {_, found} = snapshot = Files.snapshot(project, type["files"], type["skip"] || [], type["prune"])

      if found == [] and type["files"] != [],
        do: {:error, "found none of the files this task type needs in #{project}"},
        else: GenServer.call(server, {:submit, type, name, project, params, items, snapshot, Pool.Usage.usual(type["name"], name)})
    end
  end

  def view(server \\ __MODULE__), do: GenServer.call(server, :view)
  def cancel(id, server \\ __MODULE__), do: GenServer.call(server, {:cancel, id})

  @doc "Somebody is waiting for this batch, and says so again and again. When that stops, the batch is of no use any more."
  def wanted(id, server \\ __MODULE__), do: GenServer.cast(server, {:wanted, id})
  def take_jobs(node, yes?, server \\ __MODULE__), do: GenServer.call(server, {:take_jobs, node, yes?})
  def link(node, what), do: GenServer.cast(__MODULE__, {:link, node, what})

  @doc "The number of a batch as people see it. The PC is part of it, so two PCs that work apart never use the same one."
  def public({n, home}), do: "#{home}-#{n}"

  defp name(n) when is_binary(n),
    do: if(n =~ ~r/\A\w[\w.-]{0,79}\z/, do: {:ok, n}, else: {:error, "the name may only have letters, digits, - _ and ."})

  defp name(_), do: {:error, "a name is needed"}

  defp project(p) when is_binary(p) do
    # Path.expand makes the drive letter small.
    <<drive::binary-size(1), rest::binary>> = Path.expand(p)
    path = String.upcase(drive) <> rest
    if Path.type(p) == :absolute and File.dir?(path), do: {:ok, path}, else: {:error, "the project folder #{p} does not exist"}
  end

  defp project(_), do: {:error, "a project folder is needed"}

  defp items([_ | _] = list),
    do: if(Enum.all?(list, &(is_binary(&1) and &1 != "")), do: {:ok, list}, else: {:error, "items must be text"})

  defp items(_), do: {:error, "there is nothing to do"}

  # For any command: what it needs, and files it makes in a folder that is normally left out.
  defp adjust(type, order) do
    needs =
      for {k, v} <- order["needs"] || %{}, k in ["cores", "ram_mb", "gpu", "nvidia"], is_boolean(v) or (is_integer(v) and v > 0), do: {k, v}

    type = Map.update!(type, "needs", &Map.merge(&1, Map.new(needs)))
    # Projects with the same name here use the same folder, such as all clones of one repository.
    type = if is_binary(order["like"]) and order["like"] != "", do: Map.put(type, "like", order["like"]), else: type
    if is_list(order["out"]), do: Map.put(type, "out", Enum.filter(order["out"], &is_binary/1)), else: type
  end

  # A command gets a copy of the whole folder. That must not be somebody's whole life.
  defp allowed(%{"own" => true}, project) do
    path = String.downcase(project)
    user = System.user_home!() |> Path.expand() |> String.downcase()
    folders = for f <- ~w(pictures videos music documents downloads desktop), do: "/" <> f

    cond do
      Path.dirname(path) == path or path == user or String.starts_with?(user, path <> "/") ->
        {:error, "#{project} is too much. Give the folder of the project"}

      String.starts_with?(path, user) and String.ends_with?(path, folders) ->
        {:error, "personal folders are not copied. Give the folder of the project"}

      String.starts_with?(path, user) and path =~ ~r"/(pictures|videos|music)(/|$)" ->
        {:error, "personal folders are not copied. Give the folder of the project"}

      true ->
        :ok
    end
  end

  defp allowed(_, _), do: :ok

  defp title([one]), do: one
  defp title([first | more]), do: "#{first} and #{length(more)} more"

  # ---- the server ----

  @impl true
  def init(opts) do
    # So that terminate can save.
    Process.flag(:trap_exit, true)
    :net_kernel.monitor_nodes(true)
    config = Pool.Config.get()

    s = %{
      batches: %{},
      tasks: %{},
      seconds: %{},
      off: MapSet.new(),
      events: [],
      next: 1,
      me: opts[:me] || config.me,
      nodes: Map.new(config.nodes, fn {k, n} -> {k, Map.merge(n, %{report: nil, at: nil, link: nil})} end),
      # Who hands out the work. nil: not settled, since `since`, and after `wait` this PC does it if it is the best one.
      lead: nil,
      since: now(),
      wait: opts[:wait] || @look_around,
      patience: opts[:unwell_after] || @unwell_after,
      # Has the lead sent its list?
      synced: false,
      # For the lead: who follows it, what they last got, and since when its owner needs all of this PC.
      members: MapSet.new(),
      sent: nil,
      unwell: nil,
      # Handed in here, and results of jobs here, until they are in the lead's list.
      pending: MapSet.new(),
      outbox: %{},
      # How often a PC did not mention a job it should have, or mentioned one it should not have.
      odd: %{},
      asked: %{},
      busy: %{},
      # Batches that somebody waits for, and when that was last said. Only on the PC where that is.
      wanted: %{},
      unwanted_after: opts[:unwanted_after] || @unwanted_after,
      # How much each PC worked lately (Pool.Usage.worn).
      worn: opts[:worn] || %{},
      ticked: now(),
      dirty: true,
      unsaved: false,
      file: Keyword.get_lazy(opts, :file, fn -> Pool.Config.data("queue.bin") end),
      launch: Keyword.get(opts, :launch, &launch/4),
      post: Keyword.get(opts, :post, &GenServer.cast({__MODULE__, Pool.Config.node_name(&1)}, &2)),
      host: Keyword.get(opts, :host, &GenServer.cast({Pool.Host, Pool.Config.node_name(&1)}, &2))
    }

    s = load(s)
    s.host.(s.me, {:lead, nil})
    :timer.send_interval(500, :tick)
    :timer.send_interval(6 * 3_600_000, :clean)
    :timer.send_interval(600_000, :worn)
    send(self(), :worn)
    send(self(), :clean)
    {:ok, s}
  end

  @impl true
  def terminate(_, s), do: save(s)

  @impl true
  def handle_call({:submit, type, name, project, params, items, snapshot, usual}, _, s) do
    id = {s.next, s.me}
    parts = Enum.chunk_every(items, type["per_task"] || 1)
    cache = if c = type["prepare"], do: {c["cache"], elem(snapshot, 0)}

    tasks =
      for {part, i} <- Enum.with_index(parts), into: %{} do
        tid = {id, i}

        {tid,
         %{
           id: tid,
           home: s.me,
           type: type["name"],
           item: title(part),
           items: part,
           # How long it took before, if it is known.
           usual: usual[title(part)],
           needs: Type.needs(type),
           cache: cache,
           status: :queued,
           avoid: [],
           # PCs that lack the program.
           unable: [],
           fails: 0,
           drops: 0,
           turn: 0,
           hold: 0
         }
         |> idle()}
      end

    batch = %{
      id: id,
      home: s.me,
      type: type,
      name: name,
      project: project,
      params: params,
      snapshot: snapshot,
      count: length(parts),
      status: :working,
      made: now_s(),
      ended: nil,
      result: nil,
      # The PC that puts the results together, and whether the home still has to get them.
      finisher: nil,
      owed: false,
      error: nil
    }

    s =
      %{s | next: s.next + 1, pending: MapSet.put(s.pending, id)}
      |> put_batch(batch)
      |> Map.update!(:tasks, &Map.merge(&1, tasks))
      |> save()
      |> hand_in()

    {:reply, {:ok, public(id)}, settled(s)}
  end

  def handle_call(:view, _, s), do: {:reply, picture(s), s}

  def handle_call({:cancel, id}, _, s) do
    case Enum.find(Map.values(s.batches), &(public(&1.id) == id)) do
      nil -> {:reply, {:error, "there is no batch #{id}"}, s}
      %{status: :working} = b -> order(s, {:cancel, b.id})
      _ -> {:reply, {:error, "it already ended"}, s}
    end
  end

  def handle_call({:take_jobs, node, yes?}, _, s) do
    if s.nodes[node], do: order(s, {:take_jobs, node, yes?}), else: {:reply, {:error, "there is no PC #{node}"}, s}
  end

  # Nobody waits for these any more: the program that did was stopped.
  defp unwanted(s) do
    {gone, wanted} = Enum.split_with(s.wanted, fn {_, at} -> now() - at > s.unwanted_after end)

    for {id, _} <- gone, b = Enum.find(Map.values(s.batches), &(public(&1.id) == id)), b.status == :working, reduce: %{s | wanted: Map.new(wanted)} do
      s -> s |> event("#{b.name}: stopped, because nobody waits for it any more") |> to_lead({:cancel, b.id})
    end
  end

  # What only the lead can do.
  defp order(%{lead: nil} = s, _), do: {:reply, {:error, "the PCs are just finding each other, try again in a few seconds"}, s}
  defp order(s, what), do: {:reply, :ok, s |> to_lead(what) |> settled()}

  defp to_lead(%{lead: lead, me: lead} = s, what), do: obey(s, what)

  defp to_lead(s, what) do
    if s.lead, do: s.post.(s.lead, what)
    s
  end

  @impl true
  def handle_cast({:report, name, report}, s) when is_map_key(s.nodes, name) do
    n = %{s.nodes[name] | report: report, at: now()}
    n = if n.link in [nil, :lost], do: %{n | link: :connected}, else: n

    n =
      if n[:known] == false and is_map(report[:who]), do: Map.merge(n, Map.reject(report.who, fn {_, v} -> v == nil end)), else: n

    s = %{put_in(s.nodes[name], n) | dirty: true}
    s = s |> whose_lead(name, report.lead) |> check_jobs(name, report)
    {:noreply, settled(s)}
  end

  def handle_cast({:wanted, id}, s), do: {:noreply, put_in(s.wanted[id], now())}

  def handle_cast({:link, name, what}, s), do: {:noreply, %{put_in(s.nodes[name].link, what) | dirty: true}}

  # From a job on this PC. What it ended with is kept until the lead knows.
  def handle_cast({:job, key, what}, s) do
    s = if is_tuple(what), do: put_in(s.outbox[key], what), else: s
    {:noreply, s |> to_lead({:job, key, s.me, what}) |> settled()}
  end

  # -- between the PCs --

  def handle_cast({:join, from, list}, %{lead: lead, me: lead} = s) do
    s = if from in s.members, do: s, else: event(s, "#{label(s, from)}: joined")
    # Those who were here first get what is new, the one that joins gets all of it.
    s = s |> absorb(list) |> publish()
    s.post.(from, {:list, s.me, Map.take(s, @list)})
    {:noreply, settled(%{s | members: MapSet.put(s.members, from)})}
  end

  def handle_cast({:join, from, _}, s) do
    s.post.(from, {:lead_is, s.me, s.lead})
    {:noreply, s}
  end

  def handle_cast({:lead_is, from, who}, s) do
    cond do
      s.lead == nil and present?(s, who) -> {:noreply, s |> follow(who) |> settled()}
      s.lead == from and who != from -> {:noreply, look(s, 0)}
      true -> {:noreply, s}
    end
  end

  # The lead asks this PC to go on.
  def handle_cast({:take_over, from, list}, %{lead: from} = s), do: {:noreply, s |> adopt(list) |> lead() |> settled()}

  def handle_cast({:list, from, list}, %{lead: from} = s),
    do: {:noreply, %{adopt(s, list) | synced: true} |> send_waiting() |> settled()}

  def handle_cast({:news, from, news}, %{lead: from, synced: true} = s) do
    old = Map.take(s, @list)

    s = %{
      s
      | batches: s.batches |> Map.merge(news.batches) |> Map.drop(news.gone),
        tasks: s.tasks |> Map.merge(news.tasks) |> Map.reject(fn {{id, _}, _} -> id in news.gone end),
        seconds: news.seconds,
        off: news.off,
        events: news.events,
        next: max(s.next, news.next)
    }

    {:noreply, s |> notice(old) |> settled()}
  end

  def handle_cast({:finish, id}, s) do
    b = s.batches[id]
    known? = b != nil and b.status == :finishing

    if known? and {:finish, id} not in Map.values(s.busy) do
      tasks = tasks_of(s, id)
      me = s.me
      {:noreply, work(s, {:finish, id}, fn -> finish(b, tasks, me) end)}
    else
      {:noreply, s}
    end
  end

  def handle_cast({:deliver, id}, s) do
    b = s.batches[id]

    if b && b.owed && {:deliver, id} not in Map.values(s.busy),
      do: {:noreply, work(s, {:deliver, id}, fn -> deliver(b) end)},
      else: {:noreply, s}
  end

  # Everything else is for the lead.
  def handle_cast(what, %{lead: lead, me: lead} = s), do: {:noreply, s |> obey(what) |> settled()}
  def handle_cast(_, s), do: {:noreply, s}

  @impl true
  def handle_info({:launched, key, node, result}, s) do
    t = by_key(s, key, node)

    case result do
      :ok ->
        # Cancelled or moved while it was being started.
        if t == nil, do: s.host.(node, {:stop, key})
        {:noreply, s}

      {:error, :other_lead} when node != s.me and s.lead == s.me ->
        # This PC slept, or the other one was out of reach, and it went on without this one. Its report will tell with whom.
        {:noreply, s |> give_back(t, "has another lead", 0) |> settled()}

      {:error, why} ->
        Logger.warning("#{node} did not start a job: #{inspect(why, limit: 8)}")
        {:noreply, s |> give_back(t, "did not start", 1) |> settled()}
    end
  end

  def handle_info({:nodedown, node}, s) do
    name = Pool.Config.short(node)
    {:noreply, if(s.nodes[name], do: s |> lost(name) |> settled(), else: s)}
  end

  def handle_info({ref, result}, s) when is_map_key(s.busy, ref) do
    Process.demonitor(ref, [:flush])
    {{what, id}, busy} = Map.pop(s.busy, ref)
    message = if what == :finish, do: {:finished, id, s.me, result}, else: {:delivered, id, result}
    {:noreply, %{s | busy: busy} |> to_lead(message) |> settled()}
  end

  def handle_info({:DOWN, ref, _, _, why}, s) when is_map_key(s.busy, ref),
    do: handle_info({ref, {:error, inspect(why, limit: 5)}}, s)

  def handle_info(:tick, s) do
    # After sleep everybody seems silent. Give them time to say something.
    awake? = now() - s.ticked < 5_000
    s = if awake?, do: s, else: %{s | nodes: Map.new(s.nodes, fn {k, n} -> {k, %{n | at: n.at && now()}} end)}
    s = %{s | ticked: now()}
    s = if awake?, do: unwanted(s), else: %{s | wanted: Map.new(s.wanted, fn {id, _} -> {id, now()} end)}

    # A PC that is connected but says nothing is not trusted with work.
    silent = for {name, %{report: r, at: at}} when r != nil <- s.nodes, name != s.me, now() - at > @silent_after, do: name
    s = silent |> Enum.reduce(s, &lost(&2, &1)) |> settle_lead() |> send_waiting()
    s = if s.lead == s.me, do: s |> stranded() |> move_paused() |> move_waiting(), else: s
    s = settled(s)
    if s.dirty && Process.whereis(Pool.PubSub), do: Phoenix.PubSub.local_broadcast(Pool.PubSub, "pool", {:pool, picture(s)})
    s = if s.unsaved, do: save(s), else: s
    {:noreply, %{s | dirty: false}}
  end

  # Reading it takes a moment.
  def handle_info(:worn, s) do
    me = self()
    if Process.whereis(Pool.Usage), do: Task.Supervisor.start_child(Pool.Tasks, fn -> send(me, {:worn, Pool.Usage.worn()}) end)
    {:noreply, s}
  end

  def handle_info({:worn, worn}, s), do: {:noreply, %{s | worn: worn}}

  def handle_info(:clean, s) do
    open = for {id, b} <- s.batches, b.status not in @ended or b.owed, do: id
    keep = for({{id, _}, t} <- s.tasks, id in open, t.done_key, do: t.done_key) ++ Enum.map(open, &result_key/1)
    if Process.whereis(Files), do: Files.clean(keep)
    {:noreply, s}
  end

  def handle_info(_, s), do: {:noreply, s}

  # The last step of everything: hand out what can be, tell the others, and ask who has to do something.
  defp settled(s), do: s |> schedule() |> publish() |> ask()

  # ---- who hands out the work ----

  defp whose_lead(s, name, _) when name == s.me, do: s

  defp whose_lead(s, name, lead) do
    cond do
      # Two leads met.
      s.lead == s.me and lead == name -> if stronger?(s, name, s.me), do: follow(s, name), else: s
      # It follows this PC, but from before a restart.
      s.lead == s.me and lead == s.me and name not in s.members -> tell(s, name, {:lead_is, s.me, nil})
      s.lead == nil and lead == name -> follow(s, name)
      s.lead == name and lead != name and now() - s.since > 6_000 -> look(s, 0)
      true -> s
    end
  end

  defp tell(s, pc, what) do
    s.post.(pc, what)
    s
  end

  defp settle_lead(%{lead: nil} = s) do
    waited = now() - s.since

    cond do
      waited < s.wait -> s
      # The others see the same and come to the same choice. If the chosen one does nothing, any will do.
      best(s, Map.keys(s.nodes)) == s.me or waited > s.wait + 5_000 -> lead(s)
      true -> s
    end
  end

  defp settle_lead(%{lead: lead, me: lead} = s) do
    others = for name <- s.members, name != s.me, available?(s, name), do: name

    cond do
      s.nodes[lead].report == nil or available?(s, lead) or others == [] -> %{s | unwell: nil}
      s.unwell == nil -> %{s | unwell: now()}
      now() - s.unwell < s.patience -> s
      true -> s |> hand_over(best(s, others))
    end
  end

  # The lead never answered.
  defp settle_lead(s), do: if(not s.synced and now() - s.since > 5_000, do: look(s, 0), else: s)

  defp hand_over(s, to) do
    s = s |> event("#{label(s, to)} hands out the work now, #{label(s, s.me)} is in full use") |> publish()
    s.post.(to, {:take_over, s.me, Map.take(s, @list)})
    follow(s, to)
  end

  defp look(s, wait) do
    s.host.(s.me, {:lead, nil})
    %{s | lead: nil, since: now(), wait: wait, synced: false, members: MapSet.new(), sent: nil, unwell: nil, dirty: true}
  end

  defp follow(s, who) do
    s = %{look(s, 0) | lead: who}
    s.host.(s.me, {:lead, who})
    s.post.(who, {:join, s.me, Map.take(s, @list)})
    s
  end

  defp lead(s) do
    s.host.(s.me, {:lead, s.me})
    for {name, %{report: r}} when r != nil <- s.nodes, name != s.me, do: s.post.(name, {:lead_is, s.me, s.me})
    # The one before may have started tries that this PC does not know of. They must not be taken for the next ones.
    tasks = Map.new(s.tasks, fn {id, t} -> {id, if(t.status == :queued, do: %{t | turn: t.turn + 1}, else: t)} end)
    # `old` is what this PC had, so that publish notices what it does from here.
    s = %{s | lead: s.me, synced: true, members: MapSet.new([s.me]), sent: Map.take(s, @list), odd: %{}, asked: %{}}
    hand_in(%{s | tasks: tasks, dirty: true})
  end

  defp present?(s, name), do: is_map_key(s.nodes, name) and s.nodes[name].report != nil

  defp available?(s, name), do: present?(s, name) and name not in s.off and s.nodes[name].report.may.cores > 0

  defp best(s, names),
    do: names |> Enum.filter(&(present?(s, &1) or &1 == s.me)) |> Enum.max_by(&{available?(s, &1), power(s, &1)})

  # Without who is busy: both must come to the same answer, whatever they last heard.
  defp stronger?(s, a, b), do: present?(s, b) and power(s, a) > power(s, b)

  # Processor, memory and graphics in one number. The name decides between equals.
  defp power(s, name) do
    n = s.nodes[name]
    {if(n.report, do: n.report.cores + n.report.ram_total / 4096 + n.gpu_gb, else: 0), name}
  end

  # ---- the list ----

  defp absorb(s, list), do: Map.merge(s, Merge.merge(Map.take(s, @list), list))

  # Takes over the list of the lead, with what was handed in here meanwhile.
  defp adopt(s, list) do
    old = Map.take(s, @list)
    mine = MapSet.reject(s.pending, &is_map_key(list.batches, &1))
    tasks = Map.filter(s.tasks, fn {{id, _}, _} -> id in mine end)

    s
    |> Map.merge(list)
    |> Map.merge(%{
      batches: Map.merge(list.batches, Map.take(s.batches, MapSet.to_list(mine))),
      tasks: Map.merge(list.tasks, tasks),
      next: max(s.next, list.next)
    })
    |> notice(old)
  end

  # The lead already has it when it is handed in there.
  defp hand_in(%{lead: lead, me: lead} = s) do
    s.pending
    |> Enum.filter(&is_map_key(s.batches, &1))
    |> Enum.reduce(%{s | pending: MapSet.new()}, &announce(&2, s.batches[&1]))
    |> trim()
  end

  defp hand_in(s) do
    for id <- s.pending, b = s.batches[id], do: to_lead(s, {:new, b, Map.new(tasks_of(s, id), &{&1.id, &1})})
    s
  end

  defp announce(s, b), do: event(s, "#{b.name}: handed in on #{label(s, b.home)}, #{count(b.count, "task")}")

  # What the lead may not have got, about once a second.
  defp send_waiting(%{synced: false} = s), do: s

  defp send_waiting(s) do
    if due?(s, :waiting, 1_000) do
      for {key, what} <- s.outbox, do: s.lead != s.me && s.post.(s.lead, {:job, key, s.me, what})
      s = if s.lead == s.me, do: Enum.reduce(s.outbox, s, fn {key, what}, s -> obey(s, {:job, key, s.me, what}) end), else: s
      hand_in(put_in(s.asked[:waiting], now()))
    else
      s
    end
  end

  defp due?(s, what, every), do: now() - Map.get(s.asked, what, 0) >= every

  # Sends what changed to the PCs that follow this one.
  defp publish(%{lead: lead, me: lead} = s) do
    list = Map.take(s, @list)

    if list === s.sent do
      s
    else
      news = %{
        list
        | batches: changed(list.batches, s.sent.batches),
          tasks: changed(list.tasks, s.sent.tasks)
      }

      news = Map.put(news, :gone, Map.keys(s.sent.batches) -- Map.keys(list.batches))
      for name <- s.members, name != s.me, do: s.post.(name, {:news, s.me, news})
      notice(%{s | sent: list}, s.sent)
    end
  end

  defp publish(s), do: s

  defp changed(new, old), do: Map.reject(new, fn {id, x} -> Map.get(old, id) === x end)

  # The same on every PC, when the list changed: get what may be needed here, and forget what is not needed any more.
  defp notice(s, old) do
    for {id, b} <- changed(s.batches, old.batches), was = old.batches[id] do
      over? = &(&1.status == :done and not &1.owed)
      # What a command printed stays for a week.
      if over?.(b) and not over?.(was) and not own?(b), do: for(t <- tasks_of(s, id), t.done_key, do: remove_result(t.done_key))
      if b.owed and not was.owed and b.finisher != s.me, do: mirror(:results, [result_key(id), owed_files(b)])
    end

    for {id, %{status: :working} = b} <- s.batches,
        not is_map_key(old.batches, id),
        b.home != s.me,
        do: mirror(:files, [b.snapshot])

    for {id, t} <- changed(s.tasks, old.tasks),
        t.status in [:done, :failed] and t.files != [] and t.done_by != s.me,
        old.tasks[id] == nil or old.tasks[id].done_key != t.done_key,
        s.batches[elem(id, 0)].status not in [:done, :cancelled],
        do: mirror(:results, [t.done_key, t.files])

    known = for {_, %{key: key} = t} when key != nil <- s.tasks, t.node == s.me, into: MapSet.new(), do: key

    %{
      s
      | outbox: Map.filter(s.outbox, fn {key, _} -> key in known end),
        # The lead marks what it got.
        pending: MapSet.reject(s.pending, &match?(%{received: true}, s.batches[&1])),
        dirty: true,
        unsaved: true
    }
  end

  defp mirror(what, args), do: if(Process.whereis(Mirror), do: apply(Mirror, what, args))
  defp remove_result(key), do: Task.Supervisor.start_child(Pool.Tasks, fn -> File.rm_rf(Pool.Config.data(["results", key])) end)

  # ---- the lead ----

  defp obey(s, {:new, b, tasks}) do
    if is_map_key(s.batches, b.id) do
      s
    else
      s = s |> put_batch(Map.put(b, :received, true)) |> Map.update!(:tasks, &Map.merge(&1, tasks))
      %{s | next: max(s.next, elem(b.id, 0) + 1)} |> announce(b) |> trim()
    end
  end

  defp obey(s, {:cancel, id}) do
    case s.batches[id] do
      %{status: :working} = b ->
        s =
          Enum.reduce(tasks_of(s, id), s, fn t, s ->
            stop_job(s, t)
            if t.status in [:queued, :running], do: put_task(s, idle(%{t | status: :cancelled})), else: s
          end)

        s |> ended(%{b | status: :cancelled}) |> event("#{b.name}: cancelled")

      _ ->
        s
    end
  end

  defp obey(s, {:take_jobs, node, yes?}) do
    s = %{s | off: if(yes?, do: MapSet.delete(s.off, node), else: MapSet.put(s.off, node))}
    event(s, "#{label(s, node)}: #{if yes?, do: "takes jobs again", else: "takes no new jobs"}")
  end

  defp obey(s, {:job, key, node, what}) do
    case by_key(s, key, node) do
      # From a try that no longer counts.
      nil -> s
      t -> job(s, t, what)
    end
  end

  defp obey(s, {:finished, id, from, result}) do
    case {s.batches[id], result} do
      {%{status: :finishing, finisher: ^from} = b, {:ok, path, rel}} ->
        away? = from != b.home and path != nil
        b = b |> Map.put(:rel, rel) |> Map.merge(%{status: :done, result: path, owed: away?})
        kept = if away?, do: ". #{label(s, b.home)} is away and gets the result when it is back", else: ""
        s |> ended(b) |> event("#{b.name}: done in #{now_s() - b.made} seconds#{kept}")

      {%{status: :finishing, finisher: ^from} = b, {:error, why}} ->
        s |> ended(%{b | status: :failed, error: why}) |> event("#{b.name}: failed: #{why}")

      # Nobody has what these made any more, so they have to be done again.
      {%{status: :finishing, finisher: ^from} = b, {:missing, ids}} ->
        s = Enum.reduce(ids, s, fn tid, s -> put_task(s, %{idle(s.tasks[tid]) | status: :queued}) end)
        s |> put_batch(%{b | status: :working}) |> event("#{b.name}: #{count(length(ids), "result")} got lost, done again")

      _ ->
        s
    end
  end

  defp obey(s, {:delivered, id, result}) do
    case {s.batches[id], result} do
      {%{owed: true} = b, {:ok, path}} ->
        s |> put_batch(%{b | owed: false, result: path}) |> event("#{b.name}: the result is now on #{label(s, b.home)}")

      {%{owed: true}, {:error, why}} ->
        Logger.warning("handing over #{public(id)}: #{why}")
        s

      _ ->
        s
    end
  end

  defp obey(s, _), do: s

  # ---- jobs ----

  defp job(s, t, :running), do: put_task(s, %{t | stage: :running, since: now()})
  defp job(s, t, :preparing), do: put_task(s, %{t | stage: :preparing})

  defp job(s, t, {:done, files, took}) do
    key = {t.type, t.node}
    each = took / length(t.items)
    seconds = Map.update(s.seconds, key, each, &(&1 * 0.7 + each * 0.3))
    # Slower or faster than usual for this very piece.
    speed = t[:usual] && took / t.usual
    seconds = if speed, do: Map.update(seconds, {:speed, t.type, t.node}, speed, &(&1 * 0.7 + speed * 0.3)), else: seconds
    worked = took * t.needs.cores / max(s.nodes[t.node].report[:cores] || 8, 1)
    worn = Map.update(s.worn, t.node, worked, &(&1 + worked))
    t = %{idle(t) | status: :done, seconds: took, files: files, done_by: t.node, done_key: t.key, error: nil}
    %{s | seconds: seconds, worn: worn} |> put_task(t) |> settle(elem(t.id, 0))
  end

  defp job(s, t, {:unable, why}) do
    s = event(s, "#{label(s, t.node)}: #{why}, #{s.batches[elem(t.id, 0)].name} goes elsewhere")

    s =
      for o <- tasks_of(s, elem(t.id, 0)), reduce: s do
        s -> put_task(s, %{o | unable: Enum.uniq([t.node | o.unable])})
      end

    t = s.tasks[t.id]

    if Enum.any?(s.members, &(&1 not in t.unable)),
      do: put_task(s, %{idle(t) | status: :queued}),
      else: s |> put_task(%{idle(t) | status: :failed, error: "#{why}, and on no other PC that is on"}) |> settle(elem(t.id, 0))
  end

  # The files are on a PC that is away. The task is fine, it waits.
  defp job(s, t, {:nofiles, _}), do: give_back(s, t, "", 0, 10_000)

  defp job(s, t, {:failed, why}), do: job(s, t, {:failed, why, []})

  defp job(s, t, {:failed, why, files}) do
    t = %{t | fails: t.fails + 1, avoid: Enum.uniq([t.node | t.avoid])}
    s = event(s, "#{t.item} failed on #{label(s, t.node)}: #{why}")
    type = s.batches[elem(t.id, 0)].type
    # Some failures come back on every PC. Trying those again only takes the time of work that can succeed.
    last? = t.fails >= (type["tries"] || @tries) or String.contains?(why, [@loud | type["final"] || []])
    ended = %{idle(t) | status: if(last?, do: :failed, else: :queued), error: why, files: files, done_key: t.key}
    # Kept when the next try works: a failure on one PC only is worth knowing.
    ended = Map.put(ended, :earlier, if(last?, do: nil, else: "#{label(s, t.node)}: #{why}"))
    s |> put_task(%{ended | done_by: if(last?, do: t.node)}) |> settle(elem(t.id, 0))
  end

  # The PC is to blame, not the task.
  defp give_back(s, t, why, drops, hold \\ 2_000)
  defp give_back(s, nil, _, _, _), do: s

  defp give_back(s, t, why, drops, hold) do
    t = %{t | drops: t.drops + drops, hold: now() + hold}

    if t.drops > @drops do
      put_task(s, %{idle(t) | status: :failed, error: "gave up after #{@drops} interruptions (#{why})"}) |> settle(elem(t.id, 0))
    else
      put_task(s, %{idle(t) | status: :queued})
    end
  end

  defp lost(s, name) do
    if s.nodes[name].report == nil and name not in s.members and s.lead != name do
      s
    else
      n = %{s.nodes[name] | report: nil, at: nil, link: :lost}
      s = %{put_in(s.nodes[name], n) | members: MapSet.delete(s.members, name), dirty: true}

      cond do
        s.lead == s.me -> s |> event("#{label(s, name)}: dropped out") |> stranded()
        s.lead == name -> s |> look(0) |> settle_lead()
        true -> s
      end
    end
  end

  # Tasks on PCs that are gone go to the ones that are left.
  defp stranded(s) do
    case for({_, %{node: node} = t} when node != nil <- s.tasks, node != s.me, not present?(s, node), do: t) do
      [] ->
        s

      tasks ->
        s = Enum.reduce(tasks, s, &give_back(&2, &1, "the PC dropped out", 1, 0))
        where = tasks |> Enum.map(&label(s, &1.node)) |> Enum.uniq() |> Enum.join(" and ")

        event(
          s,
          "#{count(length(tasks), "task")} of #{where} #{if length(tasks) == 1, do: "goes", else: "go"} to the PCs that are left"
        )
    end
  end

  # Compares what a PC says it runs with what it should run.
  defp check_jobs(%{lead: lead, me: lead} = s, name, r) do
    if name in s.members do
      mine = for {_, %{node: ^name} = t} <- s.tasks, into: %{}, do: {t.key, t}
      missing = for {key, _} <- mine, not is_map_key(r.jobs, key), do: {name, key}
      strays = for {key, _} <- r.jobs, not is_map_key(mine, key), do: {name, key}
      odd = Map.new(missing ++ strays, &{&1, Map.get(s.odd, &1, 0) + 1})
      s = %{s | odd: s.odd |> Map.reject(fn {{pc, _}, _} -> pc == name end) |> Map.merge(odd)}

      for {_, key} = x <- strays, odd[x] >= 2, do: s.host.(name, {:stop, key})

      s =
        for {_, key} = x <- missing, odd[x] >= 3, reduce: s do
          s -> give_back(s, mine[key], "stopped by itself", 1)
        end

      for {key, paused?} <- r.jobs, t = mine[key], paused? != (t.paused != nil), reduce: s do
        s -> if s.tasks[t.id].key == key, do: put_task(s, %{t | paused: if(paused?, do: now())}), else: s
      end
    else
      s
    end
  end

  defp check_jobs(s, _, _), do: s

  # A job cannot move, but it can start again elsewhere when its PC stays busy.
  defp move_paused(s) do
    rooms = rooms(s)

    stuck =
      Enum.find_value(s.tasks, fn {_, t} ->
        t.paused && now() - t.paused > @move_after && goes(s, %{t | avoid: [t.node | t.avoid]}, rooms) not in [nil, t.node] && t
      end)

    if stuck, do: move(s, stuck), else: s
  end

  # The last tasks of a batch need not wait for a PC that is still compiling, when another one has that done and has room.
  defp move_waiting(s) do
    waiting = for {_, %{stage: :preparing} = t} <- s.tasks, do: t

    if waiting == [] or Enum.any?(s.tasks, fn {_, t} -> t.status == :queued end) do
      s
    else
      rooms = rooms(s)

      late =
        Enum.find(waiting, fn t ->
          to = goes(s, %{t | avoid: [t.node | t.avoid]}, rooms)
          to not in [nil | t.avoid] and to != t.node and prepared?(s, t, to)
        end)

      # Only once: it never comes back to the PC it left.
      if late, do: move(s, %{late | avoid: [late.node | late.avoid]}), else: s
    end
  end

  # Where it would go now.
  defp goes(s, t, rooms) do
    case Plan.decide([t], rooms, s.seconds, s.worn) do
      [{_, node, _}] -> node
      [] -> nil
    end
  end

  # Only by batches that still run: after them another copy may have been prepared there.
  defp prepared?(s, t, node) do
    Enum.any?(s.tasks, fn {_, o} ->
      ((o.stage == :running and o.node == node) or (o.status == :done and o.done_by == node)) and
        o.cache == t.cache and s.batches[elem(o.id, 0)].status == :working
    end)
  end

  defp move(s, t) do
    stop_job(s, t)
    s |> event("#{t.item}: starts again on another PC") |> put_task(%{idle(t) | status: :queued}) |> schedule()
  end

  defp stop_job(s, %{node: node, key: key}) when key != nil, do: s.host.(node, {:stop, key})
  defp stop_job(_, _), do: :ok

  defp idle(t) do
    Map.merge(
      %{seconds: nil, files: [], error: nil, done_by: nil, done_key: nil},
      Map.merge(t, %{node: nil, key: nil, stage: nil, since: nil, paused: nil})
    )
  end

  # ---- handing out ----

  defp schedule(%{lead: lead, me: lead} = s) do
    now = now()
    queued = for {_, %{status: :queued, hold: hold} = t} <- s.tasks, hold <= now, do: t

    if queued == [] do
      s
    else
      running = for {_, %{status: :running} = t} <- s.tasks, do: t

      waited = Map.new(s.batches, fn {id, b} -> {id, now_s() - b.made} end)

      queued
      |> Plan.fair(running, waited)
      |> Enum.map(&Map.put(&1, :waited, waited[elem(&1.id, 0)]))
      |> Plan.decide(rooms(s), s.seconds, s.worn)
      |> Enum.reduce(s, fn {id, node, why}, s -> give(s, Map.put(s.tasks[id], :why, why), node) end)
    end
  end

  defp schedule(s), do: s

  # Somebody uses every PC that is there. Then small work goes on gently.
  defp gentle?(s) do
    here = for name <- s.members, name not in s.off, %{report: r} when r != nil <- [s.nodes[name]], r.may.mode != :battery, do: r.may
    here != [] and Enum.all?(here, &(&1[:used] != nil))
  end

  defp rooms(s) do
    gentle? = gentle?(s)

    for name <- s.members, %{report: r} = n = s.nodes[name], r != nil do
      mine = for {_, %{node: ^name} = t} <- s.tasks, do: t
      # Older jobs already show in the free memory.
      young = for t <- mine, t.since == nil or now() - t.since < 15_000, do: t.needs.ram_mb
      open? = name not in s.off

      own =
        for {_, %{status: :queued, home: ^name, cache: {cache, copy}} = t} <- Enum.sort(s.tasks, :desc),
            name not in t.avoid and t.needs.tools -- r.tools == [],
            into: %{},
            do: {cache, copy}

      %{
        name: name,
        total: r.cores,
        cores: if(open?, do: if(gentle?, do: r.may.gentle, else: r.may.cores) - Enum.sum(for t <- mine, do: t.needs.cores), else: 0),
        ram: r.may.ram - Enum.sum(young),
        gpu: r.may.gpu - Enum.count(mine, & &1.needs.gpu),
        gpu_slots: n.gpu_slots,
        gpu_gb: n.gpu_gb,
        ram_total: r.ram_total - 1500,
        open: open? and r.may[:used] == nil and r.may.mode != :battery,
        gentle: gentle?,
        watts: n[:watts],
        tools: r.tools,
        cache: for(%{cache: {cache, copy}} <- mine, into: %{}, do: {cache, copy}),
        own: own,
        thirst: n.thirst
      }
    end
  end

  defp give(s, t, node) do
    {bid, i} = t.id
    b = s.batches[bid]
    turn = t.turn + 1
    key = "#{public(bid)}-#{i}-#{turn}"

    spec = %{
      key: key,
      snapshot: b.snapshot,
      run: b.type["run"],
      batch: public(bid),
      about: %{batch: b.name, type: t.type, item: t.item, home: t.home, id: public(bid), made: b.made, gpu: t.needs.gpu, why: t[:why]},
      needs: t.needs,
      prepare: b.type["prepare"],
      own: if(own?(b), do: %{project: b.type["like"] || "#{b.home} #{b.project}", prune: b.type["prune"], out: b.type["out"] || []}),
      env: b.type["env"] || %{},
      timeout: b.type["timeout_s"] || 600,
      expect: b.type["expect"] || [],
      fail_on: b.type["fail_on"] || [],
      vars:
        Map.merge(b.params, %{
          "item" => hd(t.items),
          "items" => t.items,
          "name" => b.name,
          "index" => to_string(i),
          # What preparing may use: the other jobs wait for it anyway.
          "threads" => to_string(max(s.nodes[node].report.may.cores, 1))
        })
    }

    s.launch.(node, spec, s.me, self())
    put_task(s, %{t | status: :running, stage: :files, node: node, key: key, turn: turn, since: nil})
  end

  # Not in this process: a PC that just went to sleep answers only when the heartbeat gives up.
  defp launch(node, spec, lead, queue) do
    Task.Supervisor.start_child(Pool.Tasks, fn ->
      result =
        try do
          GenServer.call({Pool.Host, Pool.Config.node_name(node)}, {:start, spec, lead}, 15_000)
        catch
          _, why -> {:error, why}
        end

      send(queue, {:launched, spec.key, node, result})
    end)
  end

  # ---- the end of a batch ----

  defp settle(s, id) do
    b = s.batches[id]
    tasks = tasks_of(s, id)

    cond do
      b.status != :working or Enum.any?(tasks, &(&1.status in [:queued, :running])) ->
        s

      failed = Enum.find(tasks, &(&1.status == :failed)) ->
        n = Enum.count(tasks, &(&1.status == :failed))
        why = "#{n} of #{b.count} tasks failed. #{failed.item}: #{failed.error}"
        s |> ended(%{b | status: :failed, error: why}) |> event("#{b.name}: failed")

      true ->
        put_batch(s, %{b | status: :finishing, finisher: nil})
    end
  end

  # The list of files is long, and only needed while there is something to do.
  defp ended(s, b), do: put_batch(s, %{b | ended: now_s(), snapshot: {elem(b.snapshot, 0), []}})

  # Asks for what is needed to end a batch, and again if nothing comes of it. The home does it, or else this PC.
  defp ask(%{lead: lead, me: lead} = s) do
    before = s

    s =
      for {id, %{status: :finishing} = b} <- s.batches, reduce: s do
        s ->
          who = if b.home in s.members, do: b.home, else: s.me
          b = if b.finisher in s.members, do: b, else: %{b | finisher: who}
          s |> put_batch(b) |> publish() |> request({:finish, id}, b.finisher)
      end

    s =
      for {id, %{owed: true} = b} <- s.batches, b.home in s.members, reduce: s do
        s -> request(s, {:deliver, id}, b.home)
      end

    if s === before, do: s, else: publish(s)
  end

  defp ask(s), do: s

  defp request(s, what, who) do
    if due?(s, {what, who}, @ask_again) do
      if who == s.me, do: GenServer.cast(self(), what), else: s.post.(who, what)
      put_in(s.asked[{what, who}], now())
    else
      s
    end
  end

  defp work(s, what, fun) do
    task = Task.Supervisor.async_nolink(Pool.Tasks, fun)
    put_in(s.busy[task.ref], what)
  end

  defp result_key(id), do: public(id) <> "-result"

  @doc false
  # On the home the result goes where it belongs. Elsewhere it is kept, under the same path, until the home is back.
  def finish(b, tasks, me) do
    case for(t <- tasks, not Files.fetch_result(t.done_key, t.files), do: t.id) do
      [] -> put_together(b, tasks, if(me == b.home, do: b.project, else: Pool.Config.data(["results", result_key(b.id)])))
      missing -> {:missing, missing}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp put_together(b, tasks, project) do
    outputs = for t <- tasks, f <- Enum.sort(t.files), do: Pool.Config.data(["results", t.done_key, f])
    if own?(b), do: place(b, tasks, project)

    vars =
      b.params
      |> Map.merge(Map.new(Pool.Config.tools(), fn {k, v} -> {"tool:" <> k, v} end))
      |> Map.merge(%{
        "name" => b.name,
        "project" => project,
        "helper" => Pool.Config.helper(),
        "tasks" => Pool.Config.home("tasks"),
        "data" => Pool.Config.data([]),
        "outputs" => outputs,
        # Where they are, for when there may be too many for one command.
        "folders" => for(t <- tasks, t.files != [], do: Pool.Config.data(["results", t.done_key]))
      })

    files = if own?(b), do: for(t <- tasks, "files/" <> rel <- t.files, uniq: true, do: rel), else: []
    result = if b.type["result"], do: [b.type["result"]] |> Type.fill(vars) |> hd(), else: if(files != [], do: project)
    rel = if files != [], do: files, else: result && Path.relative_to(result, project)
    if b.type["result"], do: File.mkdir_p!(Path.dirname(result))

    case b.type["finish"] do
      nil ->
        {:ok, result, rel}

      words ->
        [program | args] = Type.fill(words, Map.put(vars, "result", result))

        case System.cmd(program, args, stderr_to_stdout: true) do
          {_, 0} -> {:ok, result, rel}
          {out, code} -> {:error, "putting the results together failed (#{code}): #{String.slice(out, 0, 300)}"}
        end
    end
  end

  defp own?(b), do: b.type["own"] == true

  # What a command made goes in the project, but never over a file that was changed there meanwhile.
  defp place(b, tasks, project) do
    before = Map.new(elem(b.snapshot, 1), fn {rel, hash, _} -> {rel, hash} end)

    for t <- tasks, "files/" <> rel <- t.files do
      to = Path.join(project, Files.safe!(rel))
      edited? = File.exists?(to) and is_map_key(before, rel) and Files.hash_of(to) != before[rel]
      File.mkdir_p!(Path.dirname(to))
      File.cp!(Pool.Config.data(["results", t.done_key, "files/" <> rel]), if(edited?, do: to <> ".from-pool", else: to))
    end
  end

  # A command can leave any number of files. They were put together under the same key as a single result.
  defp owed_files(%{rel: rel}) when is_binary(rel), do: [rel]
  defp owed_files(%{rel: list}), do: list

  @doc false
  def deliver(%{rel: list} = b) when is_list(list) do
    key = result_key(b.id)

    cond do
      not Files.fetch_result(key, list) ->
        {:error, "the PC that has it is not here"}

      not File.dir?(b.project) ->
        {:ok, Pool.Config.data(["results", key])}

      true ->
        Enum.each(list, &deliver(b, &1))
        {:ok, b.project}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  def deliver(b) do
    key = result_key(b.id)
    kept = Pool.Config.data(["results", key, b.rel])

    cond do
      not Files.fetch_result(key, [b.rel]) ->
        {:error, "the PC that has it is not here"}

      # The project is gone. Then it stays where it is.
      not File.dir?(b.project) ->
        {:ok, kept}

      true ->
        {:ok, deliver(b, b.rel)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp deliver(b, rel) do
    to = Path.join(b.project, Files.safe!(rel))
    File.mkdir_p!(Path.dirname(to))
    # Not over the one that is there: it may be in use or have changed. It can still get another name.
    if File.exists?(to), do: File.rename!(to, "#{to}.old-#{now_s()}")
    File.cp!(Pool.Config.data(["results", result_key(b.id), rel]), to)
    to
  end

  # ---- keeping ----

  defp by_key(s, key, node), do: Enum.find_value(s.tasks, fn {_, t} -> t.key == key and t.node == node and t end) || nil
  defp tasks_of(s, id), do: for({{^id, _}, t} <- s.tasks, do: t) |> Enum.sort_by(& &1.id)
  defp put_task(s, t), do: %{s | tasks: Map.put(s.tasks, t.id, t)}
  defp put_batch(s, b), do: %{s | batches: Map.put(s.batches, b.id, b)}

  defp event(s, text) do
    Logger.info(text)
    %{s | events: Enum.take([{now_s(), text} | s.events], 100)}
  end

  defp count(1, what), do: "1 #{what}"
  defp count(n, what), do: "#{n} #{what}s"

  defp trim(s) do
    ended = for {id, b} <- s.batches, b.status in @ended and not b.owed, do: {b.made, id}
    drop = ended |> Enum.sort(:desc) |> Enum.drop(@keep_batches) |> Enum.map(&elem(&1, 1))
    %{s | batches: Map.drop(s.batches, drop), tasks: Map.reject(s.tasks, fn {{id, _}, _} -> id in drop end)}
  end

  defp save(s) do
    keep = s |> Map.take([:pending | @list]) |> Map.put(:format, 2)
    File.write!(s.file <> ".new", :erlang.term_to_binary(keep, [:compressed]))
    File.rename!(s.file <> ".new", s.file)
    %{s | unsaved: false}
  end

  defp load(s) do
    case with {:ok, bin} <- File.read(s.file), do: read(bin) do
      %{format: 2} = kept ->
        me = s.me

        # What ran elsewhere may still run there.
        tasks =
          Map.new(kept.tasks, fn
            {id, %{node: ^me} = t} -> {id, idle(%{t | status: :queued})}
            other -> other
          end)

        Map.merge(s, %{Map.delete(kept, :format) | tasks: tasks})

      %{format: 1} = old ->
        # From when one PC had the only list. Only what it learned is of use.
        File.rename(s.file, s.file <> ".old")
        %{s | seconds: old.seconds, off: old.off}

      {:error, :enoent} ->
        s

      why ->
        # Never overwrite what cannot be read.
        aside = s.file <> ".damaged-#{now_s()}"
        File.rename(s.file, aside)
        event(s, "the saved queue could not be read (#{inspect(why, limit: 3)}), it is now #{Path.basename(aside)}")
    end
  end

  defp read(bin) do
    :erlang.binary_to_term(bin)
  rescue
    ArgumentError -> :damaged
  end

  defp log(%{status: :failed, files: [_ | _], done_key: key}), do: Pool.Config.data(["results", key])
  # What a command printed is also of use when it went well.
  defp log(%{status: :done, files: files, done_key: key}), do: if("output.txt" in files, do: Pool.Config.data(["results", key]))
  defp log(_), do: nil

  # Not the monotonic clock: these times go to other PCs, and it stands still during sleep.
  defp now, do: System.os_time(:millisecond)
  defp now_s, do: System.os_time(:second)
  defp label(s, name), do: s.nodes[name][:hostname] || name

  # ---- for the dashboard and the command line ----

  defp picture(s) do
    %{
      me: s.me,
      lead: s.lead,
      nodes:
        for {name, n} <- Enum.sort_by(s.nodes, fn {_, n} -> n.port end) do
          mine = for {_, %{node: ^name} = t} <- s.tasks, do: t
          may = n.report && n.report.may

          %{
            name: name,
            hostname: n.hostname,
            cpu: n.cpu,
            online: n.online,
            gpu_slots: n.gpu_slots,
            on: name not in s.off,
            mode: if(may, do: may.mode, else: :away),
            link: if(is_binary(n.link), do: n.link),
            report: n.report && Map.drop(n.report, [:tools, :may, :jobs, :lead, :who]),
            jobs: length(mine),
            cores_used: Enum.sum(for t <- mine, do: t.needs.cores),
            cores_may: if(may, do: may.cores, else: 0),
            paused: Enum.count(mine, & &1.paused),
            used: may && may[:used]
          }
        end,
      batches:
        for b <- s.batches |> Map.values() |> Enum.sort_by(&{&1.made, &1.id}, :desc) do
          tasks =
            for t <- tasks_of(s, b.id) do
              t
              |> Map.take([:item, :status, :stage, :seconds, :error, :drops, :fails, :earlier])
              |> Map.merge(%{node: t.node || t.done_by, paused: t.paused != nil, log: log(t), why: t[:why]})
            end

          b
          |> Map.take([:name, :home, :owed, :finisher, :status, :made, :ended, :result, :error, :count])
          |> Map.merge(%{id: public(b.id), type: b.type["name"], tasks: tasks, done: Enum.count(tasks, &(&1.status == :done))})
        end,
      events: for({at, text} <- s.events, do: %{at: at, text: text})
    }
  end
end
