defmodule Ket.Growth.Offers do
  @moduledoc """
  Offers (05 §11.7): definitions in `offers` and grants in the reserved User Store key `$offer.<key>` =
  `%{"value", "grantedAt", "expiresAt", "source", "offerId", "redeemedAt"?, "orderId"?}` (epoch ms), written only
  through this module (`Ket.UserKV.cas/7` as the system actor; scripts' plain KV writes of `$` keys are refused).

  Definitions: `kind` `percent_off` (a number 0..100), `amount_off_micros` (a whole number ≥ 0), `trial_days` (a
  whole number 1..3650) or `custom` (a JSON object); `constraints` (string keys): `min` / `max` (number kinds),
  `default_ttl_ms` (≤ 3650 days), `max_active_per_user` (as built: at most this many active offers of any key
  for the user, this one included) and `eligible` (a KEX boolean over the flag evaluation context,
  `Ket.Flags.Snapshot.context/3` with the user's User Store and profile filled). `client_visible` lets a public
  key read the grant (`/f/v1/evaluate` with `include: ["offers"]`).

  A grant (`grant/6`) is `granted`, `exists` (an active grant of that key is kept unless `replace`) or
  `ineligible` (the `eligible` expression is false, or `max_active_per_user` is reached). Its TTL is the KV
  entry's (`ttl_ms`, else `default_ttl_ms`), so expiry is applied at read and swept by `Ket.UserKV.Sweeper` (as
  built: no separate offer sweep job). `redeem/4` is a CAS on the entry's version: a second redemption is a
  `conflict`; a redeemed grant stays readable until it expires (an untimed one for 30 days) and is no longer
  active. Events: `$offer_granted`, `$offer_redeemed` (with the grant's `source`, so `stats/2` reports grant to
  redeem conversion per source) and `$offer_revoked`, sent when the user has an app user id.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Actor, Error, Growth, Repo, UserKV}
  alias Ket.Flags.{Expr, KIR, Snapshot}
  alias Ket.Flags.KIR.Eval
  alias Ket.Growth.Offer

  @kinds ~w(percent_off amount_off_micros trial_days custom)
  @key ~r/\A[a-z][a-z0-9_-]{0,63}\z/
  @prefix "$offer."
  @day_ms 86_400_000
  @max_ttl 3650 * @day_ms
  @redeemed_ttl 30 * @day_ms
  @constraint_keys ~w(min max default_ttl_ms max_active_per_user eligible)
  @system %Actor{kind: :system, id: "system"}

  @doc "The offer kinds."
  def kinds, do: @kinds

  # -- definitions

  @doc "A page of `project_id`'s offers, newest first; `archived: true` lists archived ones instead."
  @spec list(String.t(), map()) :: {:ok, {[Offer.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, filters) do
    q = from(o in Offer, where: o.project_id == ^project_id)

    q =
      if filters[:archived] == true,
        do: where(q, [o], not is_nil(o.deleted_at)),
        else: where(q, [o], is_nil(o.deleted_at))

    Repo.Page.query(q, [desc: :id], filters[:limit], filters[:after])
  end

  @doc "One offer of `project_id` by `ofr_` id or key (archived ones too), or not_found."
  @spec get(String.t(), String.t()) :: {:ok, Offer.t()} | {:error, Error.t()}
  def get(project_id, id_or_key) when is_binary(id_or_key) do
    o =
      case Ket.ID.decode(id_or_key, "ofr") do
        {:ok, _} -> Repo.get_by(Offer, id: id_or_key, project_id: project_id)
        _ -> Repo.get_by(Offer, key: id_or_key, project_id: project_id)
      end

    if o, do: {:ok, o}, else: {:error, Error.new(:not_found, "no such offer")}
  end

  def get(_project_id, _), do: {:error, Error.new(:not_found, "no such offer")}

  @doc "Creates an offer: `key`, `name`, `kind`, optional `description`, `constraints`, `client_visible`."
  @spec create(String.t(), map()) :: {:ok, Offer.t()} | {:error, Error.t()}
  def create(project_id, attrs) do
    with :ok <- required(attrs, [:key, :name, :kind]),
         :ok <-
           check(
             Regex.match?(@key, to_string(attrs[:key])),
             "key must match #{inspect(@key.source)}"
           ),
         {:ok, fields} <- fields(attrs, attrs[:kind]),
         :ok <- free_key(project_id, attrs[:key]) do
      %Offer{project_id: project_id}
      |> Ecto.Changeset.change(Map.put(fields, :key, attrs[:key]))
      |> Repo.insert()
    end
  rescue
    # a concurrent create of the same key
    Ecto.ConstraintError -> key_taken()
  end

  @doc "Updates `name`, `description`, `constraints` or `client_visible` (kind and key are fixed). `{:ok, {old, new}}`."
  @spec update(String.t(), String.t(), map()) ::
          {:ok, {Offer.t(), Offer.t()}} | {:error, Error.t()}
  def update(project_id, id, attrs) do
    with {:ok, o} <- get(project_id, id),
         :ok <- check(is_nil(o.deleted_at), "the offer is archived"),
         {:ok, fields} <- fields(Map.drop(attrs, [:key, :kind]), o.kind),
         {:ok, new} <- o |> Ecto.Changeset.change(fields) |> Repo.update(),
         do: {:ok, {o, new}}
  end

  @doc "Archives an offer: no new grants; existing grants stay until they expire or are revoked."
  @spec archive(String.t(), String.t()) :: {:ok, Offer.t()} | {:error, Error.t()}
  def archive(project_id, id) do
    with {:ok, o} <- get(project_id, id) do
      if o.deleted_at,
        do: {:ok, o},
        else: o |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update()
    end
  end

  defp free_key(project_id, key) do
    if Repo.exists?(from(o in Offer, where: o.project_id == ^project_id and o.key == ^key)),
      do: key_taken(),
      else: :ok
  end

  defp key_taken,
    do: {:error, Error.new(:conflict, "an offer with this key exists", %{reason: "key"})}

  defp required(attrs, keys) do
    case Enum.find(keys, &(attrs[&1] in [nil, ""])) do
      nil -> :ok
      k -> invalid("#{k} is required")
    end
  end

  defp fields(attrs, kind) do
    with :ok <- check(kind in @kinds, "kind must be one of #{Enum.join(@kinds, ", ")}"),
         {:ok, c} <- constraints(Map.get(attrs, :constraints), kind) do
      fields =
        attrs
        |> Map.take([:name, :description, :client_visible])
        |> Map.reject(fn {_, v} -> is_nil(v) end)
        |> Map.put(:kind, kind)

      {:ok, if(c, do: Map.put(fields, :constraints, c), else: fields)}
    end
  end

  defp constraints(nil, _kind), do: {:ok, nil}

  defp constraints(c, kind) when is_map(c) do
    c = Map.new(c, fn {k, v} -> {to_string(k), v} end)

    with :ok <- check(Map.keys(c) -- @constraint_keys == [], "unknown constraint"),
         :ok <- range_bounds(c, kind),
         :ok <- opt_int(c["default_ttl_ms"], 1..@max_ttl, "default_ttl_ms"),
         :ok <- opt_int(c["max_active_per_user"], 1..1000, "max_active_per_user"),
         :ok <- eligible(c["eligible"]) do
      {:ok, Map.reject(c, fn {_, v} -> is_nil(v) end)}
    end
  end

  defp constraints(_, _), do: invalid("constraints must be an object")

  defp range_bounds(c, "custom"),
    do: check(is_nil(c["min"]) and is_nil(c["max"]), "custom offers take no min/max")

  defp range_bounds(c, kind) do
    {lo, hi} = bounds(kind)

    ok? = fn v -> is_nil(v) or (is_number(v) and v >= lo and v <= hi) end

    with :ok <- check(ok?.(c["min"]) and ok?.(c["max"]), "min/max must be within #{lo}..#{hi}") do
      check(
        is_nil(c["min"]) or is_nil(c["max"]) or c["min"] <= c["max"],
        "min must not exceed max"
      )
    end
  end

  defp bounds("percent_off"), do: {0, 100}
  defp bounds("amount_off_micros"), do: {0, 1_000_000_000_000_000}
  defp bounds("trial_days"), do: {1, 3650}

  defp opt_int(nil, _range, _name), do: :ok
  defp opt_int(v, range, _name) when is_integer(v), do: if(v in range, do: :ok, else: out(range))
  defp opt_int(_v, range, _name), do: out(range)

  defp out(first..last//_), do: invalid("a constraint is out of range #{first}..#{last}")

  defp eligible(nil), do: :ok

  defp eligible(src) when is_binary(src) do
    case compile(src) do
      {:ok, _} -> :ok
      {:error, m} -> invalid("constraints.eligible: #{m}")
    end
  end

  defp eligible(_), do: invalid("constraints.eligible is a KEX expression")

  # shortcut: compiled per grant; cache the loaded form per offer when grants get hot
  defp compile(src) do
    with {:ok, %{kir: kir, regex: regex}} <- Expr.compile(src),
         {:ok, loaded} <- KIR.load(kir, %{"regex" => regex}) do
      {:ok, loaded}
    else
      {:error, %{message: m}} -> {:error, m}
      {:error, m} when is_binary(m) -> {:error, m}
      _ -> {:error, "does not compile"}
    end
  end

  @doc "An offer's API form."
  def render(%Offer{} = o) do
    %{
      id: o.id,
      project_id: o.project_id,
      key: o.key,
      name: o.name,
      description: o.description,
      kind: o.kind,
      constraints: o.constraints || %{},
      client_visible: o.client_visible,
      archived: not is_nil(o.deleted_at),
      inserted_at: o.inserted_at,
      updated_at: o.updated_at
    }
  end

  # -- grants

  @doc """
  Grants offer `key` of `project_id` (`grant/6`) to a user of `env_id` (`ref`: `Ket.Growth.user/2`) with `value`. Options:
  `ttl_ms`, `replace` (overwrite an active grant), `source` (`api`, `script:scv_…`, `journey:jrn_…`, `member:…`),
  `idem` (a retry with the same key never applies twice), `timeout`. `{:ok, %{status, grant, user_id}}`; `grant` is
  the stored grant (also the kept one for `exists`), nil when `ineligible`.
  """
  @spec grant(String.t(), String.t(), map(), String.t(), term(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def grant(env_id, project_id, ref, key, value, opts \\ []) do
    with {:ok, {usr, app}} <- Growth.user(env_id, ref),
         {:ok, o} <- live_offer(project_id, key),
         :ok <- check_value(o, value),
         {:ok, ttl} <- ttl(opts[:ttl_ms], o),
         {:ok, entries} <- UserKV.list(env_id, usr, @prefix) do
      now = System.system_time(:millisecond)
      current = Enum.find(entries, &(&1.key == @prefix <> key))

      cond do
        current && active?(current.value, now) && opts[:replace] != true ->
          {:ok, result("exists", usr, key, current.value)}

        not eligible?(env_id, o, usr, app, now) or over_max?(o, entries, key, now) ->
          {:ok, result("ineligible", usr, key, nil)}

        true ->
          grant = %{
            "value" => value,
            "grantedAt" => now,
            "expiresAt" => ttl && now + ttl,
            "source" => opts[:source] || "api",
            "offerId" => o.id
          }

          store(env_id, {usr, app}, key, current, grant, ttl, opts)
      end
    end
  end

  defp store(env_id, {usr, app}, key, current, grant, ttl, opts) do
    with {:ok, _} <- write(env_id, usr, key, current, grant, ttl, opts) do
      event(env_id, app, usr, "$offer_granted", key, grant, %{})
      {:ok, result("granted", usr, key, grant)}
    end
  end

  defp result(status, usr, key, grant),
    do: %{status: status, user_id: usr, key: key, grant: grant && wire(key, grant)}

  defp live_offer(project_id, key) do
    case get(project_id, key) do
      {:ok, %Offer{deleted_at: nil} = o} -> {:ok, o}
      {:ok, _} -> {:error, Error.new(:not_found, "the offer is archived")}
      e -> e
    end
  end

  defp write(env_id, usr, key, current, value, ttl, opts) do
    expect = if current, do: current.version, else: nil

    UserKV.cas(
      @system,
      env_id,
      usr,
      @prefix <> key,
      expect,
      value,
      kv_opts(ttl_ms: ttl, idem: opts[:idem] && "offer:" <> opts[:idem], timeout: opts[:timeout])
    )
  end

  # the shard's defaults stand for options the caller left out
  defp kv_opts(kw), do: Keyword.reject(kw, fn {_, v} -> is_nil(v) end)

  defp check_value(%Offer{kind: "custom"}, v) when is_map(v), do: :ok
  defp check_value(%Offer{kind: "custom"}, _), do: invalid("a custom offer's value is an object")

  defp check_value(%Offer{kind: kind, constraints: c}, v) when is_number(v) do
    {lo, hi} = bounds(kind)
    lo = max(lo, c["min"] || lo)
    hi = min(hi, c["max"] || hi)

    cond do
      kind != "percent_off" and not is_integer(v) -> invalid("#{kind} takes a whole number")
      v < lo or v > hi -> invalid("value must be within #{lo}..#{hi}", %{min: lo, max: hi})
      true -> :ok
    end
  end

  defp check_value(_o, _v), do: invalid("value must be a number")

  defp ttl(nil, %Offer{constraints: c}), do: {:ok, c["default_ttl_ms"]}
  defp ttl(t, _o) when is_integer(t) and t > 0 and t <= @max_ttl, do: {:ok, t}
  defp ttl(_t, _o), do: invalid("ttl_ms must be 1..#{@max_ttl}")

  defp eligible?(env_id, %Offer{constraints: %{"eligible" => src}}, usr, app, now)
       when is_binary(src) do
    user = Map.reject(%{"id" => usr, "appId" => app}, fn {_, v} -> is_nil(v) end)
    %{ctx: ctx} = Snapshot.context(env_id, %{"user" => user}, trusted: true)

    with {:ok, loaded} <- compile(src),
         {:ok, true} <- Eval.eval_condition(loaded, ctx, now: now, unit: usr) do
      true
    else
      _ -> false
    end
  end

  defp eligible?(_env_id, _o, _usr, _app, _now), do: true

  defp over_max?(%Offer{constraints: %{"max_active_per_user" => max}}, entries, key, now)
       when is_integer(max) do
    others = Enum.count(entries, &(&1.key != @prefix <> key and active?(&1.value, now)))
    others + 1 > max
  end

  defp over_max?(_o, _entries, _key, _now), do: false

  @doc "Whether a stored grant is active at `now` (not redeemed, not expired)."
  def active?(%{} = g, now),
    do: is_nil(g["redeemedAt"]) and (is_nil(g["expiresAt"]) or g["expiresAt"] > now)

  def active?(_g, _now), do: false

  @doc "Revokes a user's grant of `key` (`{:ok, %{revoked: boolean, user_id}}`)."
  @spec revoke(String.t(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def revoke(env_id, ref, key, opts \\ []) when is_binary(key) do
    with {:ok, {usr, app}} <- Growth.user(env_id, ref),
         {:ok, current} <- UserKV.get(env_id, usr, @prefix <> key) do
      delete(env_id, {usr, app}, key, current, opts)
    end
  end

  defp delete(_env_id, {usr, _app}, key, nil, _opts),
    do: {:ok, %{revoked: false, user_id: usr, key: key}}

  defp delete(env_id, {usr, app}, key, current, opts) do
    kv = kv_opts(timeout: opts[:timeout])

    with {:ok, _} <-
           UserKV.cas(@system, env_id, usr, @prefix <> key, current.version, :delete, kv) do
      event(env_id, app, usr, "$offer_revoked", key, current.value, %{})
      {:ok, %{revoked: true, user_id: usr, key: key}}
    end
  end

  @doc """
  Redeems a user's active grant of `key` (CAS: a concurrent or second redemption is a `conflict` with
  `details.reason` `already_redeemed`, `expired` or `not_granted`). Options: `order_id`, `timeout`.
  `{:ok, %{user_id, key, grant}}`.
  """
  @spec redeem(String.t(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def redeem(env_id, ref, key, opts \\ []) when is_binary(key) do
    now = System.system_time(:millisecond)

    with {:ok, {usr, app}} <- Growth.user(env_id, ref),
         {:ok, current} <- UserKV.get(env_id, usr, @prefix <> key),
         :ok <- redeemable(current, now) do
      g = Map.merge(current.value, %{"redeemedAt" => now, "orderId" => opts[:order_id]})
      exp = current.value["expiresAt"]
      ttl = if exp, do: max(exp - now, 1), else: @redeemed_ttl

      case UserKV.cas(
             @system,
             env_id,
             usr,
             @prefix <> key,
             current.version,
             g,
             kv_opts(ttl_ms: ttl, timeout: opts[:timeout])
           ) do
        {:ok, _} ->
          extra = %{"order_id" => opts[:order_id]}
          event(env_id, app, usr, "$offer_redeemed", key, g, extra)
          {:ok, %{user_id: usr, key: key, grant: wire(key, g)}}

        {:error, %Error{code: :conflict}} ->
          conflict("already_redeemed")

        e ->
          e
      end
    end
  end

  defp redeemable(nil, _now), do: conflict("not_granted")

  defp redeemable(%{value: g}, now) do
    cond do
      not is_map(g) -> conflict("not_granted")
      g["redeemedAt"] -> conflict("already_redeemed")
      g["expiresAt"] && g["expiresAt"] <= now -> conflict("expired")
      true -> :ok
    end
  end

  defp conflict(reason),
    do:
      {:error, Error.new(:conflict, "the offer cannot be redeemed: #{reason}", %{reason: reason})}

  @doc """
  The user's active grants (`{:ok, {usr, [grant]}}`), key order. `client_only: true` keeps the grants of
  client-visible offers; `include_redeemed: true` adds redeemed, unexpired ones.
  """
  @spec active(String.t(), map(), keyword()) :: {:ok, {String.t(), [map()]}} | {:error, Error.t()}
  def active(env_id, ref, opts \\ []) do
    now = System.system_time(:millisecond)

    with {:ok, {usr, _app}} <- Growth.user(env_id, ref),
         {:ok, entries} <- UserKV.list(env_id, usr, @prefix) do
      grants =
        for %{key: @prefix <> key, value: g} <- entries,
            is_map(g),
            active?(g, now) or (opts[:include_redeemed] == true and live?(g, now)),
            do: wire(key, g)

      {:ok, {usr, if(opts[:client_only] == true, do: visible(grants), else: grants)}}
    end
  end

  @doc """
  The `include: ["offers"]` part of `/f/v1/evaluate`: the context user's active grants (client-visible ones only
  unless `client_only: false`), or `[]` when the caller may not read them: an untrusted caller must be verified or
  anonymous-only (an unverified claimed `appId` reads nothing). Opts as `Ket.Flags.Snapshot.context/3`.
  """
  @spec for_request(String.t(), map(), keyword()) :: [map()]
  def for_request(env_id, ctx, opts) do
    %{ctx: full, verified: verified} =
      Snapshot.context(env_id, ctx, Keyword.put(opts, :fill, false))

    usr = get_in(full, ["user", "id"])
    anonymous_only? = get_in(full, ["user", "appId"]) in [nil, ""]

    with true <- is_binary(usr) and (verified or anonymous_only?),
         {:ok, {_, grants}} <-
           active(env_id, %{user_id: usr}, client_only: opts[:client_only] != false) do
      grants
    else
      _ -> []
    end
  end

  defp live?(g, now), do: is_nil(g["expiresAt"]) or g["expiresAt"] > now

  defp visible([]), do: []

  defp visible(grants) do
    ids = for g <- grants, is_binary(g.offer_id), do: g.offer_id

    shown =
      from(o in Offer, where: o.id in ^ids and o.client_visible == true, select: o.id)
      |> Repo.all()
      |> MapSet.new()

    Enum.filter(grants, &MapSet.member?(shown, &1.offer_id))
  end

  @doc "A stored grant's API form."
  def wire(key, g) do
    %{
      key: key,
      offer_id: g["offerId"],
      value: g["value"],
      granted_at: g["grantedAt"],
      expires_at: g["expiresAt"],
      source: g["source"],
      redeemed_at: g["redeemedAt"],
      order_id: g["orderId"]
    }
  end

  @doc """
  Grants and redemptions per offer and source over `[from, to)` (DateTimes) from the `$offer_granted` /
  `$offer_redeemed` events: `[%{offer, source, granted, redeemed, redeem_rate}]`. Opts: `conn`, `database`.
  """
  @spec stats(String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, [map()]} | {:error, Error.t()}
  def stats(env_id, from, to, opts \\ []) do
    # `grant_source`, not `source`: events has a `source` column (#243) that DuckDB's GROUP BY would pick
    db = Keyword.get(opts, :database, Growth.database())
    true = Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, db)

    sql = """
    SELECT toString(properties.offer) AS offer, toString(properties.source) AS grant_source,
           countIf(event = '$offer_granted') AS granted, countIf(event = '$offer_redeemed') AS redeemed
    FROM #{db}.events
    WHERE env_id = {env:UUID} AND event IN ('$offer_granted', '$offer_redeemed')
      AND ts >= fromUnixTimestamp64Milli({from:Int64}) AND ts < fromUnixTimestamp64Milli({to:Int64})
    GROUP BY offer, grant_source
    ORDER BY offer, grant_source
    """

    params = %{
      "env" => Growth.uuid(env_id),
      "from" => DateTime.to_unix(from, :millisecond),
      "to" => DateTime.to_unix(to, :millisecond)
    }

    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} ->
        {:ok,
         for [offer, source, g, r] <- rows do
           %{offer: offer, source: source, granted: g, redeemed: r, redeem_rate: rate(r, g)}
         end}

      {:error, e} ->
        {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  defp rate(_r, 0), do: nil
  defp rate(r, g), do: r / g

  # an event needs the app user id; a grant by usr_ id alone records none
  defp event(_env_id, nil, _usr, _name, _key, _g, _extra), do: :ok

  defp event(env_id, app, _usr, name, key, g, extra) do
    props =
      Map.merge(
        %{
          "offer" => key,
          "offer_id" => g["offerId"],
          "value" => g["value"],
          "source" => g["source"],
          "expires_at" => g["expiresAt"]
        },
        extra
      )

    Repo.after_commit(fn ->
      Growth.emit(env_id, %{"event" => name, "app_user_id" => app, "properties" => props})
    end)
  end

  defp check(true, _), do: :ok
  defp check(false, msg), do: invalid(msg)

  defp invalid(msg, details \\ %{}), do: {:error, Error.new(:invalid_input, msg, details)}
end
