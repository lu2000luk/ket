defmodule Ket.Growth do
  @moduledoc """
  Offers, referrals and tracked links (05 §11.7, §14.1-§14.2, R-28, roadmap #119). The attribution, campaign and
  landing-page reports are `Ket.Query.Attribution` / `Ket.Insights.attribution/3`; the AI Assistant channel is
  `Ket.Query.Channels` (list version 2).

    * `Ket.Growth.Offers`: offer definitions (`offers`, `ofr_`, project level) and grants in the reserved User Store
      namespace `$offer.<key>` (grant, revoke, redeem, the active list), `$offer_granted` / `$offer_redeemed` /
      `$offer_revoked` events and the grant-to-redeem stats.
    * `Ket.Growth.Referrals`: programs (`rfp_`), stable per-user codes (8 Crockford base32 chars), the
      `/r/<code>` redirect with `$referral_click`, and `Ket.Growth.Jobs.ReferralConversions` (every 10 min), which
      turns a referred user's conversion event into `$referral_converted` after the fraud checks and reward caps.
    * `Ket.Growth.Links`: tracked short links (`lnk_`, `/l/<slug>` with UTMs appended, `$link_click`).
    * `Ket.Growth.Redirects`: the redirect and click shared by the edge and the `redirects.resolve` Op (a
      self-hosted redirector), and the env's own redirector base URLs.
    * `Ket.Growth.ClickFilters`: the env's UA/IP allow- and blocklists and presets deciding which visits count.

  As built (#119): this is its own context rather than `Ket.Messaging.{Offers, Referrals, Links}` (05 §17): none of
  it depends on the send pipeline, and journeys reach it through Ops and events.
  """
  use Boundary,
    deps: [
      Ket.Actor,
      Ket.Analytics,
      Ket.Cluster,
      Ket.Compliance,
      Ket.Error,
      Ket.Flags,
      Ket.ID,
      Ket.Ingest,
      Ket.Query,
      Ket.Repo,
      Ket.Tenancy,
      Ket.UserKV
    ],
    exports: [
      ClickFilters,
      DSRStore,
      Link,
      Links,
      Offer,
      Offers,
      Redirects,
      ReferralCode,
      ReferralConversion,
      ReferralProgram,
      Referrals
    ]

  use GenServer

  alias Ket.Error

  @cache :ket_growth_redirects
  @cache_ms 3_600_000
  @topic "growth:redirects"

  @doc false
  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @impl true
  def init(_) do
    :ets.new(@cache, [:set, :public, :named_table, read_concurrency: true])
    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
    {:ok, nil}
  end

  @impl true
  def handle_info({:forget, owner}, st) do
    :ets.match_delete(@cache, {:_, owner, :_, :_})
    {:noreply, st}
  end

  @doc """
  The redirect cache of `/r/<code>` and `/l/<slug>` (per node, an hour): `fun`'s result for `key`, stored with
  `owner` (a program or link id; a `nil` owner, a miss, is not stored) so `forget/1` drops every entry of one owner on every node. Without the table (a
  test without the supervisor) it reads through.
  """
  def cached(key, owner_fn, fun) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@cache, key) do
      [{_, _, hit, at}] when now - at < @cache_ms ->
        hit

      _ ->
        hit = fun.()
        owner = owner_fn.(hit)

        # misses are not cached: public scanners would grow the table, and a later-created code/slug would 404
        if owner, do: :ets.insert(@cache, {key, owner, hit, now})
        hit
    end
  rescue
    ArgumentError -> fun.()
  end

  @doc "Drops the cached redirects of `owner` on every node."
  def forget(owner), do: Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:forget, owner})

  @doc "This context's `Ket.Jobs` contribution: the referral conversion check every 10 minutes."
  def jobs, do: [crontab: [{"*/10 * * * *", Ket.Growth.Jobs.ReferralConversions}]]

  @doc """
  The `usr_` id of a user reference: `%{user_id: "usr_…"}` or `%{app_user_id: "…"}` (atom or string keys), and the
  app user id when the reference names one. `{:ok, {usr, app_user_id | nil}}`.
  """
  @spec user(String.t(), map()) :: {:ok, {String.t(), String.t() | nil}} | {:error, Error.t()}
  def user(env_id, ref) when is_map(ref) do
    app = ref[:app_user_id] || ref["app_user_id"]
    usr = ref[:user_id] || ref["user_id"]

    cond do
      is_binary(app) and app != "" and byte_size(app) <= 256 ->
        {:ok, {Ket.ID.derive_user(env_id, :app_user, app), app}}

      is_binary(usr) and match?({:ok, _}, Ket.ID.decode(usr, "usr")) ->
        {:ok, {usr, nil}}

      true ->
        {:error,
         Error.new(:invalid_input, "a user is required: app_user_id or user_id (usr_...)")}
    end
  end

  def user(_env_id, _ref),
    do:
      {:error, Error.new(:invalid_input, "a user is required: app_user_id or user_id (usr_...)")}

  @doc "The analytics UUID of a Ket id (`env_…`, `usr_…`)."
  @spec uuid(String.t()) :: String.t()
  def uuid(id) do
    {:ok, {_, bin}} = Ket.ID.decode(id)
    Ecto.UUID.load!(bin)
  end

  @doc "The `usr_` id of an analytics user UUID."
  @spec usr(String.t()) :: String.t()
  def usr(uuid), do: Ket.ID.encode("usr", Ecto.UUID.dump!(uuid))

  @doc "The analytics database name (`Ket.Query.Ctx` default)."
  def database, do: Application.get_env(:ket, __MODULE__, [])[:database] || "ket"

  @doc """
  Emits one server event for a user (`Ket.Ingest.append_server/3` on an edge node): `app_user_id` or
  `anonymous_id` names the user (an event needs one; without either nothing is sent). Failures are logged by the
  caller's policy: this returns `:ok` or `{:error, reason}` and never raises.
  """
  @spec emit(String.t(), map(), keyword()) :: :ok | {:error, term()}
  def emit(env_id, %{"event" => _} = ev, opts \\ []) do
    if ev["app_user_id"] in [nil, ""] and ev["anonymous_id"] in [nil, ""] do
      :ok
    else
      ev = Map.reject(ev, fn {_, v} -> is_nil(v) end)
      o = [key_id: "growth", ip: opts[:ip]]
      nodes = Ket.Cluster.members(:edge)

      # the WAL is on edge nodes
      result =
        if nodes == [] or node() in nodes,
          do: Ket.Ingest.append_server(env_id, [ev], o),
          else:
            :erpc.call(Enum.random(nodes), Ket.Ingest, :append_server, [env_id, [ev], o], 15_000)

      case result do
        {:ok, _} -> :ok
        {:error, e} -> {:error, e}
      end
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
