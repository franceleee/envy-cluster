defmodule Pool.Queue do
  @moduledoc """
  The one list of work, on the coordinator. Hands tasks to PCs that have room, and takes them back when a PC drops out.

  It is saved to disk at every change. After a restart, tasks that were running simply go back in the queue.
  """
  use GenServer
  require Logger
  alias Pool.{Files, Plan, Policy, Type}

  @tries 2
  @drops 5
  @move_after 60_000
  @silent_after 15_000
  @keep_batches 50

  # ---- what others call ----

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Hands in a batch: one task per item, or per few if the type says so. Returns `{:ok, id}` or `{:error, why}`."
  def submit(%{} = order, server \\ __MODULE__) do
    with {:ok, type} <- Type.fetch(order["type"] || ""),
         {:ok, params} <- Type.params(type, order["params"] || %{}),
         {:ok, name} <- name(order["name"]),
         {:ok, project} <- project(order["project"]),
         {:ok, items} <- items(order["items"]) do
      {_, found} = snapshot = Files.snapshot(project, type["files"], type["skip"] || [])

      if found == [] and type["files"] != [],
        do: {:error, "found none of the files this task type needs in #{project}"},
        else: GenServer.call(server, {:submit, type, name, project, params, items, snapshot})
    end
  end

  def view(server \\ __MODULE__), do: GenServer.call(server, :view)
  def cancel(id, server \\ __MODULE__), do: GenServer.call(server, {:cancel, id})
  def take_jobs(node, yes?, server \\ __MODULE__), do: GenServer.call(server, {:take_jobs, node, yes?})
  def link(node, what), do: GenServer.cast(__MODULE__, {:link, node, what})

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

  defp title([one]), do: one
  defp title([first | more]), do: "#{first} and #{length(more)} more"

  # ---- the server ----

  @impl true
  def init(opts) do
    :net_kernel.monitor_nodes(true)
    known = Keyword.get_lazy(opts, :nodes, fn -> Pool.Config.get().nodes end)

    s = %{
      batches: %{},
      tasks: %{},
      seconds: %{},
      off: MapSet.new(),
      events: [],
      next: 1,
      nodes: Map.new(known, fn {k, n} -> {k, Map.merge(n, %{report: nil, at: nil, policy: Policy.new(), link: nil})} end),
      watch: %{},
      file: Keyword.get_lazy(opts, :file, fn -> Pool.Config.data("queue.bin") end),
      launch: Keyword.get(opts, :launch, &launch/3),
      dirty: false,
      finishing: %{}
    }

    s = load(s)
    :timer.send_interval(500, :tick)
    {:ok, s, {:continue, :finish_up}}
  end

  # Batches that were being put together when the service stopped.
  @impl true
  def handle_continue(:finish_up, s), do: {:noreply, Enum.reduce(Map.keys(s.batches), s, &settle(&2, &1))}

  @impl true
  def handle_call({:submit, type, name, project, params, items, snapshot}, _, s) do
    id = s.next
    needs = Type.needs(type)
    parts = Enum.chunk_every(items, type["per_task"] || 1)

    tasks =
      for {part, i} <- Enum.with_index(parts), into: %{} do
        tid = {id, i}

        {tid,
         %{
           id: tid,
           type: type["name"],
           item: title(part),
           items: part,
           needs: needs,
           status: :queued,
           avoid: [],
           fails: 0,
           drops: 0,
           turn: 0
         }
         |> idle()}
      end

    batch = %{
      id: id,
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
      error: nil
    }

    s = %{s | next: id + 1, batches: Map.put(s.batches, id, batch), tasks: Map.merge(s.tasks, tasks)}
    s = s |> event("#{name}: handed in, #{length(parts)} tasks") |> trim() |> save()
    {:reply, {:ok, id}, schedule(s)}
  end

  def handle_call(:view, _, s), do: {:reply, picture(s), s}

  def handle_call({:cancel, id}, _, s) do
    case s.batches[id] do
      %{status: :working} = b ->
        s =
          Enum.reduce(tasks_of(s, id), s, fn t, s ->
            stop_job(t)
            if t.status in [:queued, :running], do: put_task(s, idle(%{t | status: :cancelled})), else: s
          end)

        s = put_batch(s, %{b | status: :cancelled, ended: now_s()}) |> event("#{b.name}: cancelled") |> changed()
        {:reply, :ok, schedule(s)}

      nil ->
        {:reply, {:error, "there is no batch #{id}"}, s}

      _ ->
        {:reply, {:error, "it already ended"}, s}
    end
  end

  def handle_call({:take_jobs, node, yes?}, _, s) do
    if s.nodes[node] do
      s = %{s | off: if(yes?, do: MapSet.delete(s.off, node), else: MapSet.put(s.off, node))}

      {:reply, :ok,
       s |> event("#{label(s, node)}: #{if yes?, do: "takes jobs again", else: "takes no new jobs"}") |> changed() |> schedule()}
    else
      {:reply, {:error, "there is no PC #{node}"}, s}
    end
  end

  @impl true
  def handle_cast({:report, name, report}, s) do
    case s.nodes[name] do
      nil ->
        {:noreply, s}

      n ->
        old = n.policy.mode
        policy = Policy.update(n.policy, report)
        n = %{n | report: report, at: now(), policy: policy}
        n = if n.link in [nil, :lost], do: %{n | link: :connected}, else: n
        s = %{put_in(s.nodes[name], n) | dirty: true}
        s = if policy.mode != old, do: mode_changed(s, name, old, policy.mode), else: s
        {:noreply, schedule(s)}
    end
  end

  def handle_cast({:link, name, what}, s) do
    s = if what == :connected, do: event(s, "#{label(s, name)}: connected"), else: s
    {:noreply, %{put_in(s.nodes[name].link, what) | dirty: true}}
  end

  @impl true
  def handle_info({:launched, key, result}, s) do
    task = Enum.find_value(s.tasks, fn {_, t} -> t.key == key && t end)

    case {task, result} do
      {nil, {:ok, pid}} ->
        GenServer.cast(pid, :stop)
        {:noreply, s}

      {nil, _} ->
        {:noreply, s}

      {t, {:ok, pid}} ->
        ref = Process.monitor(pid)
        paused? = not Policy.may_run?(s.nodes[t.node].policy.mode)
        if paused?, do: GenServer.cast(pid, {:pause, true})
        s = put_task(s, %{t | pid: pid, paused: if(paused?, do: now())})
        {:noreply, %{s | watch: Map.put(s.watch, ref, key)}}

      {t, {:error, why}} ->
        Logger.warning("#{t.node} did not start a job: #{inspect(why, limit: 8)}")
        {:noreply, s |> back(t, "did not start") |> changed()}
    end
  end

  def handle_info({:job, key, what}, s) do
    case Enum.find_value(s.tasks, fn {_, t} -> t.key == key && t end) do
      # From a try that no longer counts.
      nil -> {:noreply, s}
      t -> {:noreply, s |> job(t, what) |> schedule()}
    end
  end

  def handle_info({:DOWN, ref, _, _, _}, s) do
    {key, watch} = Map.pop(s.watch, ref)
    s = %{s | watch: watch}

    case key && Enum.find_value(s.tasks, fn {_, t} -> t.key == key && t end) do
      t when t in [nil, false] -> {:noreply, s}
      t -> {:noreply, s |> back(t, "stopped by itself") |> changed() |> schedule()}
    end
  end

  def handle_info({:nodedown, node}, s) do
    name = Pool.Config.short(node)
    {:noreply, if(s.nodes[name], do: s |> lost(name) |> schedule(), else: s)}
  end

  def handle_info({ref, {:finished, id, result}}, s) when is_map_key(s.finishing, ref) do
    Process.demonitor(ref, [:flush])
    s = %{s | finishing: Map.delete(s.finishing, ref)}

    case s.batches[id] do
      nil ->
        {:noreply, s}

      b ->
        {b, text} =
          case result do
            {:ok, path} -> {%{b | status: :done, result: path}, "done in #{now_s() - b.made} seconds"}
            {:error, why} -> {%{b | status: :failed, error: why}, "failed: #{why}"}
          end

        if b.status == :done, do: for(t <- tasks_of(s, id), t.done_key, do: File.rm_rf(Pool.Config.data(["results", t.done_key])))
        {:noreply, put_batch(s, %{b | ended: now_s()}) |> event("#{b.name}: #{text}") |> changed()}
    end
  end

  def handle_info(:tick, s) do
    # A PC that is connected but says nothing is not trusted with work.
    silent = for {name, %{at: at} = n} when at != nil <- s.nodes, n.report, now() - at > @silent_after, do: name
    s = Enum.reduce(silent, s, &lost(&2, &1))
    s = s |> move_paused() |> move_waiting()
    if s.dirty && Process.whereis(Pool.PubSub), do: Phoenix.PubSub.broadcast(Pool.PubSub, "pool", {:pool, picture(s)})
    {:noreply, %{s | dirty: false}}
  end

  def handle_info(_, s), do: {:noreply, s}

  # ---- jobs ----

  defp job(s, t, :running), do: put_task(s, %{t | stage: :running, since: now()})

  defp job(s, t, :preparing), do: put_task(s, %{t | stage: :preparing})

  defp job(s, t, {:done, files, took}) do
    key = {t.type, t.node}
    each = took / length(t.items)
    seconds = Map.update(s.seconds, key, each, &(&1 * 0.7 + each * 0.3))
    t = %{idle(t) | status: :done, seconds: took, files: files, done_by: t.node, done_key: t.key, error: nil}
    %{s | seconds: seconds} |> put_task(t) |> changed() |> settle(elem(t.id, 0))
  end

  defp job(s, t, {:failed, why}), do: job(s, t, {:failed, why, []})

  defp job(s, t, {:failed, why, files}) do
    t = %{t | fails: t.fails + 1, avoid: Enum.uniq([t.node | t.avoid])}
    s = event(s, "#{t.item} failed on #{label(s, t.node)}: #{why}")
    last? = t.fails >= @tries
    ended = %{idle(t) | status: if(last?, do: :failed, else: :queued), error: why, files: files, done_key: t.key}
    # Kept when the next try works: a failure on one PC only is worth knowing.
    ended = Map.put(ended, :earlier, if(last?, do: nil, else: "#{label(s, t.node)}: #{why}"))
    s |> put_task(%{ended | done_by: if(last?, do: t.node)}) |> changed() |> settle(elem(t.id, 0))
  end

  # The PC is to blame, not the task.
  defp back(s, t, why) do
    t = %{t | drops: t.drops + 1}

    if t.drops > @drops do
      put_task(s, %{idle(t) | status: :failed, error: "gave up after #{@drops} interruptions (#{why})"}) |> settle(elem(t.id, 0))
    else
      put_task(s, %{idle(t) | status: :queued})
    end
  end

  defp lost(s, name) do
    tasks = for {_, t} <- s.tasks, t.node == name, do: t
    Enum.each(tasks, &stop_job/1)
    s = Enum.reduce(tasks, s, &back(&2, &1, "the PC dropped out"))
    s = %{put_in(s.nodes[name], %{s.nodes[name] | report: nil, at: nil, policy: Policy.new(), link: :lost}) | dirty: true}

    case length(tasks) do
      0 -> event(s, "#{label(s, name)}: dropped out")
      n -> event(s, "#{label(s, name)}: dropped out, #{n} of its tasks go back in the queue")
    end
    |> changed()
  end

  defp mode_changed(s, name, old, new) do
    was = old == nil or Policy.may_run?(old)
    may = Policy.may_run?(new)

    if was == may do
      s
    else
      s =
        for {_, %{node: ^name} = t} <- s.tasks, reduce: s do
          s ->
            if t.pid, do: GenServer.cast(t.pid, {:pause, not may})
            put_task(s, %{t | paused: if(may, do: nil, else: now())})
        end

      reason = %{busy: "is busy with something else, jobs wait", battery: "runs on battery, jobs wait"}
      if old == nil and may, do: s, else: event(s, "#{label(s, name)}: #{reason[new] || "has room again"}")
    end
  end

  # A job cannot move, but it can start again elsewhere when its PC stays busy.
  defp move_paused(s) do
    rooms = rooms(s)

    stuck =
      Enum.find_value(s.tasks, fn {_, t} ->
        t.paused && now() - t.paused > @move_after && Enum.any?(rooms, &Plan.fits?(t.needs, &1)) && t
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
          Enum.any?(
            rooms,
            &(&1.name != t.node and &1.name not in t.avoid and Plan.fits?(t.needs, &1) and prepared?(s, t, &1.name))
          )
        end)

      # Only once: it never comes back to the PC it left.
      if late, do: move(s, %{late | avoid: [late.node | late.avoid]}), else: s
    end
  end

  # Only by batches that still run: after them another copy may have been prepared there.
  defp prepared?(s, t, node) do
    what = &{elem(s.batches[elem(&1.id, 0)].snapshot, 0), s.batches[elem(&1.id, 0)].type["prepare"]}

    Enum.any?(s.tasks, fn {_, o} ->
      ((o.stage == :running and o.node == node) or (o.status == :done and o.done_by == node)) and
        s.batches[elem(o.id, 0)].status == :working and what.(o) == what.(t)
    end)
  end

  defp move(s, t) do
    stop_job(t)

    s
    |> event("#{t.item}: starts again on another PC")
    |> put_task(%{idle(t) | status: :queued})
    |> changed()
    |> schedule()
  end

  defp stop_job(%{pid: pid}) when is_pid(pid), do: GenServer.cast(pid, :stop)
  defp stop_job(_), do: :ok

  defp idle(t) do
    Map.merge(
      %{seconds: nil, files: [], error: nil, done_by: nil, done_key: nil},
      Map.merge(t, %{node: nil, key: nil, pid: nil, stage: nil, since: nil, paused: nil})
    )
  end

  # ---- handing out ----

  defp schedule(s) do
    queued = s.tasks |> Map.values() |> Enum.filter(&(&1.status == :queued)) |> Enum.sort_by(& &1.id)

    if queued == [] do
      s
    else
      queued |> Plan.assign(rooms(s), s.seconds) |> Enum.reduce(s, fn {id, node}, s -> give(s, s.tasks[id], node) end)
    end
  end

  defp rooms(s) do
    for {name, %{report: r} = n} when r != nil <- s.nodes do
      mine = for {_, %{node: ^name} = t} <- s.tasks, do: t
      # Older jobs already show in the free memory.
      young = for t <- mine, t.since == nil or now() - t.since < 15_000, do: t.needs.ram_mb
      open? = name not in s.off and Policy.may_run?(n.policy.mode)

      %{
        name: name,
        total: r.cores,
        cores: if(open?, do: Policy.cores(n.policy.mode, r.cores) - Enum.sum(for t <- mine, do: t.needs.cores), else: 0),
        ram: Policy.ram(r) - Enum.sum(young),
        gpu: n.gpu_slots - Enum.count(mine, & &1.needs.gpu),
        gpu_slots: n.gpu_slots,
        tools: r.tools
      }
    end
  end

  defp give(s, t, node) do
    {bid, i} = t.id
    b = s.batches[bid]
    turn = t.turn + 1
    key = "#{bid}-#{i}-#{turn}"

    spec = %{
      key: key,
      queue: self(),
      snapshot: b.snapshot,
      run: b.type["run"],
      batch: bid,
      prepare: b.type["prepare"],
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
          "threads" => to_string(threads(s, node))
        })
    }

    s.launch.(node, spec, self())
    %{put_task(s, %{t | status: :running, stage: :files, node: node, key: key, turn: turn, since: nil}) | dirty: true}
  end

  # What preparing may use: the other jobs wait for it anyway.
  defp threads(s, node) do
    n = s.nodes[node]
    max(Policy.cores(n.policy.mode, n.report.cores), 1)
  end

  # Not in this process: a PC that just went to sleep answers only when the heartbeat gives up.
  defp launch(node, spec, queue) do
    Task.Supervisor.start_child(Pool.Tasks, fn ->
      result =
        try do
          DynamicSupervisor.start_child({Pool.Jobs, Pool.Config.node_name(node)}, {Pool.Job, spec})
        catch
          _, why -> {:error, why}
        end

      send(queue, {:launched, spec.key, result})
    end)
  end

  # ---- the end of a batch ----

  defp settle(s, id) do
    b = s.batches[id]
    tasks = tasks_of(s, id)

    cond do
      b.status not in [:working, :finishing] or Enum.any?(tasks, &(&1.status in [:queued, :running])) ->
        s

      failed = Enum.find(tasks, &(&1.status == :failed)) ->
        n = Enum.count(tasks, &(&1.status == :failed))

        s =
          put_batch(s, %{
            b
            | status: :failed,
              ended: now_s(),
              error: "#{n} of #{b.count} tasks failed. #{failed.item}: #{failed.error}"
          })

        s |> event("#{b.name}: failed") |> changed()

      true ->
        task = Task.Supervisor.async_nolink(Pool.Tasks, fn -> {:finished, id, finish(b, tasks)} end)
        %{put_batch(s, %{b | status: :finishing}) | finishing: Map.put(s.finishing, task.ref, id)} |> changed()
    end
  end

  @doc false
  def finish(b, tasks) do
    outputs = for t <- tasks, f <- Enum.sort(t.files), do: Pool.Config.data(["results", t.done_key, f])

    vars =
      b.params
      |> Map.merge(Map.new(Pool.Config.tools(), fn {k, v} -> {"tool:" <> k, v} end))
      |> Map.merge(%{
        "name" => b.name,
        "project" => b.project,
        "helper" => Pool.Config.helper(),
        "tasks" => Pool.Config.home("tasks"),
        "data" => Pool.Config.data([]),
        "outputs" => outputs
      })

    result = if b.type["result"], do: [b.type["result"]] |> Type.fill(vars) |> hd()

    case b.type["finish"] do
      nil ->
        {:ok, result}

      words ->
        [program | args] = Type.fill(words, Map.put(vars, "result", result))

        case System.cmd(program, args, stderr_to_stdout: true) do
          {_, 0} -> {:ok, result}
          {out, code} -> {:error, "putting the results together failed (#{code}): #{String.slice(out, 0, 300)}"}
        end
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  # ---- keeping ----

  defp tasks_of(s, id), do: for({{^id, _}, t} <- s.tasks, do: t) |> Enum.sort_by(& &1.id)
  defp put_task(s, t), do: %{s | tasks: Map.put(s.tasks, t.id, t)}
  defp put_batch(s, b), do: %{s | batches: Map.put(s.batches, b.id, b)}
  defp changed(s), do: save(%{s | dirty: true})

  defp event(s, text) do
    Logger.info(text)
    %{s | events: Enum.take([{now_s(), text} | s.events], 100), dirty: true}
  end

  defp trim(s) do
    ended = for {id, b} <- s.batches, b.status in [:done, :failed, :cancelled], do: id
    drop = ended |> Enum.sort(:desc) |> Enum.drop(@keep_batches)
    %{s | batches: Map.drop(s.batches, drop), tasks: Map.reject(s.tasks, fn {{id, _}, _} -> id in drop end)}
  end

  defp save(s) do
    keep = s |> Map.take([:batches, :tasks, :seconds, :off, :events, :next]) |> Map.put(:format, 1)
    File.write!(s.file <> ".new", :erlang.term_to_binary(keep, [:compressed]))
    File.rename!(s.file <> ".new", s.file)
    s
  end

  defp load(s) do
    with {:ok, bin} <- File.read(s.file), %{format: 1} = kept <- read(bin) do
      tasks =
        Map.new(kept.tasks, fn
          {id, %{status: :running} = t} -> {id, idle(%{t | status: :queued})}
          other -> other
        end)

      Map.merge(s, %{Map.delete(kept, :format) | tasks: tasks})
    else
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
  defp log(_), do: nil

  defp now, do: System.monotonic_time(:millisecond)
  defp now_s, do: System.os_time(:second)
  defp label(s, name), do: s.nodes[name][:hostname] || name

  # ---- for the dashboard and the command line ----

  defp picture(s) do
    %{
      nodes:
        for {name, n} <- Enum.sort_by(s.nodes, fn {_, n} -> n.port end) do
          mine = for {_, %{node: ^name} = t} <- s.tasks, do: t

          %{
            name: name,
            hostname: n.hostname,
            cpu: n.cpu,
            online: n.online,
            on: name not in s.off,
            mode: if(n.report, do: n.policy.mode, else: :away),
            link: if(is_binary(n.link), do: n.link),
            report: n.report,
            jobs: length(mine),
            cores_used: Enum.sum(for t <- mine, do: t.needs.cores),
            cores_may: if(n.report, do: Policy.cores(n.policy.mode, n.report.cores), else: 0),
            paused: Enum.count(mine, & &1.paused)
          }
        end,
      batches:
        for {id, b} <- Enum.sort_by(s.batches, &elem(&1, 0), :desc) do
          tasks =
            for t <- tasks_of(s, id) do
              t
              |> Map.take([:item, :status, :stage, :seconds, :error, :drops, :fails, :earlier])
              |> Map.merge(%{node: t.node || t.done_by, paused: t.paused != nil, log: log(t)})
            end

          b
          |> Map.take([:id, :name, :status, :made, :ended, :result, :error, :count])
          |> Map.merge(%{type: b.type["name"], tasks: tasks, done: Enum.count(tasks, &(&1.status == :done))})
        end,
      events: for({at, text} <- s.events, do: %{at: at, text: text})
    }
  end
end
