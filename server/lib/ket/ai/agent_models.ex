defmodule Ket.AI.AgentModels do
  @moduledoc """
  The dashboard agent's model modes (07 §5.2, OD-66): each mode is a reserved alias (`ket.agent.smart`,
  `ket.agent.fast`, plus the internal `ket.agent.small`) whose env mapping an admin sets in Settings → Agent
  (`agent.settings_update`, which writes `Ket.AI.Aliases.set_targets/3`). Until mapped, `Ket.AI.Snapshot` resolves
  them to `default/2`: the first usable provider in the order Anthropic, OpenAI, Gemini, OpenRouter, with the
  owner's per-provider defaults. `small` falls back to the Fast model where the owner named no small model.

  As built (Milestone F, #110): the non-Anthropic API ids are the owner's names written as ids (`sol-6.2`,
  `terra-6.1`, `gemini-4-neon`, `gemini-3.8-flash`) [verify at release against the vendors' model lists].
  """
  alias Ket.AI.Provider

  @order [:anthropic, :openai, :google, :openrouter]
  @defaults %{
    anthropic: %{
      "smart" => "claude-opus-5-5",
      "fast" => "claude-sonnet-5-5",
      "small" => "claude-haiku-5-5"
    },
    openai: %{"smart" => "sol-6.2", "fast" => "terra-6.1"},
    google: %{"smart" => "gemini-4-neon", "fast" => "gemini-3.8-flash"},
    openrouter: %{"smart" => "google/gemini-4-neon", "fast" => "openai/terra-6.1"}
  }
  # 07 §5.2: effort per mode (raised to high for plan-first runs by the caller)
  # fast sends no reasoning_effort: the model's default (some refuse it next to tools on chat completions)
  @effort %{"smart" => "medium", "fast" => nil, "small" => "low"}

  @doc "The model modes a member picks per run."
  def modes, do: ["smart", "fast"]

  @doc "The reserved alias of a mode (`smart` → `ket.agent.smart`)."
  @spec alias_of(String.t()) :: String.t()
  def alias_of(mode) when mode in ["smart", "fast", "small"], do: "ket.agent." <> mode

  @doc "The default effort of a mode (07 §5.2 table)."
  @spec effort(String.t()) :: String.t() | nil
  def effort(mode), do: Map.fetch!(@effort, mode)

  @doc "The per-provider default models (OD-66): `%{api_type => %{mode => upstream_model}}`."
  def defaults, do: @defaults

  @doc """
  The unmapped default of alias `ket.agent.<mode>` among `providers` (`%{slug => Provider}`): `{provider, model}` of
  the first usable provider by `@order` (then slug), or nil when none is connected.
  """
  @spec default(%{String.t() => Provider.t()}, String.t()) :: {Provider.t(), String.t()} | nil
  def default(providers, "ket.agent." <> mode) do
    providers
    |> Map.values()
    |> Enum.filter(&(&1.usable and &1.api_type in @order))
    |> Enum.sort_by(&{Enum.find_index(@order, fn t -> t == &1.api_type end), &1.slug})
    |> case do
      [p | _] ->
        models = Map.fetch!(@defaults, p.api_type)
        model = models[mode] || models["fast"]
        if model, do: {p, model}

      [] ->
        nil
    end
  end

  def default(_providers, _alias), do: nil
end
