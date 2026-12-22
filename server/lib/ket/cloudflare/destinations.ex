defmodule Ket.Cloudflare.Destinations do
  @moduledoc """
  The Cloudflare OTLP destinations of an environment (28 §6): each has its own `ket_sk_` key bound to it
  (`Ket.Keys.authenticate_bound/2`), so a leaked key can write that one signal into that one env and nothing else.

  `create/3` makes one destination per signal and returns each key's token once; `rotate_key/4` issues a new token
  with a grace for the old one; `delete/2` revokes every key of the destination at once. `fetch/1` is the edge's
  read: cached per node for 10 s, dropped on every node by a change, and kept while the app DB is away.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Cloudflare
  alias Ket.Cloudflare.{Delivery, Destination, Observability, State}
  alias Ket.{Error, Keys, Repo, Tenancy}
  alias Ket.Ingest.EnvConfig
  alias Ket.Integrations.Integration
  alias Ket.Otel.Settings
  alias Ket.Repo.Page

  @ttl_ms 10_000
  @signals [:traces, :logs]

  @doc "The signals a Cloudflare destination can carry."
  def signals, do: @signals

  # --- reading ------------------------------------------------------------------------------------------------------

  @doc "The destinations of `env_id`, oldest first, paged by `limit` / `after`; `signal` and `integration_id` filter."
  @spec list(String.t(), keyword()) ::
          {:ok, {[Destination.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, opts \\ []) do
    q = from(d in Destination, where: d.env_id == ^env_id)
    q = if s = opts[:signal], do: from(d in q, where: d.signal == ^s), else: q
    q = if i = opts[:integration_id], do: from(d in q, where: d.integration_id == ^i), else: q
    Page.query(q, [asc: :inserted_at, asc: :id], opts[:limit], opts[:after])
  end

  @doc "The destinations of install `integration_id` in every env, oldest first, at most 200."
  @spec of_install(String.t()) :: [Destination.t()]
  def of_install(integration_id),
    do:
      Repo.all(
        from(d in Destination,
          where: d.integration_id == ^integration_id,
          limit: 200,
          order_by: [asc: d.inserted_at, asc: d.id]
        )
      )

  @doc "The newest destination of each signal in `env_id`, traces first (what the guide shows)."
  @spec newest(String.t()) :: [Destination.t()]
  def newest(env_id) do
    Enum.flat_map(@signals, fn signal ->
      Repo.all(
        from(d in Destination,
          where: d.env_id == ^env_id and d.signal == ^signal,
          order_by: [desc: d.inserted_at, desc: d.id],
          limit: 1
        )
      )
    end)
  end

  @doc "Destination `id` of `env_id`."
  @spec get(String.t(), String.t()) :: {:ok, Destination.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, id} <- Ecto.Type.cast(Destination.__schema__(:type, :id), id),
         %Destination{} = d <- Repo.get_by(Destination, id: id, env_id: env_id) do
      {:ok, d}
    else
      _ ->
        {:error,
         Error.new(
           :not_found,
           "There is no Cloudflare destination #{inspect(String.slice(id, 0, 64))} in this environment. " <>
             "cloudflare_destinations.list shows its destinations."
         )}
    end
  end

  @doc "Destination `id` for a delivery: `{:ok, nil}` when it is gone, `unavailable` when it was never loaded and the DB is away."
  @spec fetch(String.t()) :: {:ok, Destination.t() | nil} | {:error, Error.t()}
  def fetch(id) do
    now = System.monotonic_time(:millisecond)

    case State.lookup({:dest, id}) do
      {_, d, expires} when expires > now -> {:ok, d}
      {_, d, _} -> load(id, now, {:ok, d})
      nil -> load(id, now, :none)
    end
  end

  defp load(id, now, stale) do
    row =
      Repo.one(
        from(d in Destination,
          left_join: i in Integration,
          on: i.id == d.integration_id and is_nil(i.deleted_at),
          where: d.id == ^id,
          select: {d, i.config}
        )
      )

    d = with {d, config} <- row, do: %{d | account_id: d.account_id || account(config)}
    State.put({{:dest, id}, d, now + @ttl_ms})
    {:ok, d}
  rescue
    _ ->
      with :none <- stale,
           do:
             {:error,
              Error.new(:unavailable, "Ket cannot read this destination right now. Try again.", %{
                retry_after: 5
              })}
  end

  # known only when the install uses exactly one account
  defp account(%{"account_ids" => [id]}), do: id
  defp account(_config), do: nil

  @doc "Marks the first request that reached Ket (an empty preflight counts, 28 §5.1)."
  @spec verified(Destination.t()) :: :ok
  def verified(%Destination{verified_at: nil, id: id}) do
    {n, _} =
      Repo.update_all(
        from(d in Destination, where: d.id == ^id and is_nil(d.verified_at)),
        set: [verified_at: DateTime.utc_now()]
      )

    if n > 0, do: State.changed(id), else: :ok
  rescue
    # the delivery is stored; the next one marks it
    _ -> :ok
  end

  def verified(_d), do: :ok

  # --- writing ------------------------------------------------------------------------------------------------------

  @doc """
  Creates a destination and its bound key per signal in `target`'s env. `attrs`: `signals` (default both), `name`
  (the base: `<name>-traces`, `<name>-logs`; default `ket-<env slug>`, made unique in the org), `integration_id`,
  `sample_ratio`, `items_per_min`, `service_map`, `silence_after_s`, `created_by` (a member id); for one Ket then
  makes at Cloudflare (`Ket.Cloudflare.Remote`) also `mode`, `account_id` and `taken`, the names in use there.
  `{:ok, [{destination, token}]}`: each token is shown once.
  """
  @spec create(map(), map()) ::
          {:ok, [{Destination.t(), String.t()}]} | {:error, Error.t() | Ecto.Changeset.t()}
  def create(target, attrs) do
    signals = attrs[:signals] || @signals

    Repo.transact_write(fn ->
      with :ok <- room(target.env_id, length(signals)) do
        base = attrs[:name] || default_base(target, signals, attrs[:taken] || [])
        insert_all(signals, base, target, attrs, [])
      end
    end)
  end

  defp insert_all([], _base, _target, _attrs, acc), do: {:ok, Enum.reverse(acc)}

  defp insert_all([signal | rest], base, target, attrs, acc) do
    with {:ok, made} <- insert(signal, "#{base}-#{signal}", target, attrs),
         do: insert_all(rest, base, target, attrs, [made | acc])
  end

  @doc "One destination with the exact `name` (a destination that exists at Cloudflare already) and its key."
  @spec create_named(map(), atom(), String.t(), map()) ::
          {:ok, {Destination.t(), String.t()}} | {:error, Error.t() | Ecto.Changeset.t()}
  def create_named(target, signal, name, attrs) do
    Repo.transact_write(fn ->
      with :ok <- room(target.env_id, 1), do: insert(signal, name, target, attrs)
    end)
  end

  defp insert(signal, name, target, attrs) do
    d = %Destination{
      id: Ket.ID.generate("cfd"),
      env_id: target.env_id,
      integration_id: attrs[:integration_id],
      signal: signal,
      mode: attrs[:mode] || :paste,
      account_id: attrs[:account_id],
      created_by: attrs[:created_by]
    }

    fields =
      attrs
      |> Map.take([:sample_ratio, :items_per_min, :service_map, :silence_after_s])
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      |> Map.put(:name, name)

    cs = Destination.changeset(d, fields)

    with %{valid?: true} <- cs,
         {:ok, token, key} <- issue(d.id, name, target, attrs[:created_by], nil),
         {:ok, d} <- Repo.insert(Ecto.Changeset.change(cs, key_id: key.id)) do
      {:ok, {d, token}}
    else
      %Ecto.Changeset{} = cs -> {:error, %{cs | action: :insert}}
      {:error, :not_live} -> {:error, Error.new(:not_found, "the environment is deleted")}
      {:error, _} = e -> e
    end
  end

  @doc "One more key for `d`, in the family of its current one, which stays as it is: `{:ok, token, key}`."
  @spec next_key(Destination.t(), map(), String.t() | nil) ::
          {:ok, String.t(), Keys.Key.t()} | {:error, term()}
  def next_key(%Destination{} = d, target, created_by) do
    old = Keys.get(target.org_id, d.key_id)

    case issue(d.id, d.name, target, created_by, old && (old.family_id || old.id)) do
      {:error, :not_live} -> {:error, Error.new(:not_found, "the environment is deleted")}
      result -> result
    end
  end

  @doc "Ends the key a rotation at Cloudflare replaced, once data arrived with the new one (28 §6.3)."
  @spec settled(Destination.t()) :: :ok
  def settled(%Destination{previous_key_id: old} = d) do
    Repo.update_all(from(x in Destination, where: x.id == ^d.id and x.previous_key_id == ^old),
      set: [previous_key_id: nil]
    )

    Keys.revoke(old)
    State.changed(d.id)
  rescue
    # the delivery is stored; the key ends with its grace, or on the next one
    _ -> :ok
  end

  defp issue(id, name, target, created_by, family_id) do
    Keys.issue(%{
      kind: :sk,
      org_id: target.org_id,
      env_id: target.env_id,
      name: "Cloudflare: #{name}",
      surfaces: ["sdk"],
      binding: %{"kind" => "cloudflare_destination", "id" => id},
      created_by: created_by,
      family_id: family_id
    })
  end

  defp room(env_id, more) do
    max = Cloudflare.setting(:cloudflare_max_destinations)
    n = Repo.aggregate(from(d in Destination, where: d.env_id == ^env_id), :count)

    if n + more <= max,
      do: :ok,
      else:
        {:error,
         Error.new(
           :conflict,
           "This environment has #{n} of at most #{max} Cloudflare destinations. Delete one, or raise " <>
             "KET_CLOUDFLARE_MAX_DESTINATIONS.",
           %{reason: "max_destinations", limit: max}
         )}
  end

  @doc """
  The default base name: `ket-<env slug>`. Destination names are unique per Cloudflare account, so when another env
  of the org has it, the project's slug comes in, then a number.
  """
  @spec default_base(map(), [atom()], [String.t()]) :: String.t()
  def default_base(target, signals, taken \\ []) do
    env = Tenancy.get_environment(target.env_id)
    project = Tenancy.get_project(target.project_id)
    long = slug("ket-#{project.slug}-#{env.slug}")

    taken = target.org_id |> of_org() |> MapSet.new(& &1.name) |> MapSet.union(MapSet.new(taken))

    [slug("ket-#{env.slug}"), long]
    |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{long}-#{&1}"))
    |> Enum.find(fn base -> not Enum.any?(signals, &("#{base}-#{&1}" in taken)) end)
  end

  @doc "Every destination of the org, in all its environments."
  @spec of_org(String.t()) :: [Destination.t()]
  def of_org(org_id) do
    Repo.all(
      from(d in Destination,
        join: e in "environments",
        on: e.id == d.env_id,
        join: p in "projects",
        on: p.id == e.project_id,
        where: p.org_id == type(^org_id, ^Integration.__schema__(:type, :org_id))
      )
    )
  end

  # room for "-NNN-traces" within Cloudflare's 64 characters
  defp slug(s) do
    s
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.slice(0, 50)
    |> String.trim("-")
  end

  @doc """
  Changes `sample_ratio`, `items_per_min`, `silence_after_s` (nil = the instance default) or `service_map`:
  `{:ok, destination, changes}`.
  """
  @spec update(Destination.t(), map()) ::
          {:ok, Destination.t(), map()} | {:error, Ecto.Changeset.t()}
  def update(%Destination{} = d, attrs) do
    fields = [:sample_ratio, :items_per_min, :service_map, :silence_after_s]
    cs = Destination.changeset(d, Map.take(attrs, fields))

    with {:ok, new} <- Repo.update(cs) do
      State.changed(d.id)
      {:ok, new, Map.new(cs.changes, fn {k, v} -> {k, [Map.get(d, k), v]} end)}
    end
  end

  @doc """
  A new key for `d`: the old token works `grace_s` more seconds. A key that was revoked or has expired is replaced
  at once. `{:ok, destination, token}`.
  """
  @spec rotate_key(Destination.t(), map(), non_neg_integer(), String.t() | nil) ::
          {:ok, Destination.t(), String.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def rotate_key(%Destination{} = d, target, grace_s, created_by) do
    Repo.transact_write(fn ->
      old = Keys.get(target.org_id, d.key_id)

      issued =
        if live?(old),
          do: Keys.rotate(old, grace_s, created_by),
          else: issue(d.id, d.name, target, created_by, old && (old.family_id || old.id))

      with {:ok, token, key} <- issued,
           {:ok, new} <- Repo.update(Ecto.Changeset.change(d, key_id: key.id)) do
        {:ok, {new, token}}
      else
        {:error, :not_live} -> {:error, Error.new(:not_found, "the environment is deleted")}
        error -> error
      end
    end)
    |> case do
      {:ok, {new, token}} ->
        State.changed(d.id)
        {:ok, new, token}

      error ->
        error
    end
  end

  @doc "Deletes `d` and revokes its keys on every node, those in their grace included: Cloudflare gets 401 from then on."
  @spec delete(Destination.t(), map()) :: :ok | {:error, term()}
  def delete(%Destination{} = d, target) do
    Repo.transact_write(fn ->
      old = Keys.get(target.org_id, d.key_id)
      Repo.delete!(d)
      if old, do: old |> Keys.family_ids() |> Enum.each(&Keys.revoke/1)
      {:ok, :deleted}
    end)
    |> case do
      {:ok, _} -> State.changed(d.id)
      error -> error
    end
  end

  # --- views --------------------------------------------------------------------------------------------------------

  @doc "The key rows of `destinations` by id (for `view/2`)."
  @spec keys([Destination.t()]) :: %{String.t() => Keys.Key.t()}
  def keys(destinations) do
    ids = Enum.map(destinations, & &1.key_id)
    Repo.all(from(k in Keys.Key, where: k.id in ^ids)) |> Map.new(&{&1.id, &1})
  end

  @doc "What the Ops show of `destinations`."
  @spec views([Destination.t()]) :: [map()]
  def views(destinations) do
    keys = keys(destinations)
    health = Delivery.of(destinations)
    Enum.map(destinations, &view(&1, keys[&1.key_id], health[&1.id]))
  end

  @doc "`views/1` of one destination."
  @spec view(Destination.t()) :: map()
  def view(%Destination{} = d), do: hd(views([d]))

  defp view(d, key, health) do
    %{
      id: d.id,
      env_id: d.env_id,
      name: d.name,
      signal: to_string(d.signal),
      mode: to_string(d.mode),
      integration_id: d.integration_id,
      cloudflare_ref: d.cloudflare_ref,
      account_id: d.account_id,
      endpoint: endpoint(d.signal),
      key_id: d.key_id,
      key_prefix: key && key.display_prefix,
      key_live: live?(key),
      sample_ratio: d.sample_ratio,
      items_per_min: d.items_per_min || Cloudflare.setting(:cloudflare_items_per_min),
      items_per_min_default: is_nil(d.items_per_min),
      service_map: d.service_map,
      verified_at: d.verified_at,
      last_delivery_at: d.last_delivery_at,
      last_error: d.last_error,
      last_error_at: d.last_error_at,
      silence_after_s: Delivery.silence_after(d),
      silence_after_s_default: is_nil(d.silence_after_s),
      delivery: health,
      cloudflare: Delivery.cloudflare(d),
      counters: Map.take(d, [:requests, :items, :bytes, :rejected, :deduped, :sampled, :limited]),
      created_by: d.created_by,
      created_at: d.inserted_at,
      updated_at: d.updated_at
    }
  end

  @doc "Whether a key row still authenticates."
  @spec live?(Keys.Key.t() | nil) :: boolean()
  def live?(nil), do: false

  def live?(key),
    do:
      is_nil(key.revoked_at) and
        (is_nil(key.expires_at) or DateTime.compare(key.expires_at, DateTime.utc_now()) == :gt)

  @doc "The URL to enter at Cloudflare for `signal` (`KET_PUBLIC_URL`; a placeholder host without one)."
  @spec endpoint(atom()) :: String.t()
  def endpoint(signal), do: public_url() <> "/otlp/v1/#{signal}"

  @doc "Ket's public address without a trailing slash; a placeholder host while `KET_PUBLIC_URL` is not set."
  @spec public_url() :: String.t()
  def public_url do
    (Application.get_env(:ket, :boot, [])[:public_url] || "https://<ket-host>")
    |> String.trim_trailing("/")
  end

  # --- guide --------------------------------------------------------------------------------------------------------

  @dashboard "https://dash.cloudflare.com/?to=/:account/observability/destinations"
  @doc_url "https://developers.cloudflare.com/workers/observability/exporting-opentelemetry-data/"
  @pricing_url "https://developers.cloudflare.com/observability/pricing/"

  @doc """
  What to enter at Cloudflare and in the workers' Wrangler config (28 §8.2). `rows` are the destinations to use (one
  per signal); without any, the values `create/2` would give. `opts`: `persist` (default false), `head_sampling_rate`
  (default 1), `invocation_logs` (default true).
  """
  @spec guide(map(), [Destination.t()], keyword()) :: map()
  def guide(target, rows, opts \\ []) do
    base = if rows == [], do: default_base(target, @signals)
    keys = keys(rows)

    cards =
      if rows == [],
        do: Enum.map(@signals, &card("#{base}-#{&1}", &1, nil, nil)),
        else: Enum.map(rows, &card(&1.name, &1.signal, &1, keys[&1.key_id]))

    block = block(cards, opts)

    %{
      destinations: cards,
      wrangler_toml: Observability.toml(block),
      wrangler_jsonc: Observability.jsonc(block),
      dashboard_url: @dashboard,
      token_url: token_url(),
      docs_url: @doc_url,
      pricing_url: @pricing_url,
      notes: notes(target, rows, keys, opts)
    }
  end

  defp card(name, signal, d, key) do
    %{
      id: d && d.id,
      name: name,
      type: signal |> to_string() |> String.capitalize(),
      signal: to_string(signal),
      endpoint: endpoint(signal),
      header_name: "Authorization",
      header_value: "Bearer #{(key && key.display_prefix) || "ket_sk_"}…",
      verified_at: d && d.verified_at
    }
  end

  # only the signals of the cards: a snippet, not the whole block
  defp block(cards, opts) do
    for c <- cards, into: %{"enabled" => true} do
      section = %{
        "enabled" => true,
        "destinations" => [c.name],
        "head_sampling_rate" => opts[:head_sampling_rate] || 1,
        "persist" => persist?(opts)
      }

      invocation? = opts[:invocation_logs] != false

      {c.signal,
       if(c.signal == "logs", do: Map.put(section, "invocation_logs", invocation?), else: section)}
    end
  end

  defp persist?(opts), do: opts[:persist] == true

  defp notes(target, rows, keys, opts) do
    [
      rows == [] &&
        "Create the destinations first (cloudflare_destinations.create): the names here are the ones it will use, " <>
          "and it returns each key once.",
      public_note(),
      otel_off?(target.env_id) &&
        "The OTLP receiver is off for this environment, so Ket will refuse Cloudflare's data. Turn it on with " <>
          "otel_settings.update.",
      for(d <- rows, not live?(keys[d.key_id]), do: d.name)
      |> then(fn dead ->
        dead != [] &&
          "The key of #{Enum.join(dead, ", ")} is revoked: issue a new one with cloudflare_destinations.rotate_key " <>
            "and enter it at Cloudflare."
      end),
      persist?(opts) &&
        "With persist on, Cloudflare stores the data too and it counts toward your Cloudflare plan's " <>
          "observability allowance.",
      "Deploy the worker after the change. The first data can take several minutes to arrive."
    ]
    |> Enum.filter(&is_binary/1)
  end

  @doc "Why Cloudflare cannot reach Ket (a private or plain-http address never gets anything), or nil."
  @spec public_note() :: String.t() | nil
  def public_note do
    case URI.parse(Application.get_env(:ket, :boot, [])[:public_url] || "") do
      %{scheme: "https", host: h} when h not in [nil, "", "localhost"] ->
        nil

      _ ->
        "Cloudflare must reach Ket from the internet over https with a public certificate. Set KET_PUBLIC_URL to " <>
          "that address."
    end
  end

  @doc "Whether the OTLP receiver is off for `env_id`."
  @spec otel_off?(String.t()) :: boolean()
  def otel_off?(env_id) do
    case EnvConfig.fetch(env_id) do
      {:ok, cfg} -> Settings.effective(cfg.otel)["enabled"] == false
      _ -> false
    end
  end

  # https://developers.cloudflare.com/fundamentals/api/how-to/account-owned-token-template/ : Workers
  # Observability has no documented template key, so the admin adds that one by hand
  @template [
    %{"key" => "workers_scripts", "type" => "edit"},
    %{"key" => "account_analytics", "type" => "read"},
    %{"key" => "account_logs", "type" => "edit"},
    %{"key" => "logs", "type" => "edit"}
  ]

  @doc "Cloudflare's API token page with the permissions Ket uses filled in (all but Workers Observability)."
  @spec token_url() :: String.t()
  def token_url,
    do:
      "https://dash.cloudflare.com/profile/api-tokens?" <>
        URI.encode_query(
          permissionGroupKeys: Jason.encode!(@template),
          accountId: "*",
          zoneId: "all",
          name: "Ket"
        )
end
