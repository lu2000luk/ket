defmodule Ket.AI.Satisfaction.Settings do
  @moduledoc """
  Per-environment satisfaction settings (04 §13.3), in the environment's `settings` JSON under `"ai_satisfaction"`:

    * `enabled` (default true): estimates are written for the env's assistant messages
    * `judge_sample` 0..1 (default 0, OD-60): the share of follow-ups whose previous exchange goes to alias
      `ket.judge`; it sends end-user content to another model, so an admin turns it on (`ai:admin`)
    * `confidence_threshold` 0..1 (default 0.7): estimates at or above it count as covered and become estimated
      feedback rows

  The request path reads `cached/1` (ETS, 30 s, filled on a miss); changes drop the entry on every node.
  """
  alias Ket.Tenancy

  @key "ai_satisfaction"
  @defaults %{"enabled" => true, "judge_sample" => 0.0, "confidence_threshold" => 0.7}
  @table :ket_ai_satisfaction_settings
  @ttl_ms 30_000
  @topic "ket:ai_satisfaction_settings"

  @doc "The setting keys."
  def keys, do: Map.keys(@defaults)

  @doc "The defaults."
  def defaults, do: @defaults

  @doc "The effective settings of an environment's `settings` JSON (invalid stored values fall back to defaults)."
  @spec effective(map() | nil) :: map()
  def effective(settings) do
    s =
      case settings do
        %{@key => %{} = s} -> s
        _ -> %{}
      end

    %{
      "enabled" => if(is_boolean(s["enabled"]), do: s["enabled"], else: true),
      "judge_sample" => unit(s["judge_sample"], 0.0),
      "confidence_threshold" => unit(s["confidence_threshold"], 0.7)
    }
  end

  defp unit(x, _d) when is_number(x) and x >= 0 and x <= 1, do: x / 1
  defp unit(_, d), do: d

  @doc "The settings of `env_id` from the app DB."
  @spec get(String.t()) :: map()
  def get(env_id) do
    case Tenancy.get_environment(env_id) do
      %{settings: s} -> effective(s)
      _ -> effective(nil)
    end
  end

  @doc "Writes `changes` (validated keys only) into the locked `env`; returns `{:ok, env, old, new}`."
  @spec update(struct(), map()) :: {:ok, struct(), map(), map()} | {:error, term()}
  def update(env, changes) do
    env = Tenancy.lock_environment(env)
    old = effective(env.settings)
    new = Map.merge(old, Map.take(changes, keys()))

    with {:ok, env} <-
           Tenancy.update_environment(env, %{settings: Map.put(env.settings || %{}, @key, new)}) do
      Ket.Repo.after_commit(fn -> changed(env.id) end)
      {:ok, env, old, new}
    end
  end

  @doc "The cached settings of `env_id` (defaults until the first load answers)."
  @spec cached(String.t()) :: map()
  def cached(env_id), do: cache(env_id, fn -> get(env_id) end)

  @doc """
  The effective sentiment options of `env_id` (06 §3.6, `Ket.Feedback.sentiment_options/1`), cached for 30 s.
  shortcut: a `feedback_settings.update` reaches estimates within the TTL, not at once; invalidate here if that matters.
  """
  @spec options(String.t()) :: [map()]
  def options(env_id),
    do: cache({:options, env_id}, fn -> Ket.Feedback.sentiment_options(env_id) end)

  defp cache(key, load) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, key) do
      [{_, s, exp}] when exp > now ->
        s

      _ ->
        s = load.()
        :ets.insert(@table, {key, s, now + @ttl_ms})
        s
    end
  rescue
    ArgumentError -> load.()
  end

  @doc "Drops `env_id`'s cached settings on every node."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    drop(env_id)
    Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:ai_satisfaction_settings, env_id})
  end

  @doc false
  def drop(env_id) do
    :ets.delete(@table, env_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  # the owner of the ETS table (`Ket.AI.Satisfaction.Writer` creates it and listens on the topic)
  def init_table do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    Phoenix.PubSub.subscribe(Ket.PubSub, @topic)
  end
end
