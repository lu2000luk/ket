defmodule KetSdk.Flags.Semver do
  @moduledoc """
  A copy of the server module of the same name under `server/lib/ket/flags` (same licence); keep them in step.

  Strict SemVer 2.0 parsing and precedence for KEX `semver()` (05 §3.3). No `v` prefix, no leading zeros in
  numeric identifiers, build metadata ignored for precedence. Numeric identifiers compare by (length, digits),
  which is exact for any size and identical in every SDK.
  """

  @type t :: {[String.t()], [String.t()]}

  @spec parse(term()) :: {:ok, t()} | :error
  def parse(s) when is_binary(s) do
    {main, build} = split1(s, "+")

    with true <- build == nil or ids?(build, false),
         {core, pre} = split1(main, "-"),
         [_, _, _] = nums <- String.split(core, "."),
         true <- Enum.all?(nums, &num?/1),
         true <- pre == nil or ids?(pre, true) do
      {:ok, {nums, if(pre, do: String.split(pre, "."), else: [])}}
    else
      _ -> :error
    end
  end

  def parse(_), do: :error

  @spec compare(t(), t()) :: :lt | :eq | :gt
  def compare({a, pa}, {b, pb}) do
    case cmp_list(Enum.map(a, &num_key/1), Enum.map(b, &num_key/1)) do
      :eq -> cmp_pre(pa, pb)
      other -> other
    end
  end

  defp split1(s, sep) do
    case String.split(s, sep, parts: 2) do
      [a, b] -> {a, b}
      [a] -> {a, nil}
    end
  end

  # pre-release ids: numeric ones must not have leading zeros; build ids may
  defp ids?(s, strict?) do
    s
    |> String.split(".")
    |> Enum.all?(fn id ->
      id =~ ~r/\A[0-9A-Za-z-]+\z/ and (not strict? or not digits?(id) or num?(id))
    end)
  end

  defp digits?(id), do: id =~ ~r/\A[0-9]+\z/
  defp num?(id), do: digits?(id) and (id == "0" or not String.starts_with?(id, "0"))
  defp num_key(id), do: {byte_size(id), id}

  defp cmp_pre([], []), do: :eq
  defp cmp_pre([], _), do: :gt
  defp cmp_pre(_, []), do: :lt
  defp cmp_pre(a, b), do: cmp_list(Enum.map(a, &pre_key/1), Enum.map(b, &pre_key/1))

  # numeric < alphanumeric; alphanumeric by ASCII
  defp pre_key(id), do: if(digits?(id), do: {0, byte_size(id), id}, else: {1, 0, id})

  defp cmp_list([], []), do: :eq
  defp cmp_list([], _), do: :lt
  defp cmp_list(_, []), do: :gt
  defp cmp_list([x | a], [x | b]), do: cmp_list(a, b)
  defp cmp_list([x | _], [y | _]), do: if(x < y, do: :lt, else: :gt)
end
