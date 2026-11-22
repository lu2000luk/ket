defmodule Ket.AI.Redacted do
  @moduledoc """
  Wraps a secret binary (a provider's decrypted `apiKey`, 04 §4.3) so `inspect/2`, crash reports and `:observer`
  show `#Ket.AI.Redacted<...>` instead of the value. `value/1` unwraps it at the point of use.
  """
  @enforce_keys [:value]
  defstruct [:value]

  @type t :: %__MODULE__{value: binary()}

  @doc "Wraps `value` (nil stays nil)."
  def wrap(nil), do: nil
  def wrap(value) when is_binary(value), do: %__MODULE__{value: value}

  @doc "The wrapped binary, or nil."
  def value(nil), do: nil
  def value(%__MODULE__{value: v}), do: v

  defimpl Inspect do
    def inspect(_, _opts), do: "#Ket.AI.Redacted<...>"
  end
end
