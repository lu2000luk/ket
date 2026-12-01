defmodule Ket.Tenancy.EnvBehaviour do
  @moduledoc """
  What an environment's kind implies, as per-environment switches (owner request): each switch defaults to its
  kind's value, and `environments.behaviour` stores the ones set explicitly (environments.create / update; a custom
  environment made in the dashboard stores all of them). Changing the kind moves the unset switches with it.

  - `confirm_changes`: agents and MCP clients confirm every change (the Ops gate, `Ket.Ops`), an agent run in auto
    mode proposes instead of applying, scratchpad runs with writes need `confirm`, approvals there go to a second
    member, and the dashboard asks "I understand" before deploys, promotions and flag changes.
  - `production_warnings`: the dashboard and MCP confirmations mark the environment as production.
  - `agent_auto_mode`: the agent may run in auto mode (no approval per change).
  - `deploy_elsewhere_first`: the agent deploys a version here only after it was deployed to a non-production env.
  - `bridge_read_only`: the local dev bridge (`ket dev`) only reads.
  - `lock_secret_redaction`: PII redaction of secrets cannot be turned off.
  """

  @keys ~w(confirm_changes production_warnings agent_auto_mode deploy_elsewhere_first bridge_read_only
           lock_secret_redaction)

  @doc "The switch names."
  @spec keys() :: [String.t()]
  def keys, do: @keys

  @doc "The switches a kind implies: production is strict, every other kind (custom included) is not."
  @spec defaults(atom() | String.t() | nil) :: %{String.t() => boolean()}
  def defaults(kind) do
    prod? = kind in [:production, "production"]

    %{
      "confirm_changes" => prod?,
      "production_warnings" => prod?,
      "agent_auto_mode" => not prod?,
      "deploy_elsewhere_first" => prod?,
      "bridge_read_only" => prod?,
      "lock_secret_redaction" => prod?
    }
  end

  @doc "Every switch of `env` (a struct or map with `kind` and `behaviour`): the stored ones over the kind's."
  @spec effective(map()) :: %{String.t() => boolean()}
  def effective(env) do
    stored = for {k, v} when k in @keys and is_boolean(v) <- stored(env), into: %{}, do: {k, v}
    Map.merge(defaults(Map.get(env, :kind)), stored)
  end

  @doc "Whether switch `key` is on for `env`."
  @spec on?(map(), String.t()) :: boolean()
  def on?(env, key) when key in @keys, do: Map.fetch!(effective(env), key)

  defp stored(env) do
    case Map.get(env, :behaviour) do
      %{} = m -> m
      _ -> %{}
    end
  end

  @doc """
  Applies `patch` (switch => boolean, or nil to fall back to the kind) to the stored map `old`. Errors name the
  unknown switch or the non-boolean value.
  """
  @spec merge(map() | nil, map()) :: {:ok, map()} | {:error, String.t()}
  def merge(old, patch) when is_map(patch) do
    patch = Map.new(patch, fn {k, v} -> {to_string(k), v} end)

    case Enum.find(patch, fn {k, v} -> k not in @keys or not (is_boolean(v) or is_nil(v)) end) do
      nil ->
        {sets, unsets} = Enum.split_with(patch, fn {_k, v} -> is_boolean(v) end)

        {:ok,
         (old || %{}) |> Map.drop(Enum.map(unsets, &elem(&1, 0))) |> Map.merge(Map.new(sets))}

      {k, _} when k not in @keys ->
        {:error, "behaviour.#{k} is not a switch (#{Enum.join(@keys, ", ")})"}

      {k, _} ->
        {:error, "behaviour.#{k} must be true, false or null"}
    end
  end

  def merge(_old, _patch), do: {:error, "behaviour must be an object"}
end
