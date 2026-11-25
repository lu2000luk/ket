defmodule Ket.Agent.Prose do
  @moduledoc """
  One-shot background prose through Ket's AI proxy (07 §8: finding explanations on `ket.agent.small`, digest
  narratives on `ket.agent.fast`), via `Ket.AI.AgentCall` (an `ai_requests` row with `origin='ket_agent'`). `:error`
  when the env has no model for the alias or the call fails, so callers fall back to a fact template.
  """
  alias Ket.AI.{AgentCall, AgentModels}

  @doc "Completes `user` under `system` with the `mode` alias (`small` | `fast`) of `env_id`."
  @spec complete(String.t(), String.t(), String.t(), String.t(), pos_integer()) ::
          {:ok, String.t()} | :error
  def complete(env_id, mode, system, user, max_tokens) do
    body = %{
      "messages" => [
        %{"role" => "system", "content" => system},
        %{"role" => "user", "content" => user}
      ],
      "max_tokens" => max_tokens,
      "reasoning_effort" => AgentModels.effort(mode)
    }

    case AgentCall.chat(env_id, AgentModels.alias_of(mode), body, %{
           purpose: mode,
           timeout_ms: 60_000
         }) do
      {:ok, %{message: %{"content" => text}}} when is_binary(text) and text != "" ->
        {:ok, String.trim(text)}

      _ ->
        :error
    end
  catch
    :exit, _ -> :error
  end
end
