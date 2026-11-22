defmodule Ket.Scripts.FlagLint do
  @moduledoc """
  Static check of per-user flag overrides a script sets (05 §10.3 as-built): `ctx.user.flags.set("<key>", …)` and
  `flags.override(<user>, "<key>", …)` with a literal key. An override is stored either way, but evaluation ignores
  it while the flag has `allow_user_overrides` off in the env (or is disabled, which the bridge op reports at run
  time). The build records the keys in the manifest (`flag_overrides`) and warns per env; a deploy warns for its env.

  shortcut: a regex over the sources, so a computed key (a variable, a template with `${}`) is not seen; upgrade to
  the esbuild metafile/AST if scripts commonly compute keys.
  """
  alias Ket.Flags.Store

  @set ~r/\bflags\s*\.\s*set\s*\(\s*(["'`])([a-z0-9][a-z0-9_.\-]{0,99})\1/
  @override ~r/\bflags\s*\.\s*override\s*\(\s*[^,()]{1,200},\s*(["'`])([a-z0-9][a-z0-9_.\-]{0,99})\1/

  @doc "The literal flag keys the sources (`%{path => text}`) set per-user overrides of, sorted and distinct."
  @spec keys(%{optional(String.t()) => String.t()}) :: [String.t()]
  def keys(files) when is_map(files) do
    for {_path, text} <- files,
        is_binary(text),
        re <- [@set, @override],
        [_, _, key] <- Regex.scan(re, text),
        uniq: true,
        do: key
  end

  def keys(_), do: []

  @doc """
  Warnings for `keys` in `env_id`: a missing flag, or `allow_user_overrides` off. Each is
  `%{key, env_id, message}`.
  """
  @spec env_warnings(String.t(), [String.t()]) :: [map()]
  def env_warnings(env_id, keys) do
    for key <- keys,
        message <- [warning(env_id, key)],
        message != nil,
        do: %{key: key, env_id: env_id, message: message}
  end

  defp warning(env_id, key) do
    case Store.get(env_id, key) do
      {:ok, %{allow_user_overrides: true}} ->
        nil

      {:ok, _} ->
        "ctx.user.flags.set(\"#{key}\"): allow_user_overrides is off for #{key} in this environment, so " <>
          "evaluation ignores the per-user overrides this script stores"

      {:error, _} ->
        "ctx.user.flags.set(\"#{key}\"): no flag #{key} in this environment"
    end
  end

  @doc "Build diagnostics (`source: flags`, warnings) for `keys` over every environment of `project_id`."
  @spec diagnostics(String.t(), [String.t()]) :: [map()]
  def diagnostics(_project_id, []), do: []

  def diagnostics(project_id, keys) do
    envs = Ket.Tenancy.list_environments(project_id)

    for key <- keys,
        off <- [for(e <- envs, env_warnings(e.id, [key]) != [], do: e.slug)],
        off != [] do
      %{
        "source" => "flags",
        "severity" => "warning",
        "flag_key" => key,
        "environments" => off,
        "message" =>
          "ctx.user.flags.set(\"#{key}\"): the flag is missing or has allow_user_overrides off in " <>
            Enum.join(off, ", ") <> "; overrides set there are stored but ignored by evaluation"
      }
    end
  end

  @doc "The deploy warnings (messages) of `version` in `env_id`, from the keys its build recorded."
  @spec deploy_warnings(String.t(), map()) :: [String.t()]
  def deploy_warnings(env_id, %{manifest: %{"flag_overrides" => keys}}) when is_list(keys),
    do: env_id |> env_warnings(Enum.filter(keys, &is_binary/1)) |> Enum.map(& &1.message)

  def deploy_warnings(_env_id, _version), do: []
end
