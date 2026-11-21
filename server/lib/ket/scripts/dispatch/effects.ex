defmodule Ket.Scripts.Dispatch.Effects do
  @moduledoc """
  Effects of one invocation (03 §4.1, §6.3 step 5): a closed set per hook variant, at most 100, each
  `%{"t" => type, "v" => value}`. An allowed entry ending in `.*` covers a prefix (`ai.conversation.*`).
  """

  import Kernel, except: [apply: 3]

  @max 100

  @doc """
  Checks `effects` against `allowed`, then hands them to `sink`: `:return` (sync: the call site applies them) or a
  1-arity function the call site gave for `.background` (called with the effects when there are any). Unknown or
  forbidden effects reject the whole list: `{:error, :effect_rejected}`, nothing applied.
  """
  @spec apply(Enumerable.t(), term(), :return | (list() -> any())) ::
          {:ok, [map()]} | {:error, :effect_rejected}
  def apply(allowed, effects, sink) do
    if is_list(effects) and length(effects) <= @max and Enum.all?(effects, &allowed?(allowed, &1)) do
      if is_function(sink, 1) and effects != [], do: sink.(effects)
      {:ok, effects}
    else
      {:error, :effect_rejected}
    end
  end

  defp allowed?(allowed, %{"t" => t}) when is_binary(t),
    do: Enum.any?(allowed, &(&1 == t or wildcard?(&1, t)))

  defp allowed?(_, _), do: false

  defp wildcard?(a, t),
    do: String.ends_with?(a, ".*") and String.starts_with?(t, String.trim_trailing(a, "*"))
end
