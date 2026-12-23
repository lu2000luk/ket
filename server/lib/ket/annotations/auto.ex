defmodule Ket.Annotations.Auto do
  @moduledoc """
  Automatic annotations (22 §19): the handler of the internal event bus (`[:ket, :webhooks, :event]`, emitted by
  `Ket.Webhooks.Dispatch` once an event's fan-out committed, the same events webhook endpoints and event alert rules
  get). Each mapped event writes one `source: "auto"` row through `Ket.Annotations.upsert_auto/2`, keyed by the
  entity (`source_ref`), so a redelivered event changes nothing:

  | event | kind | shape |
  |---|---|---|
  | `release.deployed` | `deploy` | moment at `deployed_at`, the deploy's env |
  | `release.created` | `release` | moment at `first_seen_at`, every env |
  | `flag.changed`, `flag.rollout_halted`, `flag.scheduled_change_failed` | `flag` | moment naming the flag and the change |
  | `experiment.started`, `.stopped`, `.concluded` | `experiment` | moment per event |
  | `incident.firing` → `incident.resolved` | `incident` | range, open (ends "now") while firing |
  | `broadcast.run_started` → `.run_completed` / `.run_failed` | `broadcast` | range of the run |
  | `script.deployed`, `script.canary_*`, `script.quarantined` | `script_deploy` | moment |
  | `ai.routing_changed` | `ai_routing` | moment (off by default) |

  Two more come without an event: Cloudflare audit logs (`Ket.Cloudflare.Logpush`) write `deploy` for workers and
  `infra` for WAF rules, DNS records, cache purges and page rules.

  `annotation.*` events are never mapped (no echo). Rows are written whatever the kind toggles say: turning a kind
  on shows its history. A row carries the tag `release:<version>`, `flag:<key>`, `experiment:<key>` or `script:<slug>`
  of what it is about, to filter by here and in Grafana.
  """
  require Logger

  alias Ket.Annotations
  alias Ket.Annotations.Annotation

  @handler "ket-annotations-auto"

  @doc "Attaches the bus handler (once per node; idempotent)."
  @spec attach() :: :ok
  def attach do
    :telemetry.detach(@handler)
    :ok = :telemetry.attach(@handler, [:ket, :webhooks, :event], &__MODULE__.handle_event/4, nil)
  end

  @doc false
  def handle_event(_event, _measurements, meta, _config) do
    on_event(meta)
  rescue
    # a raising handler would be detached by :telemetry: log and keep listening
    e -> Logger.warning("automatic annotations failed: #{Exception.message(e)}")
  end

  @doc """
  One bus event (`%{type, org_id, project_id, env_id, object, event_id?, created_at?}`; an org event carries its
  project in `object.project_id`): writes its annotation, if the type maps to one.
  """
  @spec on_event(map()) :: :ok
  def on_event(%{type: "annotation." <> _}), do: :ok

  def on_event(%{type: type, object: %{} = o} = ev) do
    project = ev[:project_id] || o["project_id"]

    with true <- is_binary(project),
         %{} = attrs <- map(type, o, at(ev), ev) do
      {:ok, _} = Annotations.upsert_auto(project, Map.put_new(attrs, :env_id, ev[:env_id]))
    end

    :ok
  end

  def on_event(_ev), do: :ok

  # --- mapping -----------------------------------------------------------------------------------------------------

  defp map("release.deployed", o, at, _ev) do
    moment("deploy", "deploy:#{o["id"]}", ts(o["deployed_at"]) || at, "Deployed #{o["version"]}")
    |> Map.put(:url, o["url"])
    |> tagged("release", o["version"])
  end

  defp map("release.created", o, at, _ev) do
    moment(
      "release",
      "release:#{o["id"]}",
      ts(o["first_seen_at"]) || at,
      "Release #{o["version"]}"
    )
    |> Map.put(:env_id, nil)
    |> tagged("release", o["version"])
  end

  defp map("flag.changed", o, at, ev) do
    ref = "flag:#{o["flag_id"]}:#{ev[:env_id]}:#{o["version"]}"

    moment("flag", ref, at, "Flag #{o["flag_key"]}: #{o["change"]}")
    |> tagged("flag", o["flag_key"])
  end

  defp map("flag." <> what = type, o, at, ev)
       when what in ["rollout_halted", "scheduled_change_failed"] do
    text =
      if what == "rollout_halted",
        do: "rollout halted (#{o["action"]})",
        else: "scheduled change failed: #{o["error"]}"

    moment("flag", event_ref(type, o, ev), at, "Flag #{o["flag_key"]}: #{text}")
    |> tagged("flag", o["flag_key"])
  end

  defp map("experiment." <> what, o, at, ev) when what in ["started", "stopped", "concluded"] do
    time = ts(o["started_at"] || o["stopped_at"] || get_in(o, ["decision", "at"])) || at
    ship = get_in(o, ["decision", "ship"])
    text = "Experiment #{o["key"]} #{what}" <> if(ship, do: " (shipped #{ship})", else: "")

    moment("experiment", event_ref("experiment." <> what, o, ev), time, text)
    |> tagged("experiment", o["key"])
  end

  defp map("incident.firing", o, at, _ev) do
    %{
      kind: "incident",
      source_ref: "incident:#{o["id"]}",
      starts_at: ts(o["started_at"]) || at,
      ends_at: nil,
      open: true,
      text: clip("Incident: #{o["title"]}")
    }
  end

  defp map("incident.resolved", o, at, _ev) do
    %{
      kind: "incident",
      source_ref: "incident:#{o["id"]}",
      starts_at: ts(o["started_at"]) || at,
      ends_at: ts(o["resolved_at"]) || at,
      open: false,
      text: clip("Incident: #{o["title"]}")
    }
  end

  defp map("broadcast.run_started", o, at, _ev) do
    run = o["run"] || %{}

    %{
      kind: "broadcast",
      source_ref: "broadcast_run:#{run["id"]}",
      starts_at: at,
      ends_at: nil,
      open: true,
      text: clip("Broadcast #{o["name"] || o["key"]} (run #{run["run"]})")
    }
  end

  defp map("broadcast.run_" <> end_, o, at, _ev) when end_ in ["completed", "failed"] do
    run = o["run"] || %{}
    done = ts(run["completed_at"] || run["cancelled_at"]) || at

    %{
      kind: "broadcast",
      source_ref: "broadcast_run:#{run["id"]}",
      starts_at: earliest(ts(run["test_sent_at"]) || done, done),
      ends_at: done,
      open: false,
      text:
        clip(
          "Broadcast #{o["name"] || o["key"]} (run #{run["run"]})" <>
            if(end_ == "failed", do: " failed", else: "")
        )
    }
  end

  defp map("script.deployed", o, at, ev) do
    verb = if o["rollback"], do: "Rolled back", else: "Deployed"
    text = "#{verb} script #{o["slug"]} v#{o["version"]} (#{o["track"]})"

    moment("script_deploy", event_ref("script.deployed", o, ev), at, text)
    |> tagged("script", o["slug"])
  end

  defp map("script.quarantined" = type, o, at, ev),
    do:
      moment(
        "script_deploy",
        event_ref(type, o, ev),
        at,
        "Script #{o["reason"] || "quarantined"}"
      )

  defp map("script.canary_" <> what = type, o, at, ev)
       when what in ["stepped", "promoted", "rolled_back"] do
    text =
      case what do
        "stepped" -> "Script canary at #{(o["rollout_bp"] || 0) / 100} %"
        "promoted" -> "Script canary promoted"
        "rolled_back" -> "Script canary rolled back: #{o["reason"]}"
      end

    moment("script_deploy", event_ref(type, o, ev), at, text)
  end

  defp map("ai.routing_changed", o, at, ev),
    do:
      moment(
        "ai_routing",
        event_ref("ai.routing_changed", o, ev),
        at,
        "AI routing: #{o["summary"]}"
      )

  defp map(_type, _o, _at, _ev), do: nil

  defp moment(kind, ref, at, text),
    do: %{kind: kind, source_ref: ref, starts_at: at, ends_at: nil, open: false, text: clip(text)}

  defp tagged(attrs, _what, nil), do: attrs

  defp tagged(attrs, what, name),
    do: Map.put(attrs, :tags, List.wrap(Annotation.tag("#{what}:#{name}")))

  # one row per delivered event: the event id is the same on every retry of its dispatch
  defp event_ref(type, o, ev) do
    id =
      ev[:event_id] ||
        :sha256 |> :crypto.hash(:erlang.term_to_binary({type, o})) |> Base.encode16(case: :lower)

    "#{type}:#{String.slice(id, 0, 64)}"
  end

  defp clip(text), do: String.slice(text, 0, Annotation.max_text())

  defp at(ev), do: ts(ev[:created_at]) || DateTime.utc_now()

  defp earliest(a, b), do: if(DateTime.compare(a, b) == :gt, do: b, else: a)

  defp ts(%DateTime{} = t), do: t

  defp ts(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end

  defp ts(_), do: nil
end
