defmodule Ket.Agent.Guards do
  @moduledoc """
  Preconditions of the script authoring loop for agent actors (07 §5.9): a call the run is not ready for answers
  `precondition_failed` with what to do first, so the model goes back a step instead of shipping untested code.
  Humans, CI and MCP clients keep their own policies; these apply to `Ket.Agent.Tools` calls only.

    * `script_versions.create` (with `files`) needs a clean `scripts.typecheck` of the same files (`source_sha`)
      earlier in this run;
    * `scripts.deploy` needs a `scripts.test_cases` run of that version in this run with at least one passing case,
      no errored and no timed-out case;
    * `scripts.deploy` to a production environment needs a deployment of the same version to a non-production
      environment first (any time, by anyone).

  Evidence is what earlier calls proved: `"typecheck:<source_sha>"` and `"tested:<scv_id>"` strings, returned by
  `evidence/3` after a call, kept by the run and persisted on the `tool.result` event (`Ket.Agent.Store.evidence/1`
  rebuilds them when a run rehydrates).

  As built (Milestone F, #112): versions are this codebase's drafts (immutable builds that run nowhere until
  deployed), so the test precondition sits on deploy; the member's override on the deploy card arrives with the
  proposal cards (#111).
  """
  alias Ket.Error
  alias Ket.Scripts.{Build, Deployments}

  @doc "`:ok` or the `precondition_failed` error for calling `op` with `args` in a run with `ctx.evidence`."
  @spec check(map(), map(), map()) :: :ok | {:error, Error.t()}
  def check(ctx, %{name: "script_versions.create"}, %{"files" => files} = args)
      when is_map(files) do
    sha = Build.source_sha(files, entry(args))

    if MapSet.member?(evidence(ctx), "typecheck:" <> sha),
      do: :ok,
      else:
        failed(
          "type-check these exact files with scripts_typecheck first (ok: true), then upload them unchanged",
          %{source_sha: sha}
        )
  end

  def check(ctx, %{name: "scripts.deploy"}, %{"version_id" => v} = args) when is_binary(v) do
    cond do
      not MapSet.member?(evidence(ctx), "tested:" <> v) ->
        failed(
          "test #{v} with scripts_test_cases first: at least one passing case and no errored or timed-out case",
          %{version_id: v}
        )

      production?(ctx, args) and not Deployments.deployed_outside_production?(v) ->
        failed("deploy #{v} to a non-production environment first, then to production", %{
          version_id: v
        })

      true ->
        :ok
    end
  end

  def check(_ctx, _op, _args), do: :ok

  @doc "The evidence a successful call of `op` with `args` and output `out` adds to the run (see the moduledoc)."
  @spec evidence(map(), map(), map()) :: [String.t()]
  def evidence(%{name: "scripts.typecheck"}, _args, out) do
    # a host without tsc answers ok with only a "type-check skipped" note: that proves nothing
    if get(out, :ok) == true and is_binary(get(out, :source_sha)) and not tsc_skipped?(out),
      do: ["typecheck:" <> get(out, :source_sha)],
      else: []
  end

  def evidence(%{name: "scripts.test_cases"}, _args, out) do
    passed = get(out, :passed) || 0

    if is_binary(get(out, :version_id)) and passed >= 1 and get(out, :errored) == 0 and
         get(out, :timed_out) == 0 and (get(out, :skipped) || 0) == 0,
       do: ["tested:" <> get(out, :version_id)],
       else: []
  end

  def evidence(_op, _args, _out), do: []

  defp tsc_skipped?(out) do
    Enum.any?(get(out, :diagnostics) || [], fn d ->
      String.starts_with?(to_string(get(d, :message)), "type-check skipped")
    end)
  end

  defp evidence(ctx), do: Map.get(ctx, :evidence) || MapSet.new()

  defp entry(args), do: if(is_binary(args["entry"]), do: args["entry"], else: "index.ts")

  defp production?(ctx, args) do
    env_id = if is_binary(args["env_id"]), do: args["env_id"], else: ctx.run.env_id

    case Ket.Tenancy.get_environment(env_id) do
      %{} = env -> Ket.Tenancy.env_behaviour?(env, "deploy_elsewhere_first")
      # an unknown env: the Op answers not_found
      nil -> false
    end
  end

  defp get(out, key), do: Map.get(out, key) || Map.get(out, Atom.to_string(key))

  defp failed(message, details),
    do: {:error, Error.new(:precondition_failed, message, details)}
end
