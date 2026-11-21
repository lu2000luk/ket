defmodule Ket.Webhooks do
  @moduledoc """
  Outbound webhooks (08 §3.3, OD-84): endpoints, Standard Webhooks signing, durable delivery through Oban (queue
  `webhooks`), the delivery log and auto-disable.

  An endpoint belongs to an org and, when `env_id` is set, to one environment. An environment event (such as
  `computed.updated`) goes to the endpoints of that environment and to the org-level endpoints of its org, when
  they list the event type in `events` (02 §11.3: computed changes reach org-level endpoints).

  Flow: `enqueue/5` inserts one `Ket.Webhooks.Dispatch` job in the caller's transaction, so a committed change
  always has its job (PubSub is not involved). Dispatch writes one `webhook_deliveries` row and one
  `Ket.Webhooks.Deliver` job per subscribed endpoint. Deliver POSTs the stored body through `Ket.Egress`; success is
  a 2xx within 10 s, retries follow `Ket.Webhooks.Deliver.schedule/0` (about 27 h), then the delivery is `failed`. An
  endpoint failing for 5 consecutive days is disabled (`disabled_reason`); updating it with `enabled: true` re-arms it.

  Request headers: `webhook-id` (the `wdl_` delivery id, the same on every retry), `webhook-timestamp` (unix
  seconds of the attempt), `webhook-signature: v1,<base64 HMAC-SHA256(key, "<id>.<timestamp>.<body>")>` where
  `key` is the base64-decoded part of the `whsec_` secret, `user-agent: Ket-Webhooks/1`.

  Egress: loopback, link-local and metadata targets are always refused, private ranges unless
  `KET_WEBHOOKS_ALLOW_PRIVATE_NETWORK=true`; `config :ket, Ket.Webhooks, allow_hosts: [...]` exempts exact hosts.

  Not yet (08 §3.3): secret rotation (two signatures for 24 h), manual replay, delivery-log pruning after 30 days,
  the auto-disable email.

  Incoming webhooks (03 §6.2, §10.1): per-environment `Ket.Webhooks.Incoming` endpoints. The edge
  (`POST /i/v1/hooks/<whk_id>`) finds the endpoint with `incoming_endpoint/1` before it reads the body, then
  `receive_incoming/3` verifies the raw body (`Ket.Webhooks.Verify`) and returns the job args the edge persists
  before its 202. A failed check emits `[:ket, :webhooks, :incoming, :rejected]` (meta `endpoint_id`, `reason`;
  never the body) and is the same 401 as an unknown or disabled endpoint. Rotating a secret keeps the old one valid
  for 24 h.
  """
  use Boundary,
    deps: [Ket.Actor, Ket.Egress, Ket.Error, Ket.ID, Ket.Repo, Ket.Tenancy, Ket.Types.JSON],
    exports: [Delivery, Endpoint, Incoming]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Error, Repo}
  alias Ket.Webhooks.{Deliver, Delivery, Dispatch, Endpoint, Incoming, Verify}

  # the subscribable event catalog; later steps add their types here
  @event_types ~w(computed.updated export.succeeded export.failed)

  @doc "Event types an endpoint can subscribe to."
  @spec event_types() :: [String.t()]
  def event_types, do: @event_types

  @doc "Oban queues run by `Ket.Jobs` on `jobs` nodes."
  def jobs, do: [queues: [webhooks: 20]]

  @type target :: %{org_id: String.t(), env_id: String.t() | nil}

  # --- endpoints -------------------------------------------------------------------------------------------------

  @doc "Creates an endpoint of `target`. `attrs.secret` (optional) must be `whsec_<base64 of 24..64 bytes>`."
  @spec create_endpoint(target(), map()) :: {:ok, Endpoint.t()} | {:error, Error.t()}
  def create_endpoint(target, attrs) do
    with {:ok, secret} <- secret(attrs[:secret]) do
      %Endpoint{org_id: target.org_id, env_id: target.env_id, secret: secret}
      |> Endpoint.changeset(attrs)
      |> Repo.insert()
      |> changeset_result()
    end
  end

  @spec list_endpoints(target()) :: [Endpoint.t()]
  def list_endpoints(target),
    do: Repo.all(from e in owned(target), order_by: [e.inserted_at, e.id])

  @doc "One page of `list_endpoints/1` (`Ket.Repo.Page`): `opts` `limit`, `after`."
  @spec page_endpoints(target(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page_endpoints(target, opts),
    do: Repo.Page.query(owned(target), [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])

  @spec get_endpoint(target(), String.t()) :: {:ok, Endpoint.t()} | {:error, Error.t()}
  def get_endpoint(target, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Endpoint.__schema__(:type, :id), id),
         %Endpoint{} = e <- Repo.one(from e in owned(target), where: e.id == ^id) do
      {:ok, e}
    else
      _ -> {:error, Error.new(:not_found, "webhook endpoint not found")}
    end
  end

  @spec update_endpoint(target(), String.t(), map()) :: {:ok, Endpoint.t()} | {:error, Error.t()}
  def update_endpoint(target, id, attrs) do
    with {:ok, e} <- get_endpoint(target, id),
         do: e |> Endpoint.changeset(attrs) |> Repo.update() |> changeset_result()
  end

  @doc "Soft-deletes the endpoint; its pending deliveries stop."
  @spec delete_endpoint(target(), String.t()) :: {:ok, Endpoint.t()} | {:error, Error.t()}
  def delete_endpoint(target, id) do
    with {:ok, e} <- get_endpoint(target, id) do
      e
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
      |> Repo.update()
      |> changeset_result()
    end
  end

  defp owned(%{org_id: org_id, env_id: nil}),
    do:
      from(e in Endpoint,
        where: e.org_id == ^org_id and is_nil(e.env_id) and is_nil(e.deleted_at)
      )

  defp owned(%{org_id: org_id, env_id: env_id}),
    do:
      from(e in Endpoint,
        where: e.org_id == ^org_id and e.env_id == ^env_id and is_nil(e.deleted_at)
      )

  defp changeset_result({:ok, _} = ok), do: ok
  defp changeset_result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  @doc "A new `whsec_` secret (32 random bytes)."
  @spec generate_secret() :: String.t()
  def generate_secret, do: "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))

  defp secret(nil), do: {:ok, generate_secret()}

  defp secret("whsec_" <> b64 = secret) do
    case Base.decode64(b64) do
      {:ok, key} when byte_size(key) in 24..64 -> {:ok, secret}
      _ -> bad_secret()
    end
  end

  defp secret(_), do: bad_secret()

  defp bad_secret,
    do:
      {:error,
       Error.new(:invalid_input, "secret must be whsec_<base64 of 24..64 bytes>", %{
         reason: "invalid_secret"
       })}

  @doc "The `webhook-signature` value for a delivery (Standard Webhooks `v1`)."
  @spec sign(String.t(), String.t(), integer(), binary()) :: String.t()
  def sign("whsec_" <> b64, id, timestamp, body) do
    mac = :crypto.mac(:hmac, :sha256, Base.decode64!(b64), "#{id}.#{timestamp}.#{body}")
    "v1," <> Base.encode64(mac)
  end

  # --- events and deliveries -------------------------------------------------------------------------------------

  @doc """
  Queues event `type` of environment `env_id` with `data.object` = `object`. Call it inside the transaction of the
  change, so the job commits or rolls back with it. `coalesce: key` sends at most one event per key and second,
  carrying the latest `object` (02 §11.3).
  """
  @spec enqueue(String.t(), String.t(), Actor.t(), map(), keyword()) :: :ok
  def enqueue(type, env_id, %Actor{} = actor, object, opts \\ []) when type in @event_types do
    args = %{
      type: type,
      env_id: env_id,
      actor: actor_map(actor),
      object: object,
      event_id: Ecto.UUID.generate(),
      created_at: DateTime.utc_now(),
      coalesce: opts[:coalesce]
    }

    job =
      if opts[:coalesce],
        do:
          Dispatch.new(args,
            schedule_in: 1,
            unique: [period: :infinity, keys: [:coalesce], states: :scheduled],
            replace: [scheduled: [:args]]
          ),
        else: Dispatch.new(args)

    {:ok, _} = Oban.insert(job)
    :ok
  end

  @doc false
  # the live, enabled endpoints that receive `type` from environment `env_id` of `org_id`
  def subscribed(org_id, env_id, type) do
    from(e in Endpoint,
      where:
        e.org_id == ^org_id and e.enabled and is_nil(e.deleted_at) and
          (e.env_id == ^env_id or is_nil(e.env_id))
    )
    |> Repo.all()
    |> Enum.filter(&(type in &1.events))
  end

  @doc false
  # one delivery row and its Deliver job; nothing when this event already has a delivery to the endpoint
  def create_delivery(%Endpoint{} = e, event_id, type, envelope) do
    id = Ket.ID.generate("wdl")
    now = DateTime.utc_now()

    row = %{
      id: id,
      endpoint_id: e.id,
      event_id: event_id,
      type: type,
      body: Jason.encode!(Map.put(envelope, :id, id)),
      status: :pending,
      attempts: 0,
      inserted_at: now,
      updated_at: now
    }

    case Repo.insert_all(Delivery, [row],
           on_conflict: :nothing,
           conflict_target: [:endpoint_id, :event_id]
         ) do
      {1, _} ->
        {:ok, _} = Oban.insert(Deliver.new(%{delivery_id: id}))
        {:ok, id}

      {0, _} ->
        {:ok, nil}
    end
  end

  @doc "Queues a `webhook.test` delivery to the endpoint, sent like any other delivery."
  @spec send_test(target(), String.t(), Actor.t()) :: {:ok, Delivery.t()} | {:error, Error.t()}
  def send_test(target, id, %Actor{} = actor) do
    with {:ok, e} <- get_endpoint(target, id) do
      data = %{object: %{endpoint_id: e.id}}
      envelope = envelope("webhook.test", DateTime.utc_now(), ids(e), actor_map(actor), data)
      {:ok, did} = create_delivery(e, Ecto.UUID.generate(), "webhook.test", envelope)
      {:ok, Repo.get!(Delivery, did)}
    end
  end

  defp ids(%Endpoint{org_id: org_id, env_id: nil}),
    do: %{org_id: org_id, project_id: nil, env_id: nil}

  defp ids(%Endpoint{org_id: org_id, env_id: env_id}) do
    env = Ket.Tenancy.get_environment(env_id)
    %{org_id: org_id, project_id: env && env.project_id, env_id: env_id}
  end

  defp actor_map(actor), do: %{kind: to_string(actor.kind), id: actor.id}

  @doc false
  # the 08 §3.3 body envelope without `id` (that is per delivery)
  def envelope(type, created_at, ids, actor, data),
    do:
      Map.merge(ids, %{
        type: type,
        api_version: "v1",
        created_at: created_at,
        actor: actor,
        data: data
      })

  @doc "A page of an endpoint's deliveries, newest first (`Ket.Repo.Page`): `opts` `limit`, `after`."
  @spec list_deliveries(target(), String.t(), keyword()) ::
          {:ok, Repo.Page.page()} | {:error, Error.t()}
  def list_deliveries(target, endpoint_id, opts \\ []) do
    with {:ok, e} <- get_endpoint(target, endpoint_id) do
      Repo.Page.query(
        from(d in Delivery, where: d.endpoint_id == ^e.id),
        [desc: :inserted_at, desc: :id],
        opts[:limit],
        opts[:after]
      )
    end
  end

  # --- incoming endpoints ----------------------------------------------------------------------------------------

  # shortcut: bodies above this are refused (413) until Ket.Storage exists; then they go there by reference (03 §10.1)
  @inline_body 49_152
  @rotation_s 86_400

  @doc """
  Creates an incoming endpoint of environment `target.env_id`: `name` (the `webhooks.receive:<name>` key), `scheme`
  and `secret` (`standard_webhooks`: `whsec_<base64 of 24..64 bytes>`, generated when absent; `stripe`: required,
  the endpoint's signing secret from Stripe; `github` / `hmac`: 16..512 chars, generated when absent; `none`: no
  secret).
  """
  @spec create_incoming(target(), map()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def create_incoming(target, attrs) do
    cs =
      Incoming.changeset(%Incoming{org_id: target.org_id, env_id: target.env_id}, attrs, :create)

    with {:ok, secret} <- incoming_secret(Ecto.Changeset.get_field(cs, :scheme), attrs[:secret]) do
      cs |> Ecto.Changeset.put_change(:secret, secret) |> Repo.insert() |> changeset_result()
    end
  end

  @spec list_incoming(target()) :: [Incoming.t()]
  def list_incoming(target),
    do: Repo.all(from e in live_incoming(target), order_by: [e.inserted_at, e.id])

  @doc "One page of `list_incoming/1` (`Ket.Repo.Page`): `opts` `limit`, `after`."
  @spec page_incoming(target(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page_incoming(target, opts),
    do:
      Repo.Page.query(
        live_incoming(target),
        [asc: :inserted_at, asc: :id],
        opts[:limit],
        opts[:after]
      )

  @spec get_incoming(target(), String.t()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def get_incoming(target, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Incoming.__schema__(:type, :id), id),
         %Incoming{} = e <- Repo.one(from e in live_incoming(target), where: e.id == ^id) do
      {:ok, e}
    else
      _ -> {:error, Error.new(:not_found, "incoming webhook not found")}
    end
  end

  @doc "Updates name, description, enabled or signature_header; a new `secret` rotates (the old one stays valid 24 h)."
  @spec update_incoming(target(), String.t(), map()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def update_incoming(target, id, attrs) do
    with {:ok, e} <- get_incoming(target, id),
         {:ok, cs} <- rotate(Incoming.changeset(e, attrs, :update), e, attrs[:secret]),
         do: cs |> Repo.update() |> changeset_result()
  end

  @doc "Soft-deletes the endpoint: its URL answers 401 from then on."
  @spec delete_incoming(target(), String.t()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def delete_incoming(target, id) do
    with {:ok, e} <- get_incoming(target, id) do
      e
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now())
      |> Repo.update()
      |> changeset_result()
    end
  end

  @doc "The URL third parties POST to: `KET_PUBLIC_URL` + `/i/v1/hooks/<id>` (the path alone without it)."
  @spec incoming_url(Incoming.t()) :: String.t()
  def incoming_url(%Incoming{id: id}) do
    base = Keyword.get(Application.get_env(:ket, :boot, []), :public_url) || ""
    String.trim_trailing(base, "/") <> "/i/v1/hooks/" <> id
  end

  @doc "The live, enabled endpoint `id` for the edge; unknown, disabled or deleted is the 401 of a bad signature."
  @spec incoming_endpoint(term()) :: {:ok, Incoming.t()} | {:error, Error.t()}
  def incoming_endpoint(id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Incoming.__schema__(:type, :id), id),
         %Incoming{} = e <-
           Repo.one(from e in Incoming, where: e.id == ^id and e.enabled and is_nil(e.deleted_at)) do
      {:ok, e}
    else
      _ -> rejected(nil, :unknown_endpoint)
    end
  end

  @doc """
  Verifies one request to `e` over the raw `body` (`req_headers` as Plug gives them) and returns the args of its
  `webhooks.receive` job: `%{whk, env, name, verified, received_at, headers, body_b64, dedupe}`, with the seconds
  during which deliveries with the same `dedupe` key collapse into one job (`nil`: no dedupe, scheme `none`).
  Nothing is kept on failure.
  """
  @spec receive_incoming(Incoming.t(), [{String.t(), String.t()}], binary()) ::
          {:ok, map(), pos_integer() | nil} | {:error, Error.t()}
  def receive_incoming(%Incoming{} = e, req_headers, body) do
    headers =
      Enum.reduce(req_headers, %{}, fn {k, v}, acc ->
        Map.update(acc, k, v, &(&1 <> ", " <> v))
      end)

    case Verify.check(e, headers, body, System.os_time(:second)) do
      {:ok, replay} -> accept(e, headers, body, replay)
      {:error, reason} -> rejected(e, reason)
    end
  end

  defp accept(e, headers, body, replay) do
    cond do
      byte_size(body) > @inline_body ->
        {:error,
         Error.new(:payload_too_large, "incoming webhook bodies are limited to 48 KiB", %{
           max_bytes: @inline_body
         })}

      not String.valid?(body) ->
        {:error, Error.new(:invalid_input, "the body must be UTF-8 text")}

      true ->
        dedupe = replay && Base.encode16(:crypto.hash(:sha256, [e.id, 0, replay]), case: :lower)

        args = %{
          whk: e.id,
          env: e.env_id,
          name: e.name,
          verified: Verify.label(e.scheme),
          received_at: System.os_time(:millisecond),
          headers: headers,
          body_b64: Base.encode64(body),
          dedupe: dedupe
        }

        {:ok, args, dedupe && Verify.replay_period(e.scheme)}
    end
  end

  defp rejected(e, reason) do
    :telemetry.execute([:ket, :webhooks, :incoming, :rejected], %{count: 1}, %{
      endpoint_id: e && e.id,
      env_id: e && e.env_id,
      reason: reason
    })

    {:error, Error.new(:unauthenticated, "webhook verification failed")}
  end

  defp live_incoming(%{env_id: env_id}),
    do: from(e in Incoming, where: e.env_id == ^env_id and is_nil(e.deleted_at))

  defp rotate(cs, _e, nil), do: {:ok, cs}

  defp rotate(cs, e, new) do
    with {:ok, secret} <- incoming_secret(e.scheme, new) do
      until = DateTime.add(DateTime.utc_now(), @rotation_s)

      {:ok,
       Ecto.Changeset.change(cs,
         secret: secret,
         previous_secret: e.secret,
         previous_expires_at: until
       )}
    end
  end

  defp incoming_secret(:none, nil), do: {:ok, nil}
  defp incoming_secret(:none, _), do: bad_incoming_secret("scheme none takes no secret")
  defp incoming_secret(:standard_webhooks, s), do: secret(s)

  defp incoming_secret(:stripe, nil),
    do: bad_incoming_secret("stripe needs the endpoint's signing secret (whsec_...) from Stripe")

  defp incoming_secret(_scheme, nil), do: {:ok, generate_secret()}
  defp incoming_secret(_scheme, s) when is_binary(s) and byte_size(s) in 16..512, do: {:ok, s}
  defp incoming_secret(_scheme, _), do: bad_incoming_secret("secret must be 16..512 characters")

  defp bad_incoming_secret(message),
    do: {:error, Error.new(:invalid_input, message, %{reason: "invalid_secret"})}
end
