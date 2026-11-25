defmodule Ket.AgentEval.JSONPath do
  @moduledoc """
  The JSONPath subset of the eval cases' `final_state` checks (07 §6): `$`, `.key`, `['key']`, `[n]`, `[*]` and an
  equality filter `[?(@.key==value)]` (value a quoted string, a number, `true`, `false` or `null`). A path with a
  filter or `[*]` yields the list of matches, otherwise the single value (`nil` when absent).
  """

  @step ~r/\G(?:\.([A-Za-z_$][\w$]*)|\['([^']*)'\]|\[(\d+)\]|\[\*\]|\[\?\(@\.([\w$]+)\s*==\s*('([^']*)'|"([^"]*)"|[^)\]]+?)\s*\)\])/

  @doc "Evaluates `path` on decoded JSON `doc`: `{:ok, value}` or `{:error, reason}` for a path outside the subset."
  @spec get(term(), String.t()) :: {:ok, term()} | {:error, String.t()}
  def get(doc, "$" <> rest) do
    with {:ok, steps} <- parse(rest, 0, []) do
      {_kind, v} = Enum.reduce(steps, {:one, doc}, &step/2)
      {:ok, v}
    end
  end

  def get(_doc, path), do: {:error, "a path starts with $: #{inspect(path)}"}

  defp parse(s, pos, acc) when pos >= byte_size(s), do: {:ok, Enum.reverse(acc)}

  defp parse(s, pos, acc) do
    case Regex.run(@step, s, offset: pos, return: :index) do
      [{^pos, len} | groups] -> parse(s, pos + len, [token(s, groups) | acc])
      _ -> {:error, "unsupported JSONPath at #{inspect(binary_part(s, pos, byte_size(s) - pos))}"}
    end
  end

  defp token(s, groups) do
    g = Enum.map(groups, fn {i, l} -> if i < 0, do: nil, else: binary_part(s, i, l) end)
    g = g ++ List.duplicate(nil, 7 - length(g))

    to_token(g)
  end

  defp to_token([k | _]) when is_binary(k) and k != "", do: {:key, k}
  defp to_token([_, k | _]) when is_binary(k), do: {:key, k}
  defp to_token([_, _, n | _]) when is_binary(n) and n != "", do: {:index, String.to_integer(n)}

  defp to_token([_, _, _, f, raw, sq, dq]) when is_binary(f) and f != "",
    do: {:filter, f, literal(raw, sq, dq)}

  defp to_token(_groups), do: :all

  defp literal(_raw, sq, _dq) when is_binary(sq) and sq != "", do: sq
  defp literal(_raw, _sq, dq) when is_binary(dq) and dq != "", do: dq
  defp literal("''", _, _), do: ""
  defp literal(~s(""), _, _), do: ""

  defp literal(raw, _, _) do
    case Jason.decode(String.trim(raw)) do
      {:ok, v} -> v
      _ -> String.trim(raw)
    end
  end

  defp step(t, {:one, v}), do: one(t, v)

  defp step(t, {:many, vs}) do
    {:many,
     Enum.flat_map(vs, fn v ->
       case one(t, v) do
         {:one, nil} -> []
         {:one, x} -> [x]
         {:many, xs} -> xs
       end
     end)}
  end

  defp one({:key, k}, %{} = m), do: {:one, Map.get(m, k)}
  defp one({:index, i}, l) when is_list(l), do: {:one, Enum.at(l, i)}
  defp one(:all, l) when is_list(l), do: {:many, l}
  defp one(:all, %{} = m), do: {:many, Map.values(m)}

  defp one({:filter, k, val}, l) when is_list(l),
    do: {:many, Enum.filter(l, &(is_map(&1) and Map.get(&1, k) == val))}

  defp one({:filter, _k, _val}, _v), do: {:many, []}
  defp one(:all, _v), do: {:many, []}
  defp one(_t, _v), do: {:one, nil}
end
