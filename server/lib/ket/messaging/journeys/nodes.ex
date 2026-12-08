defmodule Ket.Messaging.Journeys.Nodes do
  @moduledoc """
  What each built-in node type does when a step job reaches it (05 §11.1), as a result for
  `Ket.Messaging.Journeys.Engine`: `{:next, port, target, changes}`, `{:wait, target, until, port}` (or with the
  next step job's extra args as a fifth element), `{:await, event, timeout_at}`, `{:done, state, port}`,
  `{:durable, input}` (a durable custom node) or `{:error, reason}` / `{:error, reason, detail}` (the node's error,
  then the journey's `on_error`). Every side effect is idempotent under the step key, so a re-run step replays it:

    * `wait`: `duration_ms`, or `until_local_time` (the next HH:MM in the user's `$timezone`, else the project's);
    * `wait_until`: waits for `event` until `timeout_ms` (port `event` or `timeout`);
    * `branch`: the first case whose KEX holds (ports `case_<i>`, `else`);
    * `split`: hash of `ket1.<journey id>.j.<usr_id>` against the arm weights (port = arm key; the arm is kept in
      `vars["$splits"]`);
    * `send`: one message through `Ket.Messaging.Send.deliver/2` (dedupe key = step key; port = the decision:
      `queued`, `deferred`, `suppressed`, `failed`); a per-message render the sandbox could not run now waits and
      re-runs the node (port `retry`, 5 times, backoff from 30 s), then fails; test mode: email to the member's
      own address, other channels skipped (port `skipped`);
    * `in_app`: an entry in the user's `$inbox` (at most 20, each with its TTL; an in-app message key or a `srv_`);
    * `action`: `kv.set`, `kv.delete` (User Store, `idem` = step key), `flag.override` (a per-user override with an
      optional TTL), `event.track` (an event of the user, deterministic uuid), `webhook` (the journey's data
      through a webhook channel connection, category operational); test mode skips `event.track` and `webhook`
      (port `skipped`);
    * `grant_offer`: `$offer.<key>` = `{value, grantedAt, expiresAt, source}` (05 §11.7), kept as `vars["$offer"]`
      for later templates' `offer`;
    * `custom`: a script-registered node (`Ket.Messaging.Journeys.CustomNodes`): a `sync` one runs its handler here
      and routes by the returned port; a `durable` one is `{:durable, input}` (the engine queues
      `Ket.Messaging.Jobs.Node`);
    * `exit`: completed.

  In test mode waits are compressed ×1/1000 (at least 1 s).
  """
  alias Ket.{Actor, Error}
  alias Ket.Flags.{Hash, Overrides}
  alias Ket.Messaging.Journeys.{CustomNodes, Engine}
  alias Ket.Messaging.{QuietHours, Send}

  @render_retries 5
  @inbox "$inbox"
  @inbox_max 20
  @inbox_ttl_ms 30 * 86_400_000

  @doc "Executes `node` for the step described by `s` (`e`, `j`, `v`, `node_id`, `now`, `args`)."
  @spec execute(map() | nil, map()) :: tuple()
  def execute(nil, _s), do: {:error, "node not in this version"}
  def execute(%{"type" => type} = node, s), do: run(type, node, s)

  defp run("wait", %{"duration_ms" => ms} = n, s),
    do: {:wait, n["next"], DateTime.add(s.now, compress(ms, s.e.test), :millisecond), "next"}

  defp run("wait", %{"until_local_time" => hhmm} = n, s) do
    at = next_local(s.now, hhmm, tz(s))
    delta = DateTime.diff(at, s.now, :millisecond)
    {:wait, n["next"], DateTime.add(s.now, compress(delta, s.e.test), :millisecond), "next"}
  end

  defp run("wait_until", n, %{args: %{"timeout" => true}}),
    do: {:next, "timeout", n["timeout_next"], %{}}

  defp run("wait_until", n, s),
    do:
      {:await, n["event"], DateTime.add(s.now, compress(n["timeout_ms"], s.e.test), :millisecond)}

  defp run("branch", n, s) do
    who = who(s.e)
    p = Engine.profile(s.e.env_id, s.e.user_id)

    found =
      n["cases"]
      |> Enum.with_index()
      |> Enum.find(fn {c, _} -> Engine.matches?(c["if"], s.e.env_id, who, p) end)

    case found do
      {c, i} -> {:next, "case_#{i}", c["next"], %{}}
      nil -> {:next, "else", n["else"], %{}}
    end
  end

  defp run("split", n, s) do
    b = Hash.bucket(s.j.id, "j", s.e.user_id)
    arm = pick(n["arms"], b, 0) || List.last(n["arms"])
    splits = Map.put(s.e.vars["$splits"] || %{}, s.node_id, arm["key"])
    {:next, arm["key"], arm["next"], %{vars: Map.put(s.e.vars, "$splits", splits)}}
  end

  defp run("send", n, s), do: send_message(n, s)
  defp run("send_broadcast", n, s), do: send_broadcast(n, s)

  defp run("in_app", n, s) do
    now_ms = DateTime.to_unix(s.now, :millisecond)
    id = s.e.id <> ":" <> s.node_id

    entry =
      %{
        "id" => id,
        "message" => n["message"],
        "survey" => n["survey"],
        "journey" => s.j.key,
        "at" => now_ms,
        "expiresAt" => now_ms + (n["ttl_ms"] || @inbox_ttl_ms)
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    put = fn old ->
      kept =
        for x <- List.wrap(old), is_map(x), x["id"] != id, (x["expiresAt"] || 0) > now_ms, do: x

      Enum.take(kept ++ [entry], -@inbox_max)
    end

    case Ket.UserKV.update(system(), s.e.env_id, s.e.user_id, @inbox, put) do
      {:ok, _} -> {:next, "next", n["next"], %{detail: %{"inbox" => id}}}
      {:error, e} -> {:error, e.message}
    end
  end

  defp run("action", n, s), do: action(n["action"], n, s)

  defp run("grant_offer", n, s) do
    now_ms = DateTime.to_unix(s.now, :millisecond)
    ttl = n["ttl_ms"]

    grant =
      %{
        "value" => n["value"],
        "grantedAt" => now_ms,
        "expiresAt" => ttl && now_ms + ttl,
        "source" => "journey:" <> s.j.id
      }

    case Ket.UserKV.put_reserved(s.e.env_id, s.e.user_id, "$offer." <> n["offer"], grant,
           ttl_ms: ttl,
           idem: Engine.step_key(s.e, s.node_id)
         ) do
      {:ok, _} ->
        offer = Map.merge(grant, %{"key" => n["offer"]})
        {:next, "next", n["next"], %{vars: Map.put(s.e.vars, "$offer", offer)}}

      {:error, e} ->
        {:error, e.message}
    end
  end

  defp run("exit", _n, _s), do: {:done, "completed", "exit"}
  defp run("custom", n, s), do: CustomNodes.run(n, s)
  defp run(type, _n, _s), do: {:error, "unknown node type #{type}"}

  defp pick([], _b, _acc), do: nil

  defp pick([a | rest], b, acc) do
    if b < acc + a["weight"], do: a, else: pick(rest, b, acc + a["weight"])
  end

  # --- send ---------------------------------------------------------------------------------------------------------

  defp send_message(n, s) do
    if s.e.test and n["channel"] != "email" do
      {:next, "skipped", n["next"], %{detail: %{"skipped" => "test mode sends email only"}}}
    else
      deliver(n, s)
    end
  end

  defp deliver(n, s) do
    send = %Send{
      env_id: s.e.env_id,
      user_id: s.e.user_id,
      channel: n["channel"],
      connection_id: n["connection"],
      topic: n["topic"],
      template_id: n["template_id"],
      template_version: n["template_version"],
      journey_id: s.j.id,
      journey_version: s.e.version,
      node_id: s.node_id,
      run_id: n["$run_id"],
      variant: n["$variant"],
      idempotency_key: n["$key"] || Engine.step_key(s.e, s.node_id),
      profile: send_profile(s.e),
      event: s.e.event,
      locale: n["locale"],
      vars: Map.merge(public_vars(s.e.vars), n["vars"] || %{}),
      source: source(s),
      message: if(s.e.test, do: %{"to" => %{"email" => s.e.test_to}}, else: %{}),
      context: %{
        journey: %{
          "key" => s.j.key,
          "version" => s.e.version,
          "node" => s.node_id,
          "enrollmentId" => s.e.id
        },
        nodes: s.e.vars["nodes"] || %{},
        offer: s.e.vars["$offer"],
        list: s.e.vars["$list"] || %{}
      }
    }

    if s.e.test and not is_binary(s.e.test_to),
      do: {:error, "test mode needs the member's email address"},
      else: sent(Send.deliver(send, now: s.now), n, s)
  end

  # --- send_broadcast (22 §3, #417) ---------------------------------------------------------------------------------

  # the audience `where` first (suppressed:audience), then one variant (the journey split hash over the weights) on
  # the block's channels: `first_reachable` stops at the first channel whose send is not suppressed, `all` sends on
  # each. Each channel's send has its own idempotency key (step key + channel). A broadcast run (#418) passes the
  # recipient's assigned `variant`, `run_id` and `key_base` (the key is then sha256(key_base.channel)).
  defp send_broadcast(n, s) do
    b = s.v.compiled["broadcast"] || %{}
    who = who(s.e)

    if Engine.matches?(get_in(b, ["audience", "where"]), s.e.env_id, who, nil) do
      v = variant(b["variants"] || [], s)
      results = broadcast_channels(b, v, n, s)
      port = best(Enum.map(results, & &1["status"]))
      vars = Map.put(s.e.vars, "$variant", v && v["key"])

      {:next, port, n["next"],
       %{vars: vars, detail: %{"variant" => v && v["key"], "sends" => results}}}
    else
      {:next, "suppressed", n["next"], %{detail: %{"reason" => "audience"}}}
    end
  end

  defp variant(vs, %{variant: key}) when is_binary(key), do: Enum.find(vs, &(&1["key"] == key))
  defp variant([], _s), do: nil
  defp variant([v], _s), do: v
  defp variant(vs, s), do: pick(vs, Hash.bucket(s.j.id, "b", s.e.user_id), 0) || List.last(vs)

  defp broadcast_channels(b, v, n, s) do
    channels =
      if s.e.test,
        do: Enum.filter(b["channels"] || [], &(&1["channel"] == "email")),
        else: b["channels"] || []

    Enum.reduce_while(channels, [], fn ch, acc ->
      content = Map.put((v && v["content"][ch["channel"]]) || %{}, "$variant", v && v["key"])
      r = broadcast_send(ch, content, n, s)
      acc = acc ++ [r]

      if b["delivery"] == "all" or r["status"] in ~w(suppressed failed skipped),
        do: {:cont, acc},
        else: {:halt, acc}
    end)
  end

  defp broadcast_send(%{"channel" => "in_app"}, content, n, s) do
    node = Map.merge(content, %{"type" => "in_app", "next" => n["next"]})

    case run("in_app", node, s) do
      {:next, _, _, %{detail: d}} ->
        %{"channel" => "in_app", "status" => "queued", "inbox" => d["inbox"]}

      {:error, m} ->
        %{"channel" => "in_app", "status" => "failed", "reason" => m}
    end
  end

  defp broadcast_send(ch, content, n, s) do
    node =
      Map.merge(content, %{
        "channel" => ch["channel"],
        "connection" => ch["connection"],
        "topic" => ch["topic"],
        "next" => n["next"],
        "$key" => broadcast_key(s, ch["channel"]),
        "$run_id" => s[:run_id]
      })

    case deliver(node, s) do
      {:next, status, _, %{detail: d}} ->
        %{
          "channel" => ch["channel"],
          "status" => status,
          "delivery_id" => d["delivery_id"],
          "reason" => d["reason"]
        }

      {:error, m} ->
        %{"channel" => ch["channel"], "status" => "failed", "reason" => m}
    end
  end

  defp broadcast_key(%{key_base: base}, channel) when is_binary(base),
    do: :sha256 |> :crypto.hash(base <> "." <> channel) |> Base.encode16(case: :lower)

  defp broadcast_key(s, channel), do: Engine.step_key(s.e, s.node_id) <> ":" <> channel

  @rank %{"queued" => 0, "deferred" => 1, "failed" => 2, "suppressed" => 3}

  defp best([]), do: "skipped"
  defp best(statuses), do: Enum.min_by(statuses, &Map.get(@rank, &1, 4))

  defp source(%{e: %{test: true}}), do: "test"
  defp source(%{j: %{kind: "broadcast"}}), do: "broadcast"
  defp source(_s), do: "journey"

  defp sent({:ok, r}, n, _s),
    do:
      {:next, r.status, n["next"],
       %{detail: %{"delivery_id" => r.delivery_id, "reason" => r.reason}}}

  # the sandbox was busy or down: nothing was recorded, so the node re-runs later under a new step key
  defp sent({:error, %Error{code: :unavailable} = e}, _n, s) do
    tries = (s[:args] || %{})["render_retry"] || 0

    if tries < @render_retries do
      at = DateTime.add(s.now, compress(30_000 * 2 ** tries, s.e.test), :millisecond)
      {:wait, s.node_id, at, "retry", %{"render_retry" => tries + 1}}
    else
      {:error, e.message}
    end
  end

  defp sent({:error, e}, _n, _s), do: {:error, e.message}

  # the profile the seam gives (tests), else nil: the pipeline reads it
  defp send_profile(e) do
    case Application.get_env(:ket, Ket.Messaging.Journeys, [])[:profiles] do
      f when is_function(f, 2) -> f.(e.env_id, e.user_id)
      _ -> nil
    end
  end

  @doc "Enrollment vars as templates and webhooks see them: without the engine's `$` keys and `nodes`."
  @spec public_vars(map()) :: map()
  def public_vars(vars),
    do: Map.reject(vars || %{}, fn {k, _} -> String.starts_with?(k, "$") or k == "nodes" end)

  # --- actions ------------------------------------------------------------------------------------------------------

  defp action("kv.set", n, s) do
    opts = [idem: Engine.step_key(s.e, s.node_id), ttl_ms: n["ttl_ms"]]

    case Ket.UserKV.set(actor(s), s.e.env_id, s.e.user_id, n["key"], n["value"], opts) do
      {:ok, _} -> {:next, "next", n["next"], %{}}
      {:error, e} -> {:error, e.message}
    end
  end

  defp action("kv.delete", n, s) do
    case Ket.UserKV.delete(actor(s), s.e.env_id, s.e.user_id, n["key"],
           idem: Engine.step_key(s.e, s.node_id)
         ) do
      {:ok, _} -> {:next, "next", n["next"], %{}}
      {:error, e} -> {:error, e.message}
    end
  end

  defp action("flag.override", n, s) do
    case Overrides.set(
           s.e.env_id,
           n["flag"],
           %{user_id: s.e.user_id},
           n["variant"],
           [ttl_ms: n["ttl_ms"]],
           actor(s)
         ) do
      {:ok, _, _} -> {:next, "next", n["next"], %{}}
      {:error, e} -> {:error, e.message}
    end
  end

  # a test run never appends real events (they would start live journeys) or calls outside endpoints
  defp action(a, n, %{e: %{test: true}}) when a in ~w(event.track webhook),
    do: {:next, "skipped", n["next"], %{detail: %{"skipped" => "test mode"}}}

  defp action("event.track", n, %{e: %{app_user_id: nil}} = s),
    do: {:next, "skipped", n["next"], %{detail: %{"skipped" => "anonymous user"}, vars: s.e.vars}}

  defp action("event.track", n, s) do
    event = %{
      "event" => n["event"],
      "uuid" => Engine.uuid([Engine.step_key(s.e, s.node_id), "track"]),
      "ts" => DateTime.to_unix(s.now, :millisecond),
      "app_user_id" => s.e.app_user_id,
      "properties" =>
        Map.merge(n["properties"] || %{}, %{"$journey" => s.j.key, "$node" => s.node_id})
    }

    Engine.emit(s.e.env_id, [event])
    {:next, "next", n["next"], %{}}
  end

  defp action("webhook", n, s) do
    data =
      Map.merge(n["data"] || %{}, %{
        "journey" => %{
          "id" => s.j.id,
          "key" => s.j.key,
          "version" => s.e.version,
          "node" => s.node_id
        },
        "enrollment_id" => s.e.id,
        "user" => %{"id" => s.e.user_id, "app_id" => s.e.app_user_id},
        "vars" => public_vars(s.e.vars)
      })

    send = %Send{
      env_id: s.e.env_id,
      user_id: s.e.user_id,
      channel: "webhook",
      connection_id: n["connection"],
      category: "operational",
      journey_id: s.j.id,
      journey_version: s.e.version,
      node_id: s.node_id,
      idempotency_key: n["$key"] || Engine.step_key(s.e, s.node_id),
      profile: %{props: %{}},
      source: if(s.e.test, do: "test", else: "journey"),
      message: %{"data" => data}
    }

    case Send.deliver(send, now: s.now) do
      {:ok, r} -> {:next, "next", n["next"], %{detail: %{"delivery_id" => r.delivery_id}}}
      {:error, e} -> {:error, e.message}
    end
  end

  defp action(a, _n, _s), do: {:error, "unknown action #{a}"}

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp who(e), do: %{user_id: e.user_id, app_user_id: e.app_user_id, vars: e.vars, event: e.event}

  defp actor(s), do: %Actor{kind: :system, id: "journey:" <> s.j.id}
  defp system, do: %Actor{kind: :system, id: "system"}

  defp compress(ms, true), do: max(div(ms, 1000), 1000)
  defp compress(ms, _), do: ms

  defp tz(s) do
    props = Engine.profile(s.e.env_id, s.e.user_id).props

    Enum.find([props["$timezone"], project_tz(s.j.project_id)], &QuietHours.zone?/1) ||
      "Etc/UTC"
  end

  defp project_tz(project_id) do
    case Ket.Tenancy.get_project(project_id) do
      %{timezone: tz} -> tz
      _ -> nil
    end
  end

  @doc "The next instant at local time `hhmm` (HH:MM) in zone `tz` after `now` (a DST gap moves to its end)."
  @spec next_local(DateTime.t(), String.t(), String.t()) :: DateTime.t()
  def next_local(now, hhmm, tz) do
    {:ok, time} = Time.from_iso8601(hhmm <> ":00")
    local = DateTime.shift_zone!(now, tz)
    today = at(DateTime.to_date(local), time, tz)

    at =
      if DateTime.compare(today, now) == :gt,
        do: today,
        else: at(Date.add(DateTime.to_date(local), 1), time, tz)

    DateTime.shift_zone!(at, "Etc/UTC")
  end

  defp at(date, time, zone) do
    case DateTime.new(date, time, zone) do
      {:ok, dt} -> dt
      {:ambiguous, first, _} -> first
      {:gap, _, after_gap} -> after_gap
    end
  end
end
