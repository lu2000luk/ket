defmodule Ket.Scripts.Observe.Settings do
  @moduledoc """
  Per-environment script observability settings (03 §14.3, OD-30), in the environment's `settings` JSON under
  `"scripts"` (like the crash and consent settings):

    * `capture_ok_rate`: the share of `ok` invocations whose ctx is captured for replay, 0..1; default 0.01
      outside production and 0 in production. Failed invocations are always captured.

  `Ket.Scripts.Observe.Writer` caches the effective rate per node for 30 s; `changed/1` drops it on every node.
  """

  @topic "ket:script_obs_settings"

  @doc "The setting keys."
  def keys, do: ["capture_ok_rate"]

  @doc "The effective settings of an environment (`kind`, `settings`)."
  @spec effective(map()) :: %{String.t() => term()}
  def effective(env) do
    stored =
      case env.settings do
        %{"scripts" => %{} = s} -> s
        _ -> %{}
      end

    rate =
      case stored["capture_ok_rate"] do
        r when is_number(r) and r >= 0 and r <= 1 -> r / 1
        _ -> default_rate(env.kind)
      end

    %{"capture_ok_rate" => rate}
  end

  @doc "The default `capture_ok_rate` of an environment kind."
  def default_rate(:production), do: 0.0
  def default_rate(_kind), do: 0.01

  @doc false
  def topic, do: @topic

  @doc "After the outermost commit: drops `env_id`'s cached settings on every node."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    Ket.Repo.after_commit(fn ->
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:script_obs_settings, env_id})
    end)
  end
end
