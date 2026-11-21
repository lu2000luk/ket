defmodule Ket.UserKV.State do
  @moduledoc """
  Owner-side operations of the User Store (02 §9.5), run serialized at the user's shard owner through `Ket.Shard.run/3`
  on the key `{env_id, {:kv, user_id}}`. The state keeps `:kv` (`key => {value, version, expires_at_ms | nil, size,
  actor}`) and `:kvv`, the last version handed out: versions are monotonic per user, so they also grow across a delete
  and re-create (the CAS token and the ClickHouse `ReplacingMergeTree` version). Entries past their expiry read as
  absent and are dropped by the next write or by the sweeper.
  """

  @max_keys 1_000
  @max_bytes 1_048_576
  @max_value 16_384

  def get(state, key, now), do: {{:ok, view(key, live(state, key, now))}, state}

  def get_many(state, keys, now) do
    {{:ok, for(k <- keys, e = live(state, k, now), into: %{}, do: {k, view(k, e)})}, state}
  end

  def list(state, prefix, now) do
    entries =
      for {k, e} <- kv(state),
          String.starts_with?(k, prefix),
          live?(e, now),
          do: view(k, e)

    {{:ok, Enum.sort_by(entries, & &1.key)}, state}
  end

  @doc """
  `expect`: `:any`, `nil` (the key must not exist) or the version it must have. `op`: `{:set, value, size}`,
  `{:incr, by}` or `:delete`. Replies `{:ok, %{value, version}}` (`version: nil` when a delete found nothing) or a
  `conflict` error carrying `details.version`, an `invalid_input` error for a limit or a non-number incr.
  """
  def write(state, key, expect, op, ttl_ms, actor, now) do
    kv = state |> kv() |> Map.filter(fn {_, e} -> live?(e, now) end)
    current = Map.get(kv, key)

    with :ok <- check(expect, current),
         {:ok, kv2, reply, bump} <- apply_op(op, kv, key, current, ttl_ms, actor, now, vv(state)),
         :ok <- limits(kv2) do
      {{:ok, reply}, state |> Map.put(:kv, kv2) |> Map.put(:kvv, vv(state) + bump)}
    else
      {:error, error} -> {{:error, error}, state}
    end
  end

  @doc false
  def sync(state), do: {{:ok, :ok}, state}

  @doc "Drops the expired entries (sweeper); returns how many."
  def expire(state, now) do
    kv = Map.filter(kv(state), fn {_, e} -> live?(e, now) end)
    dropped = map_size(kv(state)) - map_size(kv)

    if dropped == 0,
      do: {{:ok, 0}, state},
      else: {{:ok, dropped}, state |> Map.put(:kv, kv) |> Map.put(:kvv, vv(state) + 1)}
  end

  @doc "Empties the live entries and returns them (the source half of `Ket.UserKV.merge/4`)."
  def take(state, now) do
    case state |> kv() |> Map.filter(fn {_, e} -> live?(e, now) end) do
      live when live == %{} -> {{:ok, %{}}, state}
      live -> {{:ok, live}, state |> Map.put(:kv, %{}) |> Map.put(:kvv, vv(state) + 1)}
    end
  end

  @doc "Copies taken entries whose key the user lacks, with new versions, while the per-user limits allow (02 §9.5)."
  def absorb(state, taken, now) do
    kv = state |> kv() |> Map.filter(fn {_, e} -> live?(e, now) end)

    {kv, vv} =
      taken
      |> Enum.sort()
      |> Enum.reduce({kv, vv(state)}, fn {k, {value, _, exp, size, actor}}, {kv, vv} ->
        kv2 = Map.put(kv, k, {value, vv + 1, exp, size, actor})
        if is_map_key(kv, k) or limits(kv2) != :ok, do: {kv, vv}, else: {kv2, vv + 1}
      end)

    {{:ok, :merged}, state |> Map.put(:kv, kv) |> Map.put(:kvv, vv)}
  end

  defp kv(state), do: Map.get(state, :kv, %{})
  defp vv(state), do: Map.get(state, :kvv, 0)

  defp live(state, key, now) do
    e = Map.get(kv(state), key)
    if e && live?(e, now), do: e
  end

  defp live?({_, _, nil, _, _}, _now), do: true
  defp live?({_, _, exp, _, _}, now), do: exp > now

  defp view(_key, nil), do: nil

  defp view(key, {value, version, exp, _, _}) do
    %{
      key: key,
      value: value,
      version: version,
      expires_at: exp && DateTime.from_unix!(exp, :millisecond)
    }
  end

  defp check(:any, _), do: :ok
  defp check(nil, nil), do: :ok
  defp check(v, {_, v, _, _, _}) when is_integer(v), do: :ok

  defp check(_, current) do
    version = if current, do: elem(current, 1)
    {:error, Ket.Error.new(:conflict, "version mismatch", %{version: version})}
  end

  defp apply_op({:set, value, size}, kv, key, _current, ttl, actor, now, vv),
    do: put(kv, key, value, size, expiry(ttl, now), actor, vv)

  defp apply_op({:incr, by}, kv, key, current, ttl, actor, now, vv) do
    case current do
      nil ->
        number(kv, key, 0, by, expiry(ttl, now), actor, vv)

      {n, _, exp, _, _} when is_number(n) ->
        number(kv, key, n, by, (ttl && expiry(ttl, now)) || exp, actor, vv)

      _ ->
        invalid("value is not a number", "not_a_number")
    end
  end

  defp apply_op(:delete, kv, _key, nil, _ttl, _actor, _now, _vv),
    do: {:ok, kv, %{value: nil, version: nil}, 0}

  defp apply_op(:delete, kv, key, _current, _ttl, _actor, _now, vv),
    do: {:ok, Map.delete(kv, key), %{value: nil, version: vv + 1}, 1}

  # the sum must stay a JSON value of at most 16 KiB (02 §9.5); a float overflow raises
  defp number(kv, key, n, by, exp, actor, vv) do
    sum = n + by
    size = size_of(sum)

    if size <= @max_value,
      do: put(kv, key, sum, size, exp, actor, vv),
      else: invalid("value must be JSON of at most #{@max_value} bytes", "invalid_value")
  rescue
    ArithmeticError -> invalid("number out of range", "invalid_value")
  end

  defp invalid(message, reason),
    do: {:error, Ket.Error.new(:invalid_input, message, %{reason: reason})}

  defp put(kv, key, value, size, exp, actor, vv) do
    version = vv + 1

    {:ok, Map.put(kv, key, {value, version, exp, size, actor}), %{value: value, version: version},
     1}
  end

  defp expiry(nil, _now), do: nil
  defp expiry(ttl, now), do: now + ttl

  defp size_of(value), do: value |> Jason.encode!() |> byte_size()

  defp limits(kv) do
    bytes = Enum.reduce(kv, 0, fn {k, {_, _, _, size, _}}, acc -> acc + size + byte_size(k) end)

    cond do
      map_size(kv) > @max_keys ->
        {:error,
         Ket.Error.new(:invalid_input, "more than #{@max_keys} keys per user", %{
           reason: "key_limit"
         })}

      bytes > @max_bytes ->
        {:error,
         Ket.Error.new(:invalid_input, "more than 1 MiB per user", %{reason: "size_limit"})}

      true ->
        :ok
    end
  end
end
