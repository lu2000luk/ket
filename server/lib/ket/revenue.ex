defmodule Ket.Revenue do
  @moduledoc """
  Revenue analytics (01 §1 "Revenue analytics", 02 §7.8): subscription and purchase events imported from Stripe,
  the App Store and Google Play into one ClickHouse table (`revenue_events`), and the subscription metrics over it
  (`Ket.Revenue.Query`: MRR / ARR and their movements, subscriptions, trials, churn, ARPA / ARPU / ARPPU, LTV,
  revenue per cohort, refunds), the way subscription-analytics products (ChartMogul, Baremetrics, RevenueCat)
  define them.

  Flow: a source (`Ket.Revenue.Source`, `rev_` id, per environment) is the webhook URL `POST /i/v1/hooks/<rev_id>`
  (the incoming-webhook route, `KetWeb.Edge.Hooks`: size limit, rate limit, in-flight slot). `receive/3` verifies the
  raw body there (Stripe: `Ket.Webhooks.Verify` scheme `stripe`, the 24 h rotation of the signing secret included;
  App Store: the JWS x5c chain to Apple's root; Play: Google's OIDC token) and returns the args of one
  `Ket.Revenue.Jobs.Import` job the edge persists before its 202; a failed check is the 401 of a bad signature
  (telemetry `[:ket, :revenue, :rejected]`, meta `source_id`, `reason`; never the body). The job normalizes the
  delivery and writes it through the WAL (`Ket.Revenue.Record`), where the `revenue_events` batcher picks it up.

  Users: an event names a Ket app user when the provider carries one (Stripe `metadata.ket_user_id` or Checkout
  `client_reference_id`, App Store `appAccountToken`, Play `obfuscatedExternalAccountId`), or through an explicit
  mapping (`map_customer/4`, Op `revenue_customers.map`). Rows of a customer seen before its user was known carry
  a stand-in id that an identity merge folds into the user.

  Reporting currency and FX: `Ket.Revenue.Settings` per environment (Op `revenue_settings.update`).

  Stripe backfill: `start_backfill/2` (needs the source's `api_key`), `Ket.Revenue.Jobs.Backfill`.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Compliance,
      Ket.Egress,
      Ket.Error,
      Ket.ID,
      Ket.Ingest,
      Ket.Insights,
      Ket.Query,
      Ket.Repo,
      Ket.Types.JSON,
      Ket.Users,
      Ket.Webhooks
    ],
    exports: [Customer, Money, Query, Settings, Source]

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Revenue.{AppStore, Customer, Play, Record, Settings, Source, Stripe, Subscription}
  alias Ket.Revenue.Jobs.{Backfill, Import}
  alias Ket.Webhooks.Verify

  @rotation_s 86_400
  @max_body 524_288

  @type target :: %{org_id: String.t(), env_id: String.t()}

  @doc "Oban queues run by `Ket.Jobs` on `jobs` nodes."
  def jobs, do: [queues: [revenue: 5]]

  # ---- sources --------------------------------------------------------------------------------------------------

  @doc """
  Creates a source of `target.env_id`: `provider`, `name`, `config` (`Ket.Revenue.Source`), Stripe's `secret`
  (the endpoint's `whsec_` signing secret, required) and optional `api_key`; Play's `credentials`.
  """
  @spec create_source(target(), map()) :: {:ok, Source.t()} | {:error, Error.t()}
  def create_source(target, attrs) do
    attrs = attrs |> Map.put_new(:config, %{}) |> json_config()
    cs = Source.changeset(%Source{org_id: target.org_id, env_id: target.env_id}, attrs, :create)

    with {:ok, secret} <- secret(Ecto.Changeset.get_field(cs, :provider), attrs[:secret]) do
      cs |> Ecto.Changeset.put_change(:secret, secret) |> Repo.insert() |> result()
    end
  end

  @spec list_sources(target()) :: [Source.t()]
  def list_sources(target), do: Repo.all(from s in live(target), order_by: [s.inserted_at, s.id])

  @spec get_source(target(), term()) :: {:ok, Source.t()} | {:error, Error.t()}
  def get_source(target, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Source.__schema__(:type, :id), id),
         %Source{} = s <- Repo.one(from s in live(target), where: s.id == ^id) do
      {:ok, s}
    else
      _ -> {:error, Error.new(:not_found, "revenue source not found")}
    end
  end

  @doc "Updates name, description, enabled, config, api_key, credentials; a new Stripe `secret` rotates (24 h overlap)."
  @spec update_source(target(), term(), map()) :: {:ok, Source.t()} | {:error, Error.t()}
  def update_source(target, id, attrs) do
    with {:ok, s} <- get_source(target, id),
         {:ok, cs} <- rotate(Source.changeset(s, json_config(attrs), :update), s, attrs[:secret]),
         do: cs |> Repo.update() |> result()
  end

  @doc "Soft-deletes the source: its URL answers 401 and its queued deliveries are dropped; imported rows stay."
  @spec delete_source(target(), term()) :: {:ok, Source.t()} | {:error, Error.t()}
  def delete_source(target, id) do
    with {:ok, s} <- get_source(target, id),
         do:
           s |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update() |> result()
  end

  @doc "The URL the provider posts to: `KET_PUBLIC_URL` + `/i/v1/hooks/<rev_id>` (the path alone without it)."
  @spec url(Source.t()) :: String.t()
  def url(%Source{id: id}) do
    base = Keyword.get(Application.get_env(:ket, :boot, []), :public_url) || ""
    String.trim_trailing(base, "/") <> "/i/v1/hooks/" <> id
  end

  @doc false
  # a live, enabled source by id, or nil (jobs)
  def live_source(id) when is_binary(id),
    do: Repo.one(from s in Source, where: s.id == ^id and s.enabled and is_nil(s.deleted_at))

  def live_source(_), do: nil

  defp live(%{env_id: env_id}),
    do: from(s in Source, where: s.env_id == ^env_id and is_nil(s.deleted_at))

  defp secret(:stripe, "whsec_" <> rest = s) when byte_size(rest) in 8..200, do: {:ok, s}

  defp secret(:stripe, _),
    do: bad_secret("stripe needs the endpoint's signing secret (whsec_...) from Stripe")

  defp secret(_provider, nil), do: {:ok, nil}
  defp secret(_provider, _), do: bad_secret("only Stripe sources take a secret")

  defp bad_secret(msg), do: {:error, Error.new(:invalid_input, msg, %{reason: "invalid_secret"})}

  defp rotate(cs, _s, nil), do: {:ok, cs}

  defp rotate(cs, s, new) do
    with {:ok, secret} <- secret(s.provider, new) do
      until = DateTime.add(DateTime.utc_now(), @rotation_s)

      {:ok,
       Ecto.Changeset.change(cs,
         secret: secret,
         previous_secret: s.secret,
         previous_expires_at: until
       )}
    end
  end

  # string keys, whatever the caller passed (config is stored and validated as JSON)
  defp json_config(%{config: %{} = c} = attrs),
    do: %{attrs | config: c |> Jason.encode!() |> Jason.decode!()}

  defp json_config(attrs), do: attrs

  defp result({:ok, _} = ok), do: ok
  defp result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  # ---- edge -----------------------------------------------------------------------------------------------------

  @doc "The live, enabled source `id` for the edge; anything else is the 401 of a bad signature."
  @spec hook_source(term()) :: {:ok, Source.t()} | {:error, Error.t()}
  def hook_source(id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(Source.__schema__(:type, :id), id),
         %Source{} = s <- live_source(id) do
      {:ok, s}
    else
      _ -> rejected(nil, :unknown_source)
    end
  end

  @doc """
  Verifies one delivery to `src` over the raw `body` and returns the args of its import job (`enqueue/1`), or
  `:ignore` (a notification of the other App Store environment: acknowledged, not imported).
  """
  @spec receive(Source.t(), [{String.t(), String.t()}], binary()) ::
          {:ok, map()} | :ignore | {:error, Error.t()}
  def receive(%Source{} = src, req_headers, body) do
    headers =
      Enum.reduce(req_headers, %{}, fn {k, v}, acc ->
        Map.update(acc, k, v, &(&1 <> ", " <> v))
      end)

    if byte_size(body) > @max_body do
      {:error,
       Error.new(:payload_too_large, "revenue webhook bodies are limited to 512 KiB", %{
         max_bytes: @max_body
       })}
    else
      case verify(src, headers, body) do
        {:ok, payload, delivery} ->
          {:ok,
           %{
             source: src.id,
             provider: Atom.to_string(src.provider),
             payload: payload,
             delivery: delivery
           }}

        :ignore ->
          :ignore

        {:error, %Error{}} = error ->
          error

        {:error, reason} ->
          rejected(src, reason)
      end
    end
  end

  defp verify(%{provider: :stripe} = src, headers, body) do
    with {:ok, _replay} <-
           Verify.check(Map.put(src, :scheme, :stripe), headers, body, System.os_time(:second)) do
      case Jason.decode(body) do
        {:ok, %{} = evt} -> {:ok, evt, Stripe.delivery_id(evt)}
        _ -> {:error, Error.new(:invalid_input, "the body must be a JSON object")}
      end
    end
  end

  defp verify(%{provider: :app_store} = src, _headers, body) do
    case AppStore.verify(src, body) do
      {:ok, :ignore} -> :ignore
      {:ok, p} -> {:ok, p, AppStore.delivery_id(p)}
      error -> error
    end
  end

  defp verify(%{provider: :play} = src, headers, body) do
    with {:ok, p} <- Play.verify(src, headers, body), do: {:ok, p, Play.delivery_id(p)}
  end

  @doc "Inserts the import job of `receive/3`'s args."
  @spec enqueue(map()) :: {:ok, Oban.Job.t()} | {:error, term()}
  defdelegate enqueue(args), to: Import

  defp rejected(src, reason) do
    :telemetry.execute([:ket, :revenue, :rejected], %{count: 1}, %{
      source_id: src && src.id,
      env_id: src && src.env_id,
      reason: reason
    })

    {:error, Error.new(:unauthenticated, "webhook verification failed")}
  end

  # ---- settings -------------------------------------------------------------------------------------------------

  @doc "The env's settings (defaults: USD, no FX overrides)."
  @spec settings(String.t()) :: Settings.t()
  def settings(env_id), do: Repo.get_by(Settings, env_id: env_id) || %Settings{env_id: env_id}

  @doc "Sets `reporting_currency` and/or `fx_rates` (replaced as a whole)."
  @spec update_settings(target(), map()) :: {:ok, Settings.t()} | {:error, Error.t()}
  def update_settings(target, attrs) do
    target.env_id
    |> settings()
    |> Settings.changeset(attrs)
    |> Repo.insert_or_update()
    |> result()
  end

  # ---- customers and subscription state -------------------------------------------------------------------------

  @doc """
  Maps `customer_id` of source `source_id` to app user `app_user_id` (origin `explicit`, never replaced by an
  automatic link). Earlier rows of the customer follow through an identity merge; a customer already merged into
  another user stays there (02 §8.2 identify rule) and only new rows take the new user.
  """
  @spec map_customer(target(), term(), String.t(), String.t()) ::
          {:ok, Customer.t()} | {:error, Error.t()}
  def map_customer(target, source_id, customer_id, app_user_id) do
    with {:ok, src} <- get_source(target, source_id) do
      case Record.map_customer(src, customer_id, app_user_id) do
        :ok ->
          {:ok, Repo.get_by!(Customer, source_id: src.id, customer_id: customer_id)}

        {:error, _} ->
          {:error, Error.new(:unavailable, "the event log is unavailable", %{retry_after: 5})}
      end
    end
  end

  @doc "The source's customer links, newest first (at most `limit`, capped at 1000)."
  @spec list_customers(target(), term(), pos_integer()) ::
          {:ok, [Customer.t()]} | {:error, Error.t()}
  def list_customers(target, source_id, limit \\ 100) do
    with {:ok, src} <- get_source(target, source_id) do
      {:ok,
       Repo.all(
         from c in Customer,
           where: c.source_id == ^src.id,
           order_by: [desc: c.updated_at, desc: c.id],
           limit: ^min(limit, 1000)
       )}
    end
  end

  @doc false
  def subscription_state(_src, nil), do: nil
  def subscription_state(src, key), do: Repo.get_by(Subscription, source_id: src.id, key: key)

  # ---- backfill -------------------------------------------------------------------------------------------------

  @doc "Starts the Stripe backfill of a source with an `api_key`; `conflict` while one runs."
  @spec start_backfill(target(), term()) :: {:ok, Source.t()} | {:error, Error.t()}
  def start_backfill(target, id) do
    with {:ok, s} <- get_source(target, id),
         :ok <- backfillable(s),
         {:ok, s} <-
           s
           |> Ecto.Changeset.change(
             backfill_status: "running",
             backfill_error: nil,
             backfill_finished_at: nil
           )
           |> Repo.update()
           |> result(),
         {:ok, _} <- Oban.insert(Backfill.new(%{source: s.id})) do
      {:ok, s}
    end
  end

  defp backfillable(%{provider: :stripe, api_key: key, backfill_status: st} = s)
       when is_binary(key) do
    if st == "running" and backfill_job?(s.id),
      do: {:error, Error.new(:conflict, "a backfill of this source is running")},
      else: :ok
  end

  defp backfillable(%{provider: :stripe}),
    do: {:error, Error.new(:invalid_input, "the backfill needs the source's api_key")}

  defp backfillable(_),
    do: {:error, Error.new(:invalid_input, "only Stripe sources have a backfill")}

  # a `running` backfill whose job is gone (discarded after a crash, cancelled) no longer blocks a new one
  defp backfill_job?(id) do
    worker = inspect(Backfill)

    from(j in Oban.Job,
      where: j.worker == ^worker and j.state in ~w(available scheduled executing retryable),
      select: j.args
    )
    |> Repo.all()
    |> Enum.any?(&(&1["source"] == id))
  end

  @doc false
  def backfill_finished(nil, _reason), do: :ok

  def backfill_finished(src, reason) do
    fields =
      if reason,
        do: [backfill_status: "failed", backfill_error: error_text(reason)],
        else: [backfill_status: "done", backfill_error: nil]

    src
    |> Ecto.Changeset.change([backfill_finished_at: DateTime.utc_now()] ++ fields)
    |> Repo.update!()

    :ok
  end

  defp error_text({:status, n}), do: "HTTP #{n}"
  defp error_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_text(_), do: "request failed"

  # ---- metrics --------------------------------------------------------------------------------------------------

  @doc "Runs a metric query (`Ket.Revenue.Query.run/2`)."
  @spec query(map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  defdelegate query(params, opts), to: Ket.Revenue.Query, as: :run
end
