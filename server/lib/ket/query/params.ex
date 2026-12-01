defmodule Ket.Query.Params do
  @moduledoc """
  Bound query parameters. Every user-supplied value (event names, property values, ids) goes through `bind/3`
  and reaches the database as a typed `{pN:Type}` parameter (rendered by the dialect), never as SQL text.
  """
  defstruct n: 0, map: %{}

  @types [
    "String",
    "UUID",
    "Int64",
    "UInt64",
    "Float64",
    "Array(String)",
    "Array(Float64)",
    "Array(UUID)"
  ]

  @type t :: %__MODULE__{n: non_neg_integer, map: %{String.t() => term}}

  @doc "Starts with the fixed parameters every statement uses: `env`, `tz`, `now` (epoch ms)."
  @spec new(String.t(), String.t(), DateTime.t()) :: t
  def new(env_id, tz, now),
    do: %__MODULE__{
      map: %{"env" => env_id, "tz" => tz, "now" => DateTime.to_unix(now, :millisecond)}
    }

  @doc "Binds `value` and returns its placeholder (`Ket.Analytics.Dialect.param/2`)."
  @spec bind(t, term, String.t()) :: {String.t(), t}
  def bind(%__MODULE__{n: n, map: map} = p, value, type) when type in @types do
    name = "p#{n}"
    {Ket.Analytics.dialect().param(name, type), %{p | n: n + 1, map: Map.put(map, name, value)}}
  end
end
