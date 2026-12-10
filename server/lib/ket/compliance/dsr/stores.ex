defmodule Ket.Compliance.DSR.Stores do
  @moduledoc """
  The DSR stores `Ket.Compliance` owns (06 §5.6.2): every analytics table with subject columns (deleted by the
  delete batcher through `Ket.Compliance.DSR.CH`, whatever context writes it, as retention does) and the app-DB
  User Store and computed values. Stores of app-DB tables other contexts own live there (`Ket.Feedback.DSRStore`,
  `Ket.AI.DSRStore`, `Ket.Revenue.DSRStore`); `Ket.Compliance.DSR.Registry` lists them all.
  """

  defmodule Events do
    @moduledoc "`ch:events`: raw events and heatmap points."
    use Ket.Compliance.DSR.Store, name: "ch:events", tables: ~w(events heatmap_points)
  end

  defmodule Users do
    @moduledoc """
    `ch:users`: profiles, rollups, devices, identity overrides, User Store change log and behavior vectors. After
    the delete the identity hot map forgets the ids on every node.
    """
    use Ket.Compliance.DSR.Store,
      name: "ch:users",
      tables:
        ~w(users user_properties user_event_counts user_devices user_platforms user_id_overrides user_kv_changes
           user_behavior_vectors)

    alias Ket.Users.Identity

    @impl true
    def erase(subjects, opts) do
      with {:ok, n} <- CH.delete(tables(), subjects, opts) do
        for s <- subjects,
            s.user_ids != [],
            do: Identity.invalidate(s.env_id, s.user_ids)

        {:ok, n}
      end
    end
  end

  defmodule Sessions do
    @moduledoc "`ch:sessions`: web and app sessions."
    use Ket.Compliance.DSR.Store, name: "ch:sessions", tables: ~w(sessions)
  end

  defmodule Crashes do
    @moduledoc """
    `ch:crash_occurrences`: crash events (their attachment and minidump objects first, keys from the payload) and
    release-health sessions. Issues hold no subject ids (`issue_activities` actors are members).
    """
    use Ket.Compliance.DSR.Store,
      name: "ch:crash_occurrences",
      tables: ~w(crash_occurrences release_sessions),
      objects: [{"crash_occurrences", :crash_keys}]
  end

  defmodule Feedback do
    @moduledoc "`ch:feedback_texts`: the ClickHouse mirrors of feedback (the app-DB rows are `app:feedback`)."
    use Ket.Compliance.DSR.Store, name: "ch:feedback_texts", tables: ~w(feedback feedback_texts)
  end

  defmodule ConsentRecords do
    @moduledoc """
    `ch:consent_records`: the consent proof ledger. Erasure pseudonymizes the subject's ids (subject HMAC) and keeps
    the rows for their 5-year proof period (OD-22); a request with `retain_consent_proof: false` deletes them.
    """
    use Ket.Compliance.DSR.Store, name: "ch:consent_records", tables: ~w(consent_records)

    @impl true
    def erase(subjects, opts) do
      if opts[:retain_consent_proof] == false,
        do: CH.delete(tables(), subjects, opts),
        else: CH.pseudonymize(tables(), subjects, opts)
    end
  end

  defmodule Otel do
    @moduledoc """
    `ch:otel`: the person's OpenTelemetry spans, logs and trace summaries (12 §6.2, linked by `user_id` /
    `distinct_id` at ingest), and the kept request traces that named them (13 §20.1: `request_traces`; their spans
    are Ket's `otel_spans` rows, same subject columns) with their edge HTTP logs (27 §10.1: `edge_http_logs` by
    `user_id`, and by `request_id` for the subject's request traces, erased before them). Metric points hold no
    subject column (`otel_metrics` is exempt).
    """
    use Ket.Compliance.DSR.Store,
      name: "ch:otel",
      tables: ~w(otel_spans otel_logs otel_traces request_traces edge_http_logs)

    @edge "edge_http_logs"

    @impl true
    def erase(subjects, opts) do
      with {:ok, linked} <- CH.delete_linked(@edge, subjects, opts),
           {:ok, n} <- CH.delete(tables(), subjects, opts),
           do: {:ok, linked + n}
    end

    @impl true
    def verify(s, opts) do
      with {:ok, linked} <- CH.count_linked(@edge, s, opts),
           {:ok, n} <- CH.count(tables(), s, opts),
           do: {:ok, linked + n}
    end
  end

  defmodule AI do
    @moduledoc """
    `ch:ai_requests`: AI request metadata, stored bodies (their objects first), spend rollups, satisfaction
    estimates and the semantic cache entries of the person.
    """
    use Ket.Compliance.DSR.Store,
      name: "ch:ai_requests",
      tables:
        ~w(ai_requests ai_bodies ai_spend_daily ai_spend_15m ai_satisfaction_estimates ai_semantic_cache),
      objects: [{"ai_bodies", "[request_ref, response_ref]"}]
  end

  defmodule Scripts do
    @moduledoc """
    `ch:script_invocations`: hook invocations of the person, their captured ctx snapshots and their script log
    lines (`script_logs` has no user column: its rows go by `inv_id`, before the invocations that link them).
    """
    use Ket.Compliance.DSR.Store,
      name: "ch:script_invocations",
      tables: ~w(script_invocations),
      objects: [{"script_invocations", "[ctx_ref]"}]

    @logs "script_logs"

    @impl true
    def export(s, sink) do
      with {:ok, n} <- CH.export(name(), [@logs | tables()], s, sink),
           {:ok, files} <- CH.export_objects([{"script_invocations", "[ctx_ref]"}], s, sink),
           do: {:ok, n + files}
    end

    @impl true
    def erase(subjects, opts) do
      with :ok <- CH.delete_objects([{"script_invocations", "[ctx_ref]"}], subjects, opts),
           {:ok, logs} <- CH.delete_linked(@logs, subjects, opts),
           {:ok, n} <- CH.delete(tables(), subjects, opts),
           do: {:ok, logs + n}
    end

    @impl true
    def verify(s, opts) do
      with {:ok, logs} <- CH.count_linked(@logs, s, opts),
           {:ok, n} <- CH.count(tables(), s, opts),
           do: {:ok, logs + n}
    end
  end

  defmodule Flags do
    @moduledoc "`ch:flag_exposures`: flag exposures."
    use Ket.Compliance.DSR.Store, name: "ch:flag_exposures", tables: ~w(flag_exposures)
  end

  defmodule Deliveries do
    @moduledoc "`ch:deliveries`: the message delivery log (05 §2.4); the app-DB rows are `Ket.Messaging`'s."
    use Ket.Compliance.DSR.Store, name: "ch:deliveries", tables: ~w(deliveries)
  end

  defmodule AudienceLists do
    @moduledoc "`ch:audience_list_members`: broadcast audience list members (22 §4.2, #417; identifiers only hashed)."
    use Ket.Compliance.DSR.Store,
      name: "ch:audience_list_members",
      tables: ~w(audience_list_members)
  end

  defmodule BroadcastRecipients do
    @moduledoc "`ch:broadcast_recipients`: broadcast run recipient snapshots (22 §7.1, #418; user ids only)."
    use Ket.Compliance.DSR.Store,
      name: "ch:broadcast_recipients",
      tables: ~w(broadcast_recipients)
  end

  defmodule Policies do
    @moduledoc "`ch:policy_assignments`: behavior policy assignments."
    use Ket.Compliance.DSR.Store, name: "ch:policy_assignments", tables: ~w(policy_assignments)
  end

  defmodule Revenue do
    @moduledoc "`ch:revenue_events`: revenue events (the app-DB customer links are `app:revenue`)."
    use Ket.Compliance.DSR.Store, name: "ch:revenue_events", tables: ~w(revenue_events)
  end

  defmodule Objects do
    @moduledoc "`objects`: every object registered in `object_refs` for the person: the objects, then the refs."
    use Ket.Compliance.DSR.Store,
      name: "objects",
      tables: ~w(object_refs),
      objects: [{"object_refs", "[key]"}]
  end

  defmodule Cohorts do
    @moduledoc """
    `ch:cohorts`: materialized memberships, and the person's ids in the project's static id-list cohorts (app DB
    `cohorts.definition`), which are re-materialized without them.
    """
    use Ket.Compliance.DSR.Store, name: "ch:cohorts", tables: ~w(cohort_members)

    alias Ket.Compliance.ExportSink

    @impl true
    def app_tables, do: ~w(cohorts)

    @impl true
    def export(s, sink) do
      with {:ok, n} <- CH.export(name(), tables(), s, sink) do
        rows = Ket.Cohorts.static_with(project(s.env_id), ids(s))
        :ok = ExportSink.write(sink, "ch:cohorts.static", rows)
        {:ok, n + length(rows)}
      end
    end

    @impl true
    def erase(subjects, opts) do
      with {:ok, n} <- CH.delete(tables(), subjects, opts) do
        {:ok, n + Enum.sum_by(subjects, &Ket.Cohorts.erase_ids(project(&1.env_id), ids(&1)))}
      end
    end

    @impl true
    def verify(s, opts) do
      with {:ok, n} <- CH.count(tables(), s, opts),
           do: {:ok, n + length(Ket.Cohorts.static_with(project(s.env_id), ids(s)))}
    end

    defp ids(s), do: s.app_user_ids ++ s.anonymous_ids ++ s.user_ids

    defp project(env_id), do: Ket.Tenancy.get_environment(env_id).project_id
  end

  defmodule UserKV do
    @moduledoc "`app:user_kv`: the person's User Store keys and per-user shard state (counters, idem replies)."
    @behaviour Ket.Compliance.DSR.Store

    alias Ket.Compliance.ExportSink

    @impl true
    def name, do: "app:user_kv"

    @impl true
    def mode, do: :immediate

    @impl true
    def app_tables, do: ~w(user_kv_entries shard_state)

    @impl true
    def export(s, sink) do
      rows =
        for u <- s.user_ids,
            {:ok, entries} <- [Ket.UserKV.list(s.env_id, u)],
            e <- entries,
            do: Map.put(e, :user_id, u)

      :ok = ExportSink.write(sink, name(), rows)
      {:ok, length(rows)}
    end

    @impl true
    def erase(subjects, _opts) do
      Enum.reduce_while(for(s <- subjects, u <- s.user_ids, do: {s.env_id, u}), {:ok, 0}, fn {env,
                                                                                              u},
                                                                                             {:ok,
                                                                                              n} ->
        case Ket.UserKV.erase(env, u) do
          {:ok, k} -> {:cont, {:ok, n + k}}
          e -> {:halt, e}
        end
      end)
    end

    @impl true
    def verify(s, _opts) do
      {:ok,
       Enum.sum_by(s.user_ids, fn u ->
         case Ket.UserKV.list(s.env_id, u) do
           {:ok, entries} -> length(entries)
           _ -> 0
         end
       end)}
    end

    @impl true
    def restrict(_s, _on), do: :unsupported
  end

  defmodule Computed do
    @moduledoc "`app:computed`: the person's per-user computed values."
    @behaviour Ket.Compliance.DSR.Store

    alias Ket.Compliance.ExportSink

    @impl true
    def name, do: "app:computed"

    @impl true
    def mode, do: :immediate

    @impl true
    def app_tables, do: ~w(computed_values)

    @impl true
    def export(s, sink) do
      rows =
        for u <- s.user_ids,
            v <- Ket.Computed.user_values(s.env_id, u),
            do: Map.put(v, :user_id, u)

      :ok = ExportSink.write(sink, name(), rows)
      {:ok, length(rows)}
    end

    @impl true
    def erase(subjects, _opts),
      do: {:ok, Enum.sum_by(subjects, &Ket.Computed.erase_users(&1.env_id, &1.user_ids))}

    @impl true
    def verify(s, _opts),
      do: {:ok, Enum.sum_by(s.user_ids, &length(Ket.Computed.user_values(s.env_id, &1)))}

    @impl true
    def restrict(_s, _on), do: :unsupported
  end
end
