defmodule Ket.Ingest.JSON do
  @moduledoc """
  JSON batch (02 §5.2) to the normalized logical event (02 §2.1, §6.4): the 13-tuple `Ket.Wire.decode/1` produces (`Ket.Ingest` appends `identity_verified`),

      {name, ts_ms, anon, app_user, session_uuid, context_idx, consent, uuid,
       properties_json, set_json, set_once_json, unset, groups}

  The batch context and the event context are merged under the event's properties (event keys win), so
  `context_idx` is always `nil` here. Per-event problems are results, never a batch failure (02 §2.2):
  `{:ok, tuple}`, `{:error, code}` (a rejected event) or `:skip` (no distinct id, as on the KPK path).
  """
  import Bitwise

  @max_str 65_536
  @max_keys 512
  @max_depth 8
  @max_key_bytes 200
  @max_event_bytes 262_144
  # no consent state: what the KPK encoder writes for an event that carries none (vectors 0003, 0013)
  @default_consent 0

  @type slot :: {:ok, tuple()} | {:error, atom()} | :skip

  @doc """
  Normalizes `events` (a list of maps) under `batch_id` (16 bytes or `nil`) and the batch `context`; an event without
  `ts` gets `default_ts` (the batch `sent_at`), else the receive time.
  Returns the slots in input order (the index is the uuid derivation index) and the warning codes.
  """
  @spec events([term()], binary() | nil, map(), integer() | nil) :: {[slot()], [atom()]}
  def events(events, batch_id, context, default_ts \\ nil) do
    events
    |> Enum.with_index()
    |> Enum.map_reduce([], fn {e, i}, ws ->
      {slot, w} = event(e, i, batch_id, context, default_ts)
      {slot, w ++ ws}
    end)
  end

  @doc "Derived event uuid (02 §4.9): stable across retries, unique within a batch."
  @spec derive_uuid(<<_::128>>, non_neg_integer(), non_neg_integer()) :: <<_::128>>
  def derive_uuid(<<_::48, b6, b7, b8, b::binary-7>>, t, i) do
    <<n::56>> = b
    <<t::48, 0x70 ||| (b6 &&& 0x0F), b7, 0x80 ||| (b8 &&& 0x3F), bxor(n, i)::56>>
  end

  @doc "A raw or `ses_`/`dev_` prefixed UUID as 16 bytes."
  @spec uuid(term(), String.t() | nil) :: {:ok, <<_::128>>} | :error
  def uuid(v, prefix \\ nil)
  def uuid(<<_::288>> = v, _), do: Ecto.UUID.dump(v)

  def uuid(v, prefix) when is_binary(v) and is_binary(prefix) do
    case Ket.ID.decode(v, prefix) do
      {:ok, bin} -> {:ok, bin}
      :error -> :error
    end
  end

  def uuid(_, _), do: :error

  @doc "RFC 3339 string or epoch-ms number to epoch ms."
  @spec time(term()) :: {:ok, integer()} | :error
  def time(n) when is_integer(n), do: {:ok, n}
  def time(n) when is_float(n) and n > -1.0e15 and n < 1.0e15, do: {:ok, trunc(n)}

  def time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> {:ok, DateTime.to_unix(dt, :millisecond)}
      _ -> :error
    end
  end

  def time(_), do: :error

  @doc "A field of a decoded JSON object, with JSON `null` as `nil`."
  @spec get(map(), String.t()) :: term()
  def get(map, key) do
    case map do
      %{^key => :null} -> nil
      %{^key => v} -> v
      _ -> nil
    end
  end

  defp event(%{} = e, i, batch_id, context, default_ts) do
    with {:ok, name} <- name(get(e, "event")),
         {:ok, ts} <- ts(get(e, "ts"), default_ts),
         {anon, app} when anon != nil or app != nil <-
           {id(get(e, "anonymous_id")), id(get(e, "app_user_id"))} do
      build(e, i, name, ts, anon, app, batch_id, context)
    else
      {nil, nil} -> {:skip, [:missing_distinct_id]}
      {:error, code} -> {{:error, code}, []}
    end
  end

  defp event(_, _, _, _, _), do: {{:error, :invalid_event}, []}

  defp build(e, i, name, ts, anon, app, batch_id, context) do
    ctx = Map.merge(obj(context), obj(get(e, "context")))
    ctx = if d = get(e, "device_id"), do: Map.put_new(ctx, "$device_id", d), else: ctx

    props =
      get(e, "properties") |> obj() |> Map.merge(ctx, fn _, event_value, _ -> event_value end)

    {props, w1} = clamp_props(props)
    {set_json, w2} = user_ops(get(e, "set"))
    {set_once_json, w3} = user_ops(get(e, "set_once"))
    props_json = encode(props)
    {session, w4} = optional_uuid(get(e, "session_id"), "ses", :invalid_session_id)
    # no client ts: derive from 0, not the receive time, so a retry gets the same uuid (02 §4.9)
    {uuid, w5} = event_uuid(get(e, "uuid"), batch_id, if(get(e, "ts"), do: ts, else: 0), i)

    size = byte_size(props_json) + byte_size(set_json || "") + byte_size(set_once_json || "")

    slot =
      if size > @max_event_bytes do
        {:error, :event_too_large}
      else
        {:ok,
         {name, ts, anon, app, session, nil, consent(get(e, "consent")), uuid, props_json,
          set_json, set_once_json, unset(get(e, "unset")), groups(get(e, "groups"))}}
      end

    {slot, w1 ++ w2 ++ w3 ++ w4 ++ w5}
  end

  # only an object is a user-property op; anything else (`false`, a string, a list) is absent
  defp user_ops(%{} = m) do
    {m, w} = clamp_props(m)
    {encode(m), w}
  end

  defp user_ops(_), do: {nil, []}

  defp name(n) when is_binary(n) and n != "", do: {:ok, n}
  defp name(_), do: {:error, :invalid_event}

  # a missing ts is sent_at (client clock, the skew step corrects it like any other) or the receive time
  defp ts(nil, nil), do: {:ok, System.os_time(:millisecond)}
  defp ts(nil, default_ts), do: {:ok, default_ts}

  defp ts(v, _) do
    case time(v) do
      {:ok, _} = ok -> ok
      :error -> {:error, :invalid_timestamp}
    end
  end

  defp id(v) when is_binary(v) and v != "", do: v
  defp id(_), do: nil

  defp obj(%{} = m), do: m
  defp obj(_), do: %{}

  defp consent(n) when is_integer(n) and n in 0..0xFFFF, do: n
  defp consent(_), do: @default_consent

  defp unset(l) when is_list(l), do: Enum.filter(l, &is_binary/1)
  defp unset(_), do: []

  defp groups(%{} = g), do: for({t, k} <- g, is_binary(k), do: {t, k})
  defp groups(_), do: []

  defp optional_uuid(nil, _, _), do: {nil, []}

  defp optional_uuid(v, prefix, warning) do
    case uuid(v, prefix) do
      {:ok, bin} -> {bin, []}
      :error -> {nil, [warning]}
    end
  end

  defp event_uuid(v, batch_id, ts, i) do
    case uuid(v) do
      {:ok, bin} -> {bin, []}
      :error when batch_id != nil -> {derive_uuid(batch_id, ts, i), []}
      # no batch id and no uuid: dedup is lost (02 §5.2)
      :error -> {random_uuid(), []}
    end
  end

  defp random_uuid do
    <<a::12, b::62, _::6>> = :crypto.strong_rand_bytes(10)
    <<System.system_time(:millisecond)::48, 7::4, a::12, 2::2, b::62>>
  end

  defp encode(v), do: v |> :json.encode() |> IO.iodata_to_binary()

  # -- 02 §2.2 limits: string 64 KiB truncated, 512 properties, depth 8 stringified, key 200 B dropped

  defp clamp_props(map) do
    {map, w} =
      if map_size(map) > @max_keys, do: {cap(map), [:properties_truncated]}, else: {map, []}

    clamp(map, 0, w)
  end

  # the 512 smallest keys; the KPK NIF keeps the first 512 in frame order instead, so the subset is per transport
  defp cap(map), do: map |> Enum.sort() |> Enum.take(@max_keys) |> Map.new()

  defp clamp(v, _, ws) when is_binary(v) and byte_size(v) > @max_str,
    do: {truncate(v), [:string_truncated | ws]}

  defp clamp(v, level, ws) when (is_map(v) or is_list(v)) and level > @max_depth,
    do: clamp(encode(v), level, [:depth_exceeded | ws])

  defp clamp(v, level, ws) when is_map(v) do
    Enum.reduce(v, {%{}, ws}, fn {k, x}, {acc, ws} ->
      if byte_size(k) > @max_key_bytes do
        {acc, [:key_too_long | ws]}
      else
        {x, ws} = clamp(x, level + 1, ws)
        {Map.put(acc, k, x), ws}
      end
    end)
  end

  defp clamp(v, level, ws) when is_list(v) do
    {out, ws} = Enum.map_reduce(v, ws, &clamp(&1, level + 1, &2))
    {out, ws}
  end

  # Jason's null, of a map built in this VM: `:json` would write the text "nil"
  defp clamp(nil, _, ws), do: {:null, ws}
  defp clamp(v, _, ws), do: {v, ws}

  # back up to a UTF-8 boundary
  defp truncate(v) do
    cut = binary_part(v, 0, @max_str)

    Enum.find_value(0..3, fn n ->
      if String.valid?(binary_part(cut, 0, @max_str - n)), do: binary_part(cut, 0, @max_str - n)
    end)
  end
end
