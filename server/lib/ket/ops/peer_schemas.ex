defmodule Ket.Ops.PeerSchemas do
  @moduledoc """
  The Op schemas a peer caches (21 §8.4): `spec/1` is one entry of `peering.ops`, with the input and output as JSON
  Schema 2020-12 (`Ket.Ops.Catalog.schema/2`) and `schema_hash`, the first 128 bits of SHA-256 over their canonical
  JSON (sorted keys, RFC 8785 style) without descriptions and examples, so rewording a field changes nothing.

  Hashes are kept per Op in `:persistent_term` (the registry is compile-time).
  """
  alias Ket.Ops.Catalog

  @doc "`op` as `peering.ops` answers it."
  @spec spec(Ket.Op.t()) :: map()
  def spec(op) do
    {method, path} = op.http

    %{
      name: op.name,
      summary: op.summary,
      description: String.trim(op.description),
      risk: to_string(op.risk),
      scope: to_string(op.scope),
      method: method |> to_string() |> String.upcase(),
      path: path,
      input_schema: Catalog.schema(op.input, :input),
      output_schema: Catalog.schema(op.output, :output),
      schema_hash: hash(op)
    }
  end

  @doc "The schema hash of `op`."
  @spec hash(Ket.Op.t()) :: String.t()
  def hash(op) do
    key = {__MODULE__, op.name}

    case :persistent_term.get(key, nil) do
      nil ->
        h =
          digest([
            shape(Catalog.schema(op.input, :input)),
            shape(Catalog.schema(op.output, :output))
          ])

        :persistent_term.put(key, h)
        h

      h ->
        h
    end
  end

  @doc "One hash over the names and schemas of `ops`: it changes when a peer must read them again."
  @spec list_hash([Ket.Op.t()]) :: String.t()
  def list_hash(ops), do: ops |> Enum.map(&[&1.name, hash(&1)]) |> Enum.sort() |> digest()

  defp digest(term) do
    <<bits::binary-16, _::binary>> = :crypto.hash(:sha256, Jason.encode!(canonical(term)))
    Base.encode16(bits, case: :lower)
  end

  # `properties` maps field names, which may be "description" themselves
  defp shape(%{} = s) do
    for {k, v} <- s, k not in ~w(description examples title), into: %{} do
      if k == "properties" and is_map(v),
        do: {k, Map.new(v, fn {name, p} -> {name, shape(p)} end)},
        else: {k, shape(v)}
    end
  end

  defp shape(l) when is_list(l), do: Enum.map(l, &shape/1)
  defp shape(v), do: v

  defp canonical(%{} = m) do
    m
    |> Enum.map(fn {k, v} -> {to_string(k), canonical(v)} end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp canonical(l) when is_list(l), do: Enum.map(l, &canonical/1)
  defp canonical(v), do: v
end
