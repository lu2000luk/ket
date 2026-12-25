defmodule Ket.Peering.Push do
  @moduledoc """
  What a peer pushes here (21 §9.4), on the receiving side: the edge asks `authenticate/4` for a `ket_shr_` key on
  `/i/v1/batch` (`events`) and `/otlp/v1/*` (`traces`, `logs`, `metrics`). The environment is the one the share names
  for that kind, the rate its `push_events_per_s`. The push filter runs on the normalized rows: what it drops is
  counted (`push_filter`), not an error. OTLP items are stored with `source = peer:<name>`.

  Alerts come through the Op `peering.alerts_push`: `alert/2` opens or resolves the incident.
  """
  alias Ket.{AlertRules, Error, Keys}
  alias Ket.Ingest.RateLimit
  alias Ket.Peering.{Filters, Share, Shares}

  @doc "Whether `token` is a share key."
  @spec token?(term()) :: boolean()
  def token?(token), do: is_binary(token) and String.starts_with?(token, "ket_shr_")

  @doc """
  Checks a share key for a push of `kind`: the `auth` of `Ket.Ingest.ingest/1` or `Ket.Otel.export/1`. `instance` is
  the caller's `ket-peer-instance`, which must be the pinned one.
  """
  @spec authenticate(String.t(), String.t(), String.t() | nil, String.t() | nil) ::
          {:ok, map()} | {:error, Error.t()}
  def authenticate(token, kind, ip, instance) do
    with {:ok, actor} <- key(token, ip),
         :ok <- pinned(actor.share, instance),
         {:ok, push} <- target(actor.share, kind) do
      auth = %{
        kind: :sk,
        env_id: push["env_id"],
        org_id: actor.org_id,
        key_id: actor.key_id,
        rate: rate(actor.share)
      }

      filter = Filters.load(kind, push["filter"])

      {:ok,
       if(kind == "events",
         do: Map.put(auth, :keep, &event?(&1, filter, auth.env_id)),
         else: Map.put(auth, :route, &route(&1, kind, filter, actor.share, auth))
       )}
    end
  end

  defp key(token, ip) do
    case Keys.authenticate(token, "sdk", ip) do
      {:ok, %{kind: :peer} = actor} ->
        {:ok, actor}

      _ ->
        {:error,
         Error.new(
           :unauthenticated,
           "invalid, expired or revoked share key, or a share without a push (ket_shares.update)"
         )}
    end
  end

  defp pinned(%{peer_instance_id: nil}, _instance),
    do:
      {:error,
       Error.new(
         :precondition_failed,
         "call GET /api/v1/peering/hello first: the share is pinned to the instance that says hello",
         %{reason: "handshake_required"}
       )}

  defp pinned(%{peer_instance_id: id}, id), do: :ok
  defp pinned(_share, _other), do: {:error, Shares.identity_changed()}

  @doc "The environment and filter `share` gives a push of `kind`."
  @spec target(map(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def target(share, kind) do
    case share.push[kind] do
      %{"env_id" => _} = push ->
        {:ok, push}

      _ ->
        {:error,
         Error.new(
           :forbidden,
           "the share \"#{share.name}\" takes no #{kind}: an admin of the receiving instance adds #{kind} to its push with ket_shares.update",
           %{reason: "push", kind: kind}
         )}
    end
  end

  # a second's worth on top, so a batch after a pause passes
  defp rate(share) do
    n = Share.effective_limits(share)["push_events_per_s"]
    {n, n * 2}
  end

  @doc "The name of the pinned peer."
  @spec name(map()) :: String.t()
  def name(share), do: String.slice(share.peer["name"] || share.peer_instance_id || "ket", 0, 64)

  # --- events -------------------------------------------------------------------------------------------------------

  # `row`: the ingest pipeline's `{event, columns}`. An event that already was in this environment comes back in a
  # chain of peers
  defp event?({ev, cols}, filter, env_id) do
    props = object(elem(ev, 8))
    env_id not in via(props["$peer_via"]) and Filters.passes?(filter, event_vars(ev, props, cols))
  end

  defp via(list) when is_list(list), do: list
  defp via(_), do: []

  defp event_vars(ev, props, cols) do
    {name, ts, anon, app, session, _ctx, consent, uuid, _, _, _, _, _, verified} = ev

    row =
      cols
      |> strings()
      |> Map.merge(%{
        "event" => name,
        "ts" => ts,
        "anonymous_id" => anon || "",
        "app_user_id" => app || "",
        "session_id" => uuid(session),
        "uuid" => uuid(uuid),
        "consent" => consent,
        "identity_verified" => if(verified, do: 1, else: 0),
        "properties" => Filters.dotted(props)
      })

    %{"event" => %{"name" => name}, "props" => Filters.dotted(props), "row" => row}
  end

  defp uuid(<<_::128>> = bin), do: Ecto.UUID.load!(bin)
  defp uuid(v) when is_binary(v), do: v
  defp uuid(_), do: ""

  # --- telemetry ----------------------------------------------------------------------------------------------------

  defp route(result, kind, filter, share, auth) do
    {kept, dropped} = Enum.split_with(result.entries, &Filters.passes?(filter, vars(&1)))

    case RateLimit.check_bucket({:peer_push, share.id, kind}, max(length(kept), 1), auth.rate) do
      :ok ->
        entries = for {k, c} <- kept, do: {k, Map.put(c, :source, "peer:" <> name(share))}
        {:ok, %{result | entries: entries, reasons: refused(result.reasons, length(dropped))}}

      {:error, secs} ->
        {:error,
         Error.new(
           :rate_limited,
           "the share takes at most #{elem(auth.rate, 0)} items a second (its push_events_per_s limit)",
           %{retry_after: secs}
         )}
    end
  end

  defp refused(reasons, 0), do: reasons
  defp refused(reasons, n), do: Map.put(reasons, :push_filter, n)

  defp vars({_kind, c}) do
    attrs = Filters.dotted(object(c.attrs))
    resource = Filters.dotted(object(c.resource_attrs))
    # the columns as the tables hold them, a map where the filter names a key of one
    row = c |> Map.drop([:fwd]) |> strings()
    %{"attrs" => attrs, "resource" => resource, "row" => row}
  end

  defp strings(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp object(%{} = m), do: m

  defp object(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp object(_), do: %{}

  # --- alerts -------------------------------------------------------------------------------------------------------

  @doc """
  An incident of the peer behind `share`: `firing` opens it here (or counts one more), `resolved` closes it, both
  notified through the default routes of the environment. `:filtered` when the push filter leaves it out.
  """
  @spec alert(map(), map()) :: {:ok, atom(), String.t()} | {:error, Error.t()}
  def alert(share, a) do
    with {:ok, push} <- target(share, "alerts") do
      env_id = push["env_id"]
      labels = a[:labels] || %{}

      vars = %{
        "alert" => %{
          "name" => a.title,
          "severity" => a[:severity] || "error",
          "labels" => Filters.dotted(labels)
        }
      }

      if Filters.passes?(Filters.load("alerts", push["filter"]), vars),
        do: incident(share, a, env_id, labels),
        else: {:ok, :filtered, env_id}
    end
  end

  # one more occurrence of an open incident notifies nobody again
  defp opened(%{value: 1.0} = i), do: AlertRules.forward_external(i, :firing)
  defp opened(_incident), do: :ok

  defp incident(share, a, env_id, labels) do
    # not the name: the peer chooses it, and two may choose the same
    key = "peer:#{share.id}:#{a.id}"

    case Ket.Tenancy.get_environment(env_id) do
      nil ->
        {:error,
         Error.new(:not_found, "the environment the share pushes alerts to no longer exists")}

      env when a.status == "resolved" ->
        for i <- AlertRules.close_external(share.org_id, "ket_peer", key),
            do: AlertRules.forward_external(i, :resolved)

        {:ok, :resolved, env.id}

      env ->
        attrs = %{
          source: "ket_peer",
          org_id: share.org_id,
          project_id: env.project_id,
          env_id: env.id,
          dedup_key: key,
          title: a.title,
          severity: a[:severity] || "error",
          summary: a[:summary],
          labels: Map.put(labels, "ket_peer", name(share))
        }

        with {:ok, i} <- AlertRules.open_external(attrs) do
          opened(i)
          {:ok, :firing, env.id}
        end
    end
  end
end
