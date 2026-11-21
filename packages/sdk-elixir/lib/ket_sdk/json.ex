defmodule KetSdk.JSON do
  @moduledoc """
  JSON on OTP's `:json`, for the SDK's value model: maps, and non-empty lists of `{key, value}` pairs (keyword
  lists included) as objects that keep their order; `nil` as `null`; `DateTime` as its millisecond ISO-8601 string
  (`JSON.stringify` of a JS `Date`); other structs through `String.Chars`.
  """

  @doc "True for a non-empty list of `{binary | atom, value}` pairs: an ordered object."
  @spec kv?(term()) :: boolean()
  def kv?([_ | _] = l), do: Enum.all?(l, &match?({k, _} when is_binary(k) or is_atom(k), &1))
  def kv?(_), do: false

  @spec encode!(term()) :: binary()
  def encode!(v), do: v |> :json.encode(&enc/2) |> IO.iodata_to_binary()

  @spec encode(term()) :: {:ok, binary()} | :error
  def encode(v) do
    {:ok, encode!(v)}
  rescue
    _ -> :error
  end

  @doc "Decodes a JSON document (`null` is `nil`); `decoders` are extra `:json.decode/3` callbacks."
  @spec decode(binary(), map()) :: {:ok, term()} | :error
  def decode(bin, decoders \\ %{}) do
    {v, :ok, rest} = :json.decode(bin, :ok, Map.put(decoders, :null, nil))
    if String.trim(rest) == "", do: {:ok, v}, else: :error
  rescue
    _ -> :error
  end

  @doc false
  def iso_ms(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp enc(nil, _), do: "null"
  defp enc(%DateTime{} = d, _), do: :json.encode_binary(iso_ms(DateTime.to_unix(d, :millisecond)))

  defp enc(%_{} = s, _) do
    if String.Chars.impl_for(s),
      do: :json.encode_binary(KetSdk.Wire.wf(to_string(s))),
      else: raise(ArgumentError, "cannot encode #{inspect(s.__struct__)} as JSON")
  end

  defp enc(s, _) when is_binary(s), do: :json.encode_binary(KetSdk.Wire.wf(s))

  defp enc([{_, _} | _] = l, e) do
    if kv?(l), do: :json.encode_key_value_list(l, e), else: :json.encode_list(l, e)
  end

  defp enc(other, e), do: :json.encode_value(other, e)
end
