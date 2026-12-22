defmodule Ket.GitSource.BranchMap do
  @moduledoc """
  The branch map of a git source (14 §7.1): entries `%{"forge" => glob, "env" => slug | template}` (with
  `auto_deploy` `off | canary | stable`, `canary_percent`) or `%{"forge" => glob, "local" => name | template}`, the
  first match wins; `$1`..`$9` are what the glob's `*`s matched. Only an `env` entry reaches an environment's branch.
  Without entries the map is Ket's convention: `env/<env>` ↔ `env/<env>`, the forge's default branch ↔ Ket's, every
  other branch ↔ the same name.
  """
  alias Ket.{Error, Git}

  @max 50
  @deploys ~w(off canary stable)

  @doc "The entries in force: `map`, else the convention for the two default branches."
  @spec entries([map()], String.t() | nil, String.t()) :: [map()]
  def entries([], forge_default, local_default) do
    [
      %{"forge" => "env/*", "env" => "$1"},
      %{"forge" => forge_default || local_default, "local" => local_default},
      %{"forge" => "*", "local" => "$1"}
    ]
  end

  def entries(map, _forge_default, _local_default), do: map

  @doc "`{local branch, index, entry}` of forge branch `name`, or nil when nothing maps it."
  @spec local([map()], String.t()) :: {String.t(), non_neg_integer(), map()} | nil
  def local(entries, name) do
    entries
    |> Enum.with_index()
    |> Enum.find_value(fn {e, i} ->
      case Regex.run(regex(e["forge"], "*"), name) do
        [_ | caps] -> {fill(target(e), &Enum.at(caps, &1 - 1, "")), i, e}
        nil -> nil
      end
    end)
    |> reachable()
  end

  # a `local` template never reaches an environment by accident
  defp reachable({"env/" <> _, _, %{"local" => _}}), do: nil
  defp reachable(found), do: found

  @doc "The forge branch that maps to local branch `name`, or nil: the inverse of `local/2`."
  @spec forge([map()], String.t()) :: String.t() | nil
  def forge(entries, name) do
    Enum.find_value(entries, fn e ->
      with [_ | caps] <- Regex.run(regex(target(e), "$"), name),
           values = placeholders(target(e)) |> Enum.zip(caps) |> Map.new(),
           branch when is_binary(branch) <- unglob(e["forge"], values),
           {^name, _, _} <- local(entries, branch) do
        branch
      else
        _ -> nil
      end
    end)
  end

  defp target(%{"env" => env}), do: "env/" <> env
  defp target(%{"local" => local}), do: local

  defp regex(glob, "*"),
    do: ~r/\A#{glob |> Regex.escape() |> String.replace("\\*", "(.+?)")}\z/s

  defp regex(template, "$"),
    do: ~r/\A#{Regex.replace(~r/\\\$\d/, Regex.escape(template), "(.+?)")}\z/s

  defp placeholders(template),
    do: for([_, n] <- Regex.scan(~r/\$(\d)/, template), do: String.to_integer(n))

  defp fill(template, value),
    do: Regex.replace(~r/\$(\d)/, template, fn _, n -> value.(String.to_integer(n)) end)

  # the glob's n-th `*` is `$n`; one the template drops cannot be known
  defp unglob(glob, values) do
    [first | rest] = String.split(glob, "*")

    rest
    |> Enum.with_index(1)
    |> Enum.reduce_while(first, fn {part, i}, acc ->
      case values do
        %{^i => v} -> {:cont, acc <> v <> part}
        _ -> {:halt, nil}
      end
    end)
  end

  @doc "`map` (Op input or stored) as string-keyed entries, or why it is not one. `slugs`: the project's environments."
  @spec validate([map()], [String.t()]) :: {:ok, [map()]} | {:error, Error.t()}
  def validate(map, _slugs) when length(map) > @max, do: invalid("has more than #{@max} entries")

  def validate(map, slugs) do
    entries =
      for e <- map,
          do: for({k, v} <- e, v != nil, into: %{}, do: {to_string(k), v})

    case Enum.find_value(entries, &problem(&1, slugs)) do
      nil -> {:ok, entries}
      why -> invalid(why)
    end
  end

  defp invalid(why),
    do: {:error, Error.new(:invalid_input, "branch_map #{why}", %{reason: "branch_map"})}

  defp problem(e, slugs) do
    cond do
      not name?(e["forge"]) ->
        "entries need `forge`, a branch name or glob"

      is_map_key(e, "env") == is_map_key(e, "local") ->
        "entry #{e["forge"]} needs either `env` or `local`"

      is_map_key(e, "env") and not String.contains?(e["env"], "$") and e["env"] not in slugs ->
        "entry #{e["forge"]}: the project has no environment #{e["env"]}"

      is_map_key(e, "local") and not local_name?(e["local"]) ->
        "entry #{e["forge"]}: `local` must be a branch name other than env/* (use `env` for an environment)"

      true ->
        deploy_problem(e)
    end
  end

  defp deploy_problem(e) do
    cond do
      Map.get(e, "auto_deploy", "stable") not in @deploys ->
        "entry #{e["forge"]}: auto_deploy is off, canary or stable"

      e["canary_percent"] != nil and e["canary_percent"] not in 1..100 ->
        "entry #{e["forge"]}: canary_percent is 1 to 100"

      true ->
        nil
    end
  end

  defp name?(v), do: is_binary(v) and v != "" and byte_size(v) <= 200

  defp local_name?(v) do
    name?(v) and not String.starts_with?(v, "env/") and
      Git.valid_ref_name?("refs/heads/" <> fill(v, fn _ -> "x" end))
  end
end
