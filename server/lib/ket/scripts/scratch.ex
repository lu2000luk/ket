defmodule Ket.Scripts.Scratch do
  @moduledoc """
  The scratchpad (03 §22, R-23): a script body run once, as its caller, without saving anything but an audit row.

  `start/3` (Op `scripts.scratch_run`) checks the limits, computes the capability ceiling (`ceiling/3`: the caller's
  permissions in the environment ∩ the bridge catalog) and starts a `Ket.Scripts.Scratch.Run` on a `scripts` node
  (this one when it runs the runtime). The run bundles the source in memory (`Ket.Scripts.Build.scratch_bundle/2`,
  or `config :ket, #{inspect(__MODULE__)}, bundler: mod` in tests), invokes it once on the sandbox pool as entrypoint
  `scratch` under the run id (an `inv_` id) and buffers its events for 10 min: `log`, `call`, `result`, `error`,
  then `done`. `events/5` (Op `scripts.scratch_stream`), `subscribe/4` (its SSE route) and `cancel/3` (Op
  `scripts.scratch_cancel`) find the run through the cluster-wide pg group `{:ket_scratch_run, id}` and answer
  only its starter (same actor kind and id; anyone else gets `not_found`).

  Bridge context of the invocation: `capabilities` = the ceiling, `scratch: %{actor, run_id, read_only, sink}`.
  With it the bridge runs Op-backed ops as the caller (audited as the member, `via: "scratchpad"`, the run id as
  request id), refuses writes of a read-only run (`forbidden_capability`, `details.reason: "scratch_read_only"`),
  forces connector reads, audits non-Op writes itself and sends each call and log flush to the run (`sink`).

  Limits: wall time `timeout_ms` (default 10 s, at most 30 s; CPU is bounded by it, as for every invocation),
  memory per the pool, egress per §5.5, 30 runs/min per caller (a token bucket: 30, refilled at one run per 2 s)
  and at most 3 running at once per caller (cluster-wide). shortcut: the run-rate bucket is node-local, so a caller
  spreading starts over several API nodes gets that much more.
  """
  alias Ket.{Actor, Authz, Cluster, Error}
  alias Ket.Ingest.RateLimit
  alias Ket.Scripts.Bridge.{Catalog, Dispatch}
  alias Ket.Scripts.Scratch.Run

  @default_ms 10_000
  @max_ms 30_000
  @max_source 1_048_576
  @max_running 3
  # 2 tokens per run at 1 token/s, burst 60: 30 runs, then one every 2 s (30/min)
  @rate {1, 60}
  @kinds ~w(user event flag cohort insight crash session dataset)
  # bridge capabilities that are named differently as permissions (01 §4.5)
  @as_perm %{
    "kv" => "users",
    "policies" => "experiments",
    "metrics" => "analytics",
    "obs" => "analytics",
    "ket_peers" => "integrations"
  }
  # ops without a catalog capability that a scratch run gates on the caller's permission
  @extra ~w(connectors:read connectors:write secrets:read)

  @doc "The context kinds `utils.scratchpad.*` loads."
  def kinds, do: @kinds

  @doc "The default and maximum wall time of a run (ms)."
  def timeouts, do: {@default_ms, @max_ms}

  @doc "The largest source accepted (bytes)."
  def max_source, do: @max_source

  @doc """
  Starts a run for `actor` in `target` (`Ket.Ops` target, with `env`). `input`: `source`, `lang` (`"ts" | "js"`),
  `context` (`%{kind, id}`), `args`, `allow_writes`, `confirm`, `timeout_ms`. Returns `{:ok, %{run_id, status,
  read_only, capabilities}}`.
  """
  @spec start(Actor.t(), map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def start(%Actor{} = actor, target, input) do
    writes = input[:allow_writes] == true

    with :ok <- source(input[:source]),
         :ok <- confirmed(target, writes, input[:confirm] == true),
         :ok <- rate(actor),
         :ok <- running(actor),
         {:ok, node} <- node_for_run() do
      run_id = Ket.ID.generate("inv")
      caps = ceiling(actor, target)

      args = %{
        run_id: run_id,
        owner: owner(actor),
        actor: %{actor | via: :scratchpad, request_id: run_id},
        target: Map.take(target, [:org_id, :project_id, :env_id]),
        timezone: timezone(target),
        source: input.source,
        lang: input[:lang] || "ts",
        context: context(input[:context]),
        args: input[:args],
        read_only: not writes,
        capabilities: caps,
        mask: pii_mask(actor, target),
        timeout_ms: min(input[:timeout_ms] || @default_ms, @max_ms)
      }

      with :ok <- start_run(node, args),
           do:
             {:ok,
              %{run_id: run_id, status: "running", read_only: not writes, capabilities: caps}}
    end
  end

  defp source(s) when is_binary(s) and byte_size(s) in 1..@max_source, do: :ok

  defp source(_),
    do: {:error, Error.new(:invalid_input, "source must be 1 byte to 1 MiB of script text")}

  defp confirmed(%{env: %{} = env}, true, false) do
    if Ket.Tenancy.env_behaviour?(env, "confirm_changes"),
      do:
        {:error,
         Error.new(
           :confirmation_required,
           "a scratch run with allow_writes in this environment needs confirm: true"
         )},
      else: :ok
  end

  defp confirmed(_target, _writes, _confirm), do: :ok

  defp rate(actor) do
    case RateLimit.check_bucket({:scratch, owner(actor)}, 2, @rate) do
      :ok ->
        :ok

      {:error, s} ->
        {:error,
         Error.new(:rate_limited, "at most 30 scratch runs per minute", %{retry_after: s})}
    end
  end

  defp running(actor) do
    if length(Cluster.group({:ket_scratch_owner, owner(actor)})) >= @max_running,
      do: {:error, Error.new(:rate_limited, "at most #{@max_running} scratch runs at once")},
      else: :ok
  end

  # where the runtime runs: this node, else a scripts node (as Ket.Scripts.Replay)
  defp node_for_run do
    if :ets.whereis(:ket_wd_procs) != :undefined do
      {:ok, node()}
    else
      case Ket.Cluster.members(:scripts) do
        [] -> {:error, Error.new(:unavailable, "no node runs scripts")}
        nodes -> {:ok, Enum.random(nodes)}
      end
    end
  end

  defp start_run(node, args) do
    res =
      if node == node(),
        do: start_child(args),
        else: :erpc.call(node, __MODULE__, :start_child, [args], 5_000)

    case res do
      {:ok, _pid} -> :ok
      _ -> {:error, Error.new(:unavailable, "the scratch run did not start")}
    end
  catch
    _, _ -> {:error, Error.new(:unavailable, "the scripts node did not answer")}
  end

  @doc false
  def start_child(args), do: DynamicSupervisor.start_child(__MODULE__.Sup, {Run, args})

  # OD-26: a caller without pii:read sees PII-tagged values masked in what the bridge answers the run; a model
  # (agent, MCP) always does (07 §5.14)
  defp pii_mask(actor, target) do
    if Actor.model?(actor) or
         not Authz.can?(actor, "pii:read", Map.take(target, [:org_id, :project_id, :env_id])),
       do: target.project_id |> Ket.Events.pii_properties() |> Map.keys() |> MapSet.new()
  end

  defp timezone(%{project_id: p}) when is_binary(p) do
    case Ket.Tenancy.get_project(p) do
      %{timezone: tz} when is_binary(tz) -> tz
      _ -> "UTC"
    end
  end

  defp timezone(_), do: "UTC"

  defp context(%{kind: k, id: id}), do: %{"kind" => k, "id" => id}
  defp context(%{"kind" => k, "id" => id}), do: %{"kind" => k, "id" => id}
  defp context(_), do: nil

  @doc false
  # an agent run's scratch belongs to its member (08 §13 agent helpers): the scratchpad streams what the agent ran,
  # and the agent shares the member's run rate and concurrency limits
  def owner(%Actor{kind: :agent, on_behalf_of: m}) when is_binary(m), do: {:member, m}
  def owner(%Actor{kind: kind, id: id}), do: {kind, id}

  @doc """
  The bridge capabilities of a scratch run of `actor` in `target` (03 §22): each capability of the bridge catalog
  (plus `connectors:read|write` and `secrets:read`) whose permission the actor holds there (`kv:*`, `policies:*`
  and `metrics:*` are checked as `users:*`, `experiments:*` and `analytics:*`).
  """
  @spec ceiling(Actor.t(), map()) :: [String.t()]
  def ceiling(actor, target) do
    pairs =
      (Catalog.capabilities() ++ @extra)
      |> Enum.uniq()
      |> Enum.map(&{&1, as_perm(&1)})
      |> Enum.filter(fn {_, perm} -> Authz.valid?(perm) end)

    res = Map.take(target, [:org_id, :project_id, :env_id])
    missing = Authz.missing(actor, Enum.map(pairs, &elem(&1, 1)), res)
    pairs |> Enum.reject(fn {_, p} -> p in missing end) |> Enum.map(&elem(&1, 0)) |> Enum.sort()
  end

  defp as_perm(cap) do
    [r, a] = String.split(cap, ":", parts: 2)
    Map.get(@as_perm, r, r) <> ":" <> a
  end

  # --- the running run --------------------------------------------------------------------------------------------

  @doc """
  The events of run `run_id` after event id `after` (at most `limit`): `{:ok, %{run_id, status, done, events,
  next}}`, `next` the last id returned (pass it as `after`).
  """
  @spec events(Actor.t(), String.t(), String.t(), non_neg_integer(), pos_integer()) ::
          {:ok, map()} | {:error, Error.t()}
  def events(actor, env_id, run_id, after_id, limit),
    do: call(run_id, {:events, owner(actor), env_id, after_id, limit, nil})

  @doc """
  As `events/5` with every event so far after `after`, and subscribes the calling process: each later event comes
  as `{:ket_scratch_event, run_id, event}` until the `done` event.
  """
  @spec subscribe(Actor.t(), String.t(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, Error.t()}
  def subscribe(actor, env_id, run_id, after_id),
    do: call(run_id, {:events, owner(actor), env_id, after_id, :all, self()})

  @doc """
  As `events/5`, first waiting up to `wait_ms` for the run's `done` event (an agent reading a run it just started,
  08 §13). The subscription lives in a short task, so no event reaches the caller's mailbox.
  """
  @spec wait(
          Actor.t(),
          String.t(),
          String.t(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) ::
          {:ok, map()} | {:error, Error.t()}
  def wait(actor, env_id, run_id, after_id, limit, wait_ms) when wait_ms > 0 do
    task =
      Task.async(fn ->
        case subscribe(actor, env_id, run_id, after_id) do
          {:ok, %{done: false}} -> await_done(run_id)
          _ -> :ok
        end
      end)

    _ = Task.yield(task, wait_ms) || Task.shutdown(task, :brutal_kill)
    events(actor, env_id, run_id, after_id, limit)
  end

  def wait(actor, env_id, run_id, after_id, limit, _wait_ms),
    do: events(actor, env_id, run_id, after_id, limit)

  defp await_done(run_id) do
    receive do
      {:ket_scratch_event, ^run_id, %{event: "done"}} -> :ok
      {:ket_scratch_event, ^run_id, _ev} -> await_done(run_id)
    end
  end

  @doc "Cancels run `run_id`: its bridge authority ends at once and its `done` event says `cancelled`."
  @spec cancel(Actor.t(), String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def cancel(actor, env_id, run_id), do: call(run_id, {:cancel, owner(actor), env_id})

  defp call(run_id, msg) do
    case Cluster.group({:ket_scratch_run, run_id}) do
      [pid | _] ->
        try do
          GenServer.call(pid, msg, 5_000)
        catch
          :exit, _ -> not_found()
        end

      [] ->
        not_found()
    end
  end

  @doc false
  def not_found,
    do: {:error, Error.new(:not_found, "no such scratch run (runs are kept 10 minutes)")}

  # --- utils.scratchpad.* (the bridge op `scratchpad.load`) -------------------------------------------------------

  @doc false
  # loads a page entity through its read Op, as the caller (Ket.Scripts.Bridge.Dispatch.run_op/3)
  def load(call, %{"kind" => kind, "id" => id}) when kind in @kinds and is_binary(id),
    do: load(kind, id, call)

  def load(_call, _args),
    do:
      {:error,
       Error.new(:invalid_input, "scratchpad.load needs kind (#{Enum.join(@kinds, ", ")}) and id")}

  defp load("user", id, call), do: Dispatch.run_op("users.get", call, %{"user_id" => id})
  defp load("flag", id, call), do: Dispatch.run_op("flags.get", call, %{"key" => id})
  defp load("cohort", id, call), do: Dispatch.run_op("cohorts.get", call, %{"id" => id})
  defp load("insight", id, call), do: Dispatch.run_op("insights.get", call, %{"id" => id})
  defp load("crash", id, call), do: Dispatch.run_op("crashes.get", call, %{"id" => id})

  defp load("event", id, call) do
    with {:ok, %{events: events}} <-
           Dispatch.run_op("events.list", call, %{"uuid" => id, "limit" => 1}) do
      case events do
        [e | _] -> {:ok, e}
        [] -> {:error, Error.new(:not_found, "no event #{id}")}
      end
    end
  end

  # an eval dataset with its first 200 entries in the import format (04 §15.3: what dataset.preprocess sees)
  defp load("dataset", id, call) do
    with {:ok, d} <- Dispatch.run_op("ai_eval_datasets.get", call, %{"dataset" => id}),
         {:ok, %{items: items, next: next}} <-
           Dispatch.run_op("ai_eval_datasets.list_items", call, %{"dataset" => id, "limit" => 200}) do
      {:ok, %{dataset: d, entries: Enum.map(items, &entry/1), truncated: next != nil}}
    end
  end

  defp load("session", id, call) do
    with {:ok, %{events: events, next: next}} <-
           Dispatch.run_op("events.list", call, %{"session_id" => id, "limit" => 1000}) do
      {:ok, %{id: id, events: Enum.reverse(events), truncated: next != nil}}
    end
  end

  # the import format (as Ket.AI.Evals.Datasets.portable/1; Ket.AI depends on this boundary, not the reverse)
  defp entry(i) do
    input = i.input || %{}

    text =
      case input["messages"] do
        [%{"role" => "user", "content" => c}] when is_binary(c) -> %{"input" => c}
        nil -> %{}
        ms -> %{"messages" => ms}
      end

    text
    |> Map.merge(%{
      "id" => i.id,
      "variables" => input["variables"],
      "expected" => i.expected,
      "metadata" => if(i.metadata in [nil, %{}], do: nil, else: i.metadata)
    })
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end
end
