defmodule KetSdk.Limits do
  @moduledoc false
  # SDK_SPEC.md §2 / 02 §2.2 client-side limits, applied at capture so bad events never reach the network.

  alias KetSdk.{JSON, Wire}

  @max_name 200
  @max_str 64 * 1024
  @max_props 512
  @max_event 256 * 1024
  @max_depth 8
  @i64 -0x8000000000000000..0x7FFFFFFFFFFFFFFF

  @doc "`{:ok, event, dropped_values}` with the limits applied, or `{:drop, why}`."
  @spec sanitize(map()) :: {:ok, map(), non_neg_integer()} | {:drop, String.t()}
  def sanitize(e) do
    cond do
      not name?(e[:event]) -> {:drop, "bad name"}
      not (id?(e[:anonymous_id]) and id?(e[:app_user_id])) -> {:drop, "oversized distinct id"}
      e[:anonymous_id] == nil and e[:app_user_id] == nil -> {:drop, "missing distinct id"}
      not (is_integer(e[:ts]) and e[:ts] >= 0) -> {:drop, "bad ts"}
      not (uuid?(e[:uuid]) and uuid?(e[:session_id])) -> {:drop, "bad uuid"}
      true -> sized(clean(e))
    end
  end

  defp clean(e) do
    Process.put(:ket_dropped_values, 0)

    e =
      Enum.reduce([:context, :properties, :set, :set_once], e, fn f, e ->
        case e[f] do
          nil -> e
          m -> Map.put(e, f, if(object?(m), do: map(m, 0, cap(f, e)), else: nil))
        end
      end)

    e =
      if is_list(e[:unset]),
        do: %{e | unset: e.unset |> Enum.map(&key/1) |> Enum.filter(&name?/1)},
        else: e

    e = if e[:groups], do: %{e | groups: groups(e.groups)}, else: e
    {e, Process.delete(:ket_dropped_values)}
  end

  defp sized({e, dv}) do
    case JSON.encode(e) do
      {:ok, j} when byte_size(j) > @max_event -> {:drop, "over 256 KiB"}
      _ -> {:ok, e, dv}
    end
  end

  defp groups(gs) when is_map(gs) or is_list(gs) do
    gs
    |> Enum.map(fn {t, k} -> {key(t), key(k)} end)
    |> Enum.filter(fn {t, k} -> is_binary(t) and is_binary(k) end)
    |> Map.new()
  rescue
    _ -> nil
  end

  defp groups(_), do: nil

  defp name?(s), do: is_binary(s) and s != "" and byte_size(s) <= @max_name
  defp id?(s), do: s == nil or name?(s)
  defp uuid?(s), do: s == nil or Wire.uuid?(s)

  defp object?(m) when is_struct(m), do: false
  defp object?(m) when is_map(m), do: true
  defp object?(l), do: l == [] or JSON.kv?(l)

  defp key(k) when is_binary(k), do: Wire.wf(k)
  defp key(k) when is_atom(k) or is_number(k), do: to_string(k)
  defp key(_), do: nil

  # the server merges context into properties under one 512-key cap, so properties leave room for the context keys
  defp cap(:context, _), do: nil
  defp cap(:properties, e), do: @max_props - Enum.count(e[:context] || [])
  defp cap(_, _), do: @max_props

  defp map(o, depth, cap) do
    {out, _} =
      Enum.reduce_while(o, {[], 0}, fn {k, v}, {out, n} ->
        k = key(k)

        cond do
          not is_binary(k) or byte_size(k) > @max_name -> {:cont, {out, n}}
          cap != nil and n >= cap -> {:halt, {out, n}}
          true -> keep(k, plain(v, depth), out, n)
        end
      end)

    if out == [], do: %{}, else: Enum.reverse(out)
  end

  defp keep(_, :drop, out, n), do: {:cont, {out, n}}
  defp keep(k, v, out, n), do: {:cont, {[{k, v} | out], n + 1}}

  defp plain(s, _) when is_binary(s), do: truncate(Wire.wf(s))
  defp plain(v, _) when is_boolean(v) or is_nil(v) or is_float(v), do: v
  defp plain(a, _) when is_atom(a), do: Atom.to_string(a)
  defp plain(n, _) when is_integer(n), do: if(n in @i64, do: n, else: Integer.to_string(n))
  defp plain(%DateTime{} = t, _), do: t

  defp plain(%_{} = s, _),
    do: if(String.Chars.impl_for(s), do: truncate(Wire.wf(to_string(s))), else: dropped())

  defp plain(v, depth) when (is_map(v) or is_list(v)) and depth >= @max_depth do
    case JSON.encode(v) do
      {:ok, text} -> truncate(text)
      :error -> dropped()
    end
  end

  defp plain(m, depth) when is_map(m), do: map(m, depth + 1, nil)

  defp plain(l, depth) when is_list(l) do
    if JSON.kv?(l),
      do: map(l, depth + 1, nil),
      else: Enum.map(l, fn x -> with(:drop <- plain(x, depth + 1), do: nil) end)
  end

  defp plain(_, _), do: dropped()

  defp dropped do
    Process.put(:ket_dropped_values, Process.get(:ket_dropped_values, 0) + 1)
    :drop
  end

  # cut at a UTF-8 boundary
  defp truncate(s) when byte_size(s) <= @max_str, do: s
  defp truncate(s), do: cut(s, @max_str)

  defp cut(s, n) do
    case :binary.at(s, n) do
      b when b in 0x80..0xBF -> cut(s, n - 1)
      _ -> binary_part(s, 0, n)
    end
  end
end
