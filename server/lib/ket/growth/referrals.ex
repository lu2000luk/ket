defmodule Ket.Growth.Referrals do
  @moduledoc """
  Referral programs (05 §14.1).

    * Programs (`referral_programs`, `rfp_`, env level): `key`, `name`, `destination_url` (http/https),
      `conversion_event`, `rules` (`window_days` 1..365, default 30; `max_rewards_per_referrer`, nil = no cap;
      `block_same_device`, default true) and `status` (`active`, `paused`).
    * `code/4`: a stable code per (program, user): 8 Crockford base32 chars from a CSPRNG, retried on collision;
      the share URL is `<KET_PUBLIC_URL>/r/<code>`.
    * `resolve/1` (the `/r/<code>` redirect): the code's program and referrer, cached per node for an hour
      (`Ket.Growth.cached/3`; an update drops it everywhere); the destination is
      `destination_url` with `ket_ref=<code>` added. The redirect emits `$referral_click` (`code`, `program`,
      `referrer`; the visitor is a cookieless daily id).
    * `check_conversions/2` (`Ket.Growth.Jobs.ReferralConversions`): a referred user is one whose events carry
      `ket_ref` (the SDK's `properties.ket_ref`, or `ket_ref=` in the event URL) with a code of the program; their
      first-ever `conversion_event` (an earlier customer never counts) within `window_days` of the first referred
      event is a conversion. A failed fraud check skips the user and holds the cursor (no fail-open). Checks, in order:
      self-referral (the same canonical user, so merged devices count), same device (with `block_same_device`: the
      referrer and the referred user share a `device_id`), the reward cap. Every outcome is one
      `referral_conversions` row (a user converts once per program); a `converted` one emits
      `$referral_converted` (`program`, `code`, `referrer_usr`, `referred_usr`) for the referred user. Rewards are
      the app's: an `events.trigger:$referral_converted` hook or a journey on that event.
  """
  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ket.{Error, Growth, Repo}
  alias Ket.Growth.{ReferralCode, ReferralConversion, ReferralProgram}

  @key ~r/\A[a-z][a-z0-9_-]{0,63}\z/
  @event ~r/\A[^\x00-\x1f]{1,200}\z/
  @alphabet ~c"0123456789ABCDEFGHJKMNPQRSTVWXYZ"
  @code ~r/\A[0-9A-HJKMNP-TV-Z]{8}\z/
  @tries 5
  # events reach the analytics store a little after they happen; each run re-reads an hour back (dedupe by row)
  @lag_ms 120_000
  @overlap_ms 3_600_000
  @rule_keys ~w(window_days max_rewards_per_referrer block_same_device)
  @statuses ~w(active paused)

  # -- programs

  @doc "A page of the env's programs, newest first."
  @spec list(String.t(), map()) ::
          {:ok, {[ReferralProgram.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, filters) do
    from(p in ReferralProgram, where: p.env_id == ^env_id)
    |> Repo.Page.query([desc: :id], filters[:limit], filters[:after])
  end

  @doc "One program of `env_id` by `rfp_` id or key."
  @spec get(String.t(), String.t()) :: {:ok, ReferralProgram.t()} | {:error, Error.t()}
  def get(env_id, id_or_key) when is_binary(id_or_key) do
    p =
      case Ket.ID.decode(id_or_key, "rfp") do
        {:ok, _} -> Repo.get_by(ReferralProgram, id: id_or_key, env_id: env_id)
        _ -> Repo.get_by(ReferralProgram, key: id_or_key, env_id: env_id)
      end

    if p, do: {:ok, p}, else: {:error, Error.new(:not_found, "no such referral program")}
  end

  def get(_env_id, _), do: {:error, Error.new(:not_found, "no such referral program")}

  @doc "Creates a program: `key`, `name`, `destination_url`, `conversion_event`, optional `rules`, `status`."
  @spec create(String.t(), map()) :: {:ok, ReferralProgram.t()} | {:error, Error.t()}
  def create(env_id, attrs) do
    with :ok <- required(attrs, [:key, :destination_url, :conversion_event]),
         :ok <- check(Regex.match?(@key, attrs[:key]), "key must match #{inspect(@key.source)}"),
         {:ok, fields} <- fields(attrs),
         :ok <- free_key(env_id, attrs[:key]) do
      fields = Map.merge(%{name: attrs[:key], rules: %{}, key: attrs[:key]}, fields)

      %ReferralProgram{env_id: env_id}
      |> Ecto.Changeset.change(fields)
      |> Repo.insert()
    end
  rescue
    Ecto.ConstraintError -> key_taken()
  end

  @doc "Updates a program's `name`, `destination_url`, `conversion_event`, `rules` or `status`. `{:ok, {old, new}}`."
  @spec update(String.t(), String.t(), map()) ::
          {:ok, {ReferralProgram.t(), ReferralProgram.t()}} | {:error, Error.t()}
  def update(env_id, id, attrs) do
    with {:ok, p} <- get(env_id, id),
         {:ok, fields} <- fields(Map.delete(attrs, :key)),
         {:ok, new} <- p |> Ecto.Changeset.change(fields) |> Repo.update() do
      Growth.forget(p.id)
      {:ok, {p, new}}
    end
  end

  defp free_key(env_id, key) do
    if Repo.exists?(from(p in ReferralProgram, where: p.env_id == ^env_id and p.key == ^key)),
      do: key_taken(),
      else: :ok
  end

  defp key_taken,
    do:
      {:error, Error.new(:conflict, "a referral program with this key exists", %{reason: "key"})}

  defp fields(attrs) do
    Enum.reduce_while(
      Map.take(attrs, [:name, :destination_url, :conversion_event, :rules, :status]),
      {:ok, %{}},
      fn {k, v}, {:ok, acc} ->
        case field(k, v) do
          {:ok, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
          {:error, _} = e -> {:halt, e}
        end
      end
    )
  end

  defp field(_k, nil), do: invalid("fields cannot be null")

  defp field(:name, v) when is_binary(v) and byte_size(v) in 1..200, do: {:ok, v}

  defp field(:destination_url, v) when is_binary(v) do
    case URI.new(v) do
      {:ok, %URI{scheme: s, host: h}} when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, v}

      _ ->
        invalid("destination_url must be an http(s) URL")
    end
  end

  defp field(:conversion_event, v) when is_binary(v) do
    if Regex.match?(@event, v),
      do: {:ok, v},
      else: invalid("conversion_event is not an event name")
  end

  defp field(:status, v) when v in @statuses, do: {:ok, v}
  defp field(:rules, v) when is_map(v), do: rules(Map.new(v, fn {k, x} -> {to_string(k), x} end))
  defp field(k, _v), do: invalid("invalid #{k}")

  defp rules(r) do
    cond do
      Map.keys(r) -- @rule_keys != [] ->
        invalid("unknown rule")

      not opt_int?(r["window_days"], 1..365) ->
        invalid("window_days must be 1..365")

      not opt_int?(r["max_rewards_per_referrer"], 1..1_000_000) ->
        invalid("bad reward cap")

      r["block_same_device"] not in [nil, true, false] ->
        invalid("block_same_device is a boolean")

      true ->
        {:ok, Map.reject(r, fn {_, v} -> is_nil(v) end)}
    end
  end

  defp opt_int?(nil, _), do: true
  defp opt_int?(v, range), do: is_integer(v) and v in range

  @doc "A program's API form."
  def render(%ReferralProgram{} = p) do
    %{
      id: p.id,
      env_id: p.env_id,
      key: p.key,
      name: p.name,
      destination_url: p.destination_url,
      conversion_event: p.conversion_event,
      rules: Map.merge(%{"window_days" => 30, "block_same_device" => true}, p.rules || %{}),
      status: p.status,
      checked_until: p.checked_until,
      inserted_at: p.inserted_at,
      updated_at: p.updated_at
    }
  end

  # -- codes

  @doc """
  The user's code in a program, created on first use (`ref`: `Ket.Growth.user/2`): `{:ok, %{code, url,
  program, user_id, created}}`.
  """
  @spec code(String.t(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def code(env_id, program, ref) do
    with {:ok, p} <- get(env_id, program),
         {:ok, {usr, app}} <- Growth.user(env_id, ref) do
      case Repo.get_by(ReferralCode, program_id: p.id, user_id: usr) do
        %ReferralCode{} = c -> {:ok, code_out(c, p, false)}
        nil -> insert_code(p, usr, app, @tries)
      end
    end
  end

  defp insert_code(_p, _usr, _app, 0),
    do: {:error, Error.new(:unavailable, "could not allocate a referral code, retry")}

  defp insert_code(p, usr, app, n) do
    row = %ReferralCode{
      code: new_code(),
      env_id: p.env_id,
      program_id: p.id,
      user_id: usr,
      app_user_id: app,
      inserted_at: DateTime.utc_now()
    }

    case Repo.insert(row, on_conflict: :nothing) do
      {:ok, %ReferralCode{}} ->
        # on_conflict :nothing gives no error on a taken code or a concurrent first call: read it back
        case Repo.get_by(ReferralCode, program_id: p.id, user_id: usr) do
          %ReferralCode{} = c -> {:ok, code_out(c, p, c.code == row.code)}
          nil -> insert_code(p, usr, app, n - 1)
        end

      {:error, _} ->
        insert_code(p, usr, app, n - 1)
    end
  end

  @doc "A fresh random code: 8 Crockford base32 characters (40 bits)."
  def new_code do
    for <<i::5 <- :crypto.strong_rand_bytes(5)>>, into: "", do: <<Enum.at(@alphabet, i)>>
  end

  defp code_out(c, p, created?),
    do: %{
      code: c.code,
      url: url("/r/" <> c.code),
      program: p.key,
      program_id: p.id,
      user_id: c.user_id,
      created: created?
    }

  @doc "`<KET_PUBLIC_URL><path>` (the path alone without a public URL)."
  def url(path) do
    case Keyword.get(Application.get_env(:ket, :boot, []), :public_url) do
      base when is_binary(base) and base != "" -> String.trim_trailing(base, "/") <> path
      _ -> path
    end
  end

  # -- the redirect

  @doc """
  The redirect of `/r/<code>`: `{:ok, %{location, env_id, program, program_id, referrer}}` for a code of an
  active program, else `:error`. Cached per node for an hour.
  """
  @spec resolve(String.t()) :: {:ok, map()} | :error
  def resolve(code) when is_binary(code) do
    code = String.upcase(code)

    if Regex.match?(@code, code),
      do: active(Growth.cached({:r, code}, &owner/1, fn -> load(code) end)),
      else: :error
  end

  # a paused program's codes stay cached: resuming it needs no cache drop
  defp active({:ok, %{status: "active"} = hit}), do: {:ok, Map.delete(hit, :status)}
  defp active(_), do: :error

  defp owner({:ok, %{program_id: id}}), do: id
  defp owner(:error), do: nil

  defp load(code) do
    q =
      from(c in ReferralCode,
        join: p in ReferralProgram,
        on: p.id == c.program_id,
        where: c.code == ^code,
        select: {c, p}
      )

    case Repo.one(q) do
      {c, p} ->
        {:ok,
         %{
           location: with_param(p.destination_url, "ket_ref", c.code),
           env_id: c.env_id,
           program: p.key,
           program_id: p.id,
           referrer: c.user_id,
           status: p.status
         }}

      nil ->
        :error
    end
  end

  @doc "Adds query parameter `k=v` to `url` (replacing an existing `k`)."
  def with_param(url, k, v) do
    uri = URI.parse(url)
    query = URI.decode_query(uri.query || "") |> Map.put(k, v) |> URI.encode_query()
    URI.to_string(%{uri | query: query})
  end

  # -- stats

  @doc """
  A program's counts: codes issued, conversions per status, the top referrers by conversions (at most 20) and,
  from the analytics store over `[from, to)`, clicks (`$referral_click`), the visits the click filters dropped
  (`filtered_clicks`, `$referral_click_filtered`) and converted events. Opts: `conn`, `database`; an unreachable
  analytics store leaves `clicks` and `filtered_clicks` nil.
  """
  @spec stats(String.t(), String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def stats(env_id, program, from, to, opts \\ []) do
    with {:ok, p} <- get(env_id, program) do
      codes = Repo.aggregate(from(c in ReferralCode, where: c.program_id == ^p.id), :count)

      by_status =
        from(c in ReferralConversion,
          where: c.program_id == ^p.id,
          group_by: c.status,
          select: {c.status, count()}
        )
        |> Repo.all()
        |> Map.new()

      top =
        from(c in ReferralConversion,
          where: c.program_id == ^p.id and c.status == "converted",
          group_by: c.referrer_user_id,
          select: %{user_id: c.referrer_user_id, conversions: count()},
          order_by: [desc: count(), asc: c.referrer_user_id],
          limit: 20
        )
        |> Repo.all()

      {clicks, filtered} = clicks(env_id, p.key, from, to, opts)

      {:ok,
       %{
         program: p.key,
         program_id: p.id,
         codes: codes,
         clicks: clicks,
         filtered_clicks: filtered,
         conversions: Map.get(by_status, "converted", 0),
         blocked: Map.drop(by_status, ["converted"]),
         conversion_rate: if(codes > 0, do: Map.get(by_status, "converted", 0) / codes),
         top_referrers: top
       }}
    end
  end

  defp clicks(env_id, key, from, to, opts) do
    db = Keyword.get(opts, :database, Growth.database())
    true = Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, db)

    sql = """
    SELECT event, count() FROM #{db}.events
    WHERE env_id = {env:UUID} AND event IN ('$referral_click', '$referral_click_filtered')
      AND toString(properties.program) = {key:String}
      AND ts >= fromUnixTimestamp64Milli({from:Int64}) AND ts < fromUnixTimestamp64Milli({to:Int64})
    GROUP BY event
    """

    params = %{
      "env" => Growth.uuid(env_id),
      "key" => key,
      "from" => DateTime.to_unix(from, :millisecond),
      "to" => DateTime.to_unix(to, :millisecond)
    }

    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} ->
        n = Map.new(rows, fn [e, n] -> {e, n} end)
        {Map.get(n, "$referral_click", 0), Map.get(n, "$referral_click_filtered", 0)}

      _ ->
        {nil, nil}
    end
  end

  # -- conversions

  @doc """
  One pass of the conversion check for `program` up to now: reads the referred users' conversions since the
  program's cursor (an hour of overlap, as events land late), records each outcome once and emits
  `$referral_converted` for the converted ones, then moves the cursor. Opts: `conn`, `database`, `canon_fn`,
  `now` (DateTime), `emit` (default true). `{:ok, [%{referred, status}]}` (the new rows).
  """
  @spec check_conversions(ReferralProgram.t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def check_conversions(%ReferralProgram{} = p, opts \\ []) do
    now = opts[:now] || DateTime.utc_now()
    until = DateTime.to_unix(now, :millisecond) - Keyword.get(opts, :lag_ms, @lag_ms)
    start = DateTime.to_unix(p.checked_until || p.inserted_at, :millisecond) - @overlap_ms
    window = (p.rules["window_days"] || 30) * 86_400_000

    with {:ok, rows} <- referred_conversions(p, start, until, window, opts) do
      {retry, new} =
        rows |> Enum.flat_map(&outcome(p, &1, window, opts)) |> Enum.split_with(&(&1 == :retry))

      # a fraud check that could not run leaves the cursor, so the next run decides those users
      if retry == [] do
        p
        |> Ecto.Changeset.change(checked_until: usec(max(until, start)))
        |> Repo.update()
      end

      {:ok, new}
    end
  end

  # epoch ms as a `utc_datetime_usec`
  defp usec(ms), do: DateTime.from_unix!(ms * 1000, :microsecond)

  defp ctx(opts) do
    db = Keyword.get(opts, :database, Growth.database())
    canon = Keyword.get(opts, :canon_fn) || Ket.Query.canon_fn()

    for x <- [db, canon], do: true = Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, x)

    %{db: db, canon: canon, conn: Keyword.get(opts, :conn, :read)}
  end

  # shortcut: the conversion side reads every conversion_event up to `until` (first-ever check); keep a per-user
  # first-conversion table if conversion events get large
  # [[referred canonical uuid, first-ever conversion ms (in `(start, until]`), app user id, code, first referred ms]]
  defp referred_conversions(p, start, until, window, opts) do
    c = ctx(opts)

    ref =
      "if(toString(properties.ket_ref) != '', toString(properties.ket_ref), extract(url, '[?&]ket_ref=([0-9A-Za-z]{8})'))"

    ts = &"fromUnixTimestamp64Milli({#{&1}:Int64})"

    sql = """
    SELECT toString(c.u), toUnixTimestamp64Milli(min(c.ts)), max(c.app), any(r.code), any(r.rts)
    FROM (
      SELECT #{c.canon}(user_id) AS u, ts, app_user_id AS app FROM #{c.db}.events
      WHERE env_id = {env:UUID} AND event = {ev:String} AND ts <= #{ts.("until")}
    ) AS c
    INNER JOIN (
      SELECT #{c.canon}(user_id) AS u, #{Ket.Analytics.dialect().arg_min("ref", "ts", nil)} AS code,
             toUnixTimestamp64Milli(min(ts)) AS rts
      FROM (
        SELECT user_id, ts, upper(#{ref}) AS ref FROM #{c.db}.events
        WHERE env_id = {env:UUID} AND ts > #{ts.("ref_start")} AND ts <= #{ts.("until")}
      )
      WHERE ref != ''
      GROUP BY u
    ) AS r ON c.u = r.u
    GROUP BY c.u
    HAVING min(c.ts) > #{ts.("start")}
    ORDER BY 2, 1
    """

    params = %{
      "env" => Growth.uuid(p.env_id),
      "ev" => p.conversion_event,
      "start" => start,
      "until" => until,
      "ref_start" => start - window
    }

    case Ket.Analytics.query({sql, params}, conn: c.conn) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  end

  defp outcome(p, [u, cts, app, code, rts], window, opts) do
    referred = Growth.usr(u)

    with %ReferralCode{} = rc <- Repo.get_by(ReferralCode, code: code, program_id: p.id),
         true <- cts >= rts and cts - rts <= window,
         nil <- Repo.get_by(ReferralConversion, program_id: p.id, referred_user_id: referred),
         {:ok, status} <- status(p, rc, referred, opts) do
      row = %ReferralConversion{
        program_id: p.id,
        referred_user_id: referred,
        env_id: p.env_id,
        code: code,
        referrer_user_id: rc.user_id,
        status: status,
        converted_at: usec(cts),
        inserted_at: DateTime.utc_now()
      }

      record(p, rc, row, app, opts)
    else
      :retry -> [:retry]
      _ -> []
    end
  end

  defp record(p, rc, row, app, opts) do
    case Repo.insert(row, on_conflict: :nothing) do
      {:ok, _} ->
        if row.status == "converted" and Keyword.get(opts, :emit, true),
          do:
            converted_event(
              p,
              rc,
              row.referred_user_id,
              app,
              DateTime.to_unix(row.converted_at, :millisecond)
            )

        [%{referred: row.referred_user_id, referrer: rc.user_id, status: row.status}]

      _ ->
        []
    end
  end

  # `{:ok, status}`, or `:retry` when a fraud check failed (never fail open into a reward)
  defp status(p, rc, referred, opts) do
    cap = p.rules["max_rewards_per_referrer"]

    with {:self, {:ok, false}} <- {:self, same_user(rc.user_id, referred, opts)},
         {:device, {:ok, false}} <- {:device, device_check(p, rc.user_id, referred, opts)} do
      if is_integer(cap) and rewards(p, rc.user_id) >= cap,
        do: {:ok, "capped"},
        else: {:ok, "converted"}
    else
      {:self, {:ok, true}} -> {:ok, "self_referral"}
      {:device, {:ok, true}} -> {:ok, "same_device"}
      _ -> :retry
    end
  end

  defp device_check(p, referrer, referred, opts) do
    if p.rules["block_same_device"] == false,
      do: {:ok, false},
      else: same_device(p, referrer, referred, opts)
  end

  defp rewards(p, referrer),
    do:
      Repo.aggregate(
        from(c in ReferralConversion,
          where:
            c.program_id == ^p.id and c.referrer_user_id == ^referrer and c.status == "converted"
        ),
        :count
      )

  # the referrer's canonical id (merged devices of one person are one user)
  defp same_user(referrer, referred, _opts) when referrer == referred, do: {:ok, true}

  defp same_user(referrer, referred, opts) do
    c = ctx(opts)
    sql = "SELECT toString(#{c.canon}({r:UUID})) = {u:String}"

    case Ket.Analytics.query({sql, %{"r" => Growth.uuid(referrer), "u" => Growth.uuid(referred)}},
           conn: c.conn
         ) do
      {:ok, %{rows: [[same]]}} -> {:ok, same in [true, 1]}
      _ -> :error
    end
  end

  # shortcut: scans the env's events of both users; keep a per-user device set if programs get large
  defp same_device(p, referrer, referred, opts) do
    c = ctx(opts)
    zero = "toUUID('00000000-0000-0000-0000-000000000000')"

    sql = """
    SELECT count() FROM #{c.db}.events
    WHERE env_id = {env:UUID} AND #{c.canon}(user_id) = #{c.canon}({r:UUID}) AND device_id != #{zero}
      AND device_id IN (
        SELECT device_id FROM #{c.db}.events
        WHERE env_id = {env:UUID} AND #{c.canon}(user_id) = {u:UUID} AND device_id != #{zero}
      )
    """

    params = %{
      "env" => Growth.uuid(p.env_id),
      "r" => Growth.uuid(referrer),
      "u" => Growth.uuid(referred)
    }

    case Ket.Analytics.query({sql, params}, conn: c.conn) do
      {:ok, %{rows: [[n]]}} -> {:ok, n > 0}
      _ -> :error
    end
  end

  defp converted_event(p, rc, referred, app, cts) do
    ev = %{
      "event" => "$referral_converted",
      "ts" => cts,
      "app_user_id" => if(app in [nil, ""], do: nil, else: app),
      "properties" => %{
        "program" => p.key,
        "code" => rc.code,
        "referrer_usr" => rc.user_id,
        "referrer_app_user_id" => rc.app_user_id,
        "referred_usr" => referred
      }
    }

    case Growth.emit(p.env_id, ev) do
      :ok ->
        :ok

      {:error, e} ->
        Logger.warning("referral #{p.id}: $referral_converted not sent: #{inspect(e)}")
    end
  end

  defp required(attrs, keys) do
    case Enum.find(keys, &(not is_binary(attrs[&1]) or attrs[&1] == "")) do
      nil -> :ok
      k -> invalid("#{k} is required")
    end
  end

  defp check(true, _), do: :ok
  defp check(false, msg), do: invalid(msg)

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end
