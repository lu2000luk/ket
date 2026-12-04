defmodule Ket.Backups.Restore.Schema do
  @moduledoc """
  The schema and version rules of a restore (13 §8.4).

  | backup vs this Ket | app DB / analytics schema |
  |---|---|
  | same | loaded directly |
  | older | `empty`: the target schema is put at the backup's version (created up to it, or rolled back to it when the target is ahead and a `:contract` migration lies between), loaded, then migrated forward, so data migrations run as they would have. `replace` and scoped restores: allowed when every migration in between is expand-only (new columns take their defaults); a `:contract` migration in between is refused with the way out |
  | newer | `backup_schema_too_new`: upgrade Ket first |

  A migration is `:contract` (08 §6 expand/contract) when its file declares `@phase :contract`.
  """

  @contract ~r/^\s*@phase\s+:contract\b/m

  @doc """
  The schema plan of restoring `header` in `mode` (`"empty"`, `"replace"`; `scoped` true when the restore writes a
  narrower scope than the instance into a live target) onto a target at app-DB version `target_version` (nil: no
  schema yet). Options (tests): `:versions` (this Ket's migration versions, ascending), `:contract` (the
  `:contract` ones), `:analytics_version`. Returns `{:ok, %{steps, app_db, analytics}}` or the refusal.
  """
  @spec plan(map, String.t(), boolean, integer | nil, keyword) ::
          {:ok, map} | {:error, Ket.Error.t()}
  def plan(header, mode, scoped, target_version, opts \\ []) do
    versions = opts[:versions] || versions()
    contract = MapSet.new(opts[:contract] || contract_versions())
    latest = List.last(versions)
    backup = to_int(get_in(header, ["schema", "appDb"]))
    an_backup = to_int(get_in(header, ["schema", "analytics"]))
    an_latest = Keyword.get_lazy(opts, :analytics_version, &Ket.Analytics.schema_version/0)

    between = if backup, do: Enum.filter(versions, &(&1 > backup)), else: []
    contracts = Enum.filter(between, &MapSet.member?(contract, &1))

    with :ok <- known(backup),
         :ok <- not_newer("app DB", backup, latest),
         :ok <- not_newer("analytics", an_backup, an_latest),
         :ok <- expand_only(contracts, mode, scoped) do
      {:ok,
       %{
         steps: steps(mode, backup, target_version, between, contracts),
         app_db: %{
           backup: backup,
           target: target_version,
           latest: latest,
           between: between,
           contract: contracts
         },
         analytics: %{backup: an_backup, latest: an_latest}
       }}
    end
  end

  defp known(nil), do: refuse(:invalid_input, "the backup's header has no app DB schema version")
  defp known(_backup), do: :ok

  defp not_newer(what, backup, latest)
       when is_integer(backup) and is_integer(latest) and backup > latest,
       do:
         refuse(
           :backup_schema_too_new,
           "the backup's #{what} schema #{backup} is newer than this Ket's (#{latest}): upgrade Ket first"
         )

  defp not_newer(_what, _backup, _latest), do: :ok

  defp expand_only([_ | _] = contracts, mode, scoped) when mode != "empty" or scoped,
    do:
      refuse(
        :invalid_input,
        "a :contract migration (#{Enum.join(contracts, ", ")}) lies between the backup's schema and this " <>
          "Ket's: a replace or scoped restore is refused; restore into an empty instance (or a scratch one, " <>
          "then back up and restore the scope)",
        %{contract: contracts}
      )

  defp expand_only(_contracts, _mode, _scoped), do: :ok

  defp steps(_mode, backup, target, [], _contracts) when target in [nil, backup],
    do: [step("migrate_to", backup) | [%{"step" => "load"}]] |> drop_noop(target)

  defp steps("empty", backup, nil, between, _contracts),
    do: [step("migrate_to", backup), %{"step" => "load"}, step("migrate_up", between)]

  defp steps("empty", backup, target, between, [_ | _]) when target > backup,
    do: [
      %{"step" => "rollback_to", "version" => backup, "versions" => between},
      %{"step" => "load"},
      step("migrate_up", between)
    ]

  defp steps(_mode, _backup, _target, between, _contracts),
    do: [%{"step" => "load", "expand_only" => between}]

  defp drop_noop(steps, nil), do: steps
  defp drop_noop([_migrate | rest], _target), do: rest

  defp step("migrate_up", versions), do: %{"step" => "migrate_up", "versions" => versions}
  defp step(name, version), do: %{"step" => name, "version" => version}

  defp refuse(code, message, details \\ %{}), do: {:error, Ket.Error.new(code, message, details)}

  defp to_int(nil), do: nil
  defp to_int(v) when is_integer(v), do: v

  defp to_int(v) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp to_int(_), do: nil

  @doc "This Ket's app-DB migration versions, ascending (from the migration file names)."
  @spec versions() :: [integer]
  def versions do
    files()
    |> Enum.flat_map(fn f ->
      case Integer.parse(Path.basename(f)) do
        {v, "_" <> _} -> [v]
        _ -> []
      end
    end)
    |> Enum.sort()
  end

  @doc "The versions whose migration file declares `@phase :contract` (08 §6)."
  @spec contract_versions() :: [integer]
  # the release's own migration files
  # sobelow_skip ["Traversal.FileModule"]
  def contract_versions do
    for f <- files(),
        File.read!(f) =~ @contract,
        {v, "_" <> _} <- [Integer.parse(Path.basename(f))],
        do: v
  end

  defp files,
    do: Path.wildcard(Path.join(Application.app_dir(:ket, "priv/repo/migrations"), "*.exs"))
end
