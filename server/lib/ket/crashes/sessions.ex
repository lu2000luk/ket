defmodule Ket.Crashes.Sessions do
  @moduledoc """
  Release-health session items (06 §2.2.1, §2.7.4) to `{:crash_session, columns}` WAL entries (`release_sessions`,
  written by its `Ket.Ingest.Batcher`):

    * `ket.session`: `{sid, status, seq, started, duration_ms, errors, release, client, user?}`;
    * Sentry `session`: `{sid, did, seq, init, started, timestamp, status, errors, duration, attrs.release}`; an `ok`
      update with `errors > 0` counts as `errored`;
    * Sentry `sessions` (server-mode aggregates): `{aggregates: [{started, did?, exited, errored, abnormal,
      crashed}], attrs.release}`: one row per counted session with a deterministic synthetic session id.
      shortcut: at most 1000 rows per envelope (the rest is dropped and counted); a per-row weight column would lift it.

  Pure: `entries/4` never raises on hostile input; a malformed item yields no rows. Status order (`ok < exited <
  errored < abnormal < crashed`) makes `max(status)` the worst. `sid` is a UUID (32 hex or dashed) or any other
  string, hashed into one; a user is derived like crash users (`Ket.ID.derive_user/3`) only when `keep_ids?`.
  """
  alias Ket.Crashes.Normalize

  @statuses %{"ok" => 1, "exited" => 2, "errored" => 3, "abnormal" => 4, "crashed" => 5}
  @buckets [{"exited", 2}, {"errored", 3}, {"abnormal", 4}, {"crashed", 5}]
  @max_rows 1000
  @max_future_ms 3_600_000
  @max_age_ms 365 * 86_400_000
  @retention_days 365
  @zero <<0::128>>

  @doc """
  The WAL entries of the session items among `items` (`%{type, payload}`) for `env_id`; `received_at` epoch ms.
  Returns `{entries, dropped}` and the releases seen (`%{version => ts}`).
  """
  @spec entries(String.t(), [map()], integer(), boolean()) ::
          {[{:crash_session, map()}], non_neg_integer(), map()}
  def entries(env_id, items, received_at, keep_ids?) do
    {rows, dropped, _left} =
      Enum.reduce(items, {[], 0, @max_rows}, fn item, {acc, dropped, left} ->
        {rows, d} = item_rows(env_id, item, received_at, keep_ids?, left)
        {acc ++ rows, dropped + d, left - length(rows)}
      end)

    releases =
      for(%{release: r, ts: ts} <- rows, r != "", reduce: %{}) do
        acc -> Map.update(acc, r, ts, &Enum.min([&1, ts], DateTime))
      end

    {Enum.map(rows, &{:crash_session, &1}), dropped, releases}
  end

  # `left`: the envelope's remaining row budget (one request must not fan out into 100 x 1000 rows)
  defp item_rows(_env_id, _item, _received_at, _keep?, left) when left <= 0, do: {[], 1}

  defp item_rows(env_id, %{type: type, payload: payload}, received_at, keep?, left) do
    case Jason.decode(payload) do
      {:ok, %{} = j} -> rows(type, env_id, j, received_at, keep?, left)
      _ -> {[], 1}
    end
  end

  defp rows("sessions", env_id, j, received_at, keep?, max_rows) do
    release = release(j["attrs"])
    aggs = if is_list(j["aggregates"]), do: j["aggregates"], else: []

    buckets =
      for %{} = a <- Enum.take(aggs, 100),
          ts = time(a["started"], received_at),
          ts != nil,
          {name, status} <- @buckets,
          n = count(a[name]),
          n > 0,
          do: {a, ts, name, status, n}

    # the counts are untrusted: rows are generated within the budget, the rest only counted
    {rows, dropped, _left} =
      Enum.reduce(buckets, {[], 0, max_rows}, fn {a, ts, name, status, n}, {acc, dropped, left} ->
        take = min(n, left)
        user = user(env_id, a["did"], keep?)

        rows =
          for i <- 1..take//1 do
            sid = hash_id([env_id, release, inspect(a["started"]), name, Integer.to_string(i)])
            row(release, ts, sid, user, status, i, 0, 0)
          end

        {acc ++ rows, dropped + n - take, left - take}
      end)

    {rows, dropped}
  end

  defp rows(type, env_id, j, received_at, keep?, _left) when type in ["session", "ket.session"] do
    ts = time(j["timestamp"] || j["started"], received_at)
    sid = session_id(j["sid"])

    if ts && sid do
      errors = count(j["errors"]) |> min(65_535)
      status = status(j["status"], errors)
      seq = seq(j["seq"], ts)
      duration = duration(type, j)
      did = if type == "ket.session", do: ket_user(j["user"]), else: j["did"]
      release = if type == "ket.session", do: short(j["release"]), else: release(j["attrs"])

      {[row(release, ts, sid, user(env_id, did, keep?), status, seq, errors, duration)], 0}
    else
      {[], 1}
    end
  end

  defp rows(_type, _env_id, _j, _received_at, _keep?, _left), do: {[], 0}

  defp row(release, ts, sid, user, status, seq, errors, duration),
    do: %{
      release: release,
      ts: ts,
      session_id: sid,
      client_id: @zero,
      user_id: user,
      status: status,
      seq: seq,
      errors: errors,
      duration_ms: duration,
      retention_days: @retention_days
    }

  defp status(s, errors) do
    case Map.get(@statuses, s, 1) do
      1 when errors > 0 -> 3
      n -> n
    end
  end

  defp seq(n, _ts) when is_integer(n) and n >= 0, do: rem(n, 4_294_967_296)
  defp seq(_, ts), do: rem(DateTime.to_unix(ts, :millisecond), 4_294_967_296)

  defp duration("ket.session", %{"duration_ms" => ms}) when is_integer(ms) and ms >= 0,
    do: min(ms, 4_294_967_295)

  defp duration(_, %{"duration" => s}) when is_number(s) and s >= 0,
    do: min(round(s * 1000), 4_294_967_295)

  defp duration(_, _), do: 0

  defp count(n) when is_integer(n) and n > 0, do: n
  defp count(_), do: 0

  defp release(%{"release" => r}), do: short(r)
  defp release(_), do: ""

  defp short(r) when is_binary(r), do: Normalize.cut(r, 200)
  defp short(_), do: ""

  defp ket_user(%{"app_user_id" => a}) when is_binary(a), do: a
  defp ket_user(%{"anonymous_id" => a}) when is_binary(a), do: {:anonymous, a}
  defp ket_user(_), do: nil

  defp user(_env_id, _did, false), do: @zero
  defp user(_env_id, nil, _keep?), do: @zero

  defp user(env_id, {:anonymous, a}, true), do: derive(env_id, :anonymous, Normalize.cut(a, 200))

  defp user(env_id, did, true) when is_binary(did) and did != "",
    do: derive(env_id, :app_user, Normalize.cut(did, 200))

  defp user(_env_id, _did, _keep?), do: @zero

  defp derive(env_id, kind, id) do
    {:ok, {_, bin}} = env_id |> Ket.ID.derive_user(kind, id) |> Ket.ID.decode()
    bin
  end

  defp session_id(s) when is_binary(s) and s != "" and byte_size(s) <= 200 do
    case {Normalize.event_id(s), Ket.ID.decode(s)} do
      {dashed, _} when is_binary(dashed) ->
        dashed |> String.replace("-", "") |> Base.decode16!(case: :lower)

      {_, {:ok, {_, bin}}} ->
        bin

      _ ->
        hash_id([s])
    end
  end

  defp session_id(_), do: nil

  defp hash_id(parts), do: binary_part(:crypto.hash(:sha256, ["ket:session:v1" | parts]), 0, 16)

  # epoch ms (ket.session), epoch seconds or RFC 3339 (Sentry); future clamped to receipt, older than 365 d dropped
  defp time(t, received_at) do
    case ms(t) do
      nil -> nil
      ms when ms > received_at + @max_future_ms -> DateTime.from_unix!(received_at, :millisecond)
      ms when ms < received_at - @max_age_ms -> nil
      ms -> DateTime.from_unix!(ms, :millisecond)
    end
  end

  defp ms(t) when is_integer(t) and t > 100_000_000_000, do: t
  defp ms(t) when is_number(t) and t >= 0, do: round(t * 1000)
  defp ms(t) when is_binary(t) and byte_size(t) <= 64, do: iso(t)
  defp ms(_), do: nil

  defp iso(t) do
    case DateTime.from_iso8601(t) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end
end
