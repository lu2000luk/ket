defmodule Ket.Feedback.Settings do
  @moduledoc """
  Feedback settings (06 §3.6, Ops `feedback_settings.get/update`): stored under `"feedback"` in the project's
  `settings` JSON (the project default) and in the environment's (an override). Keys:

    * `sentiment_options`: the option list (`Ket.Feedback.Sentiment`); nil = not set at this scope
    * `kinds`: the feedback kinds the widget offers and the edge accepts (default bug, idea, praise, question, other)
    * `email_field` (default true), `screenshots` (default true), `consent_text` (default nil): widget fields
    * `ai_triage` (default false, OD-28): AI triage of this env's feedback (`Ket.AI.FeedbackTriage`)
    * `ai_triage_daily_cap` (default 2,000, 0..1,000,000): items triaged per env per UTC day; the rest stays
      untriaged (visible)
    * `cluster_threshold` (default 0.82, 0.5..0.99): the cosine similarity for joining a cluster
    * `survey_cooldown_days` (default 14, 0..365): at most one survey per user in this many days
    * `look` (default nil: the SDK's built-in look): the widgets' look from the widget studio (`Ket.Feedback.Look`),
      served with the widget config and the consent bootstrap

  Every key resolves the same way: **env override ?? project default ?? built-in**, whole values (an env list
  replaces the project's, never item by item); a nil at env scope falls back. `effective/2` also says where
  `sentiment_options` came from (`env`, `project` or `builtin`).

  History (06 §3.6): an update that removes options records them with `removed_at` (unix seconds) under
  `"sentiment_removed"` at that scope, kept 24 h, so a widget holding the old config can still submit them.
  """
  alias Ket.Error
  alias Ket.Feedback.{Look, Sentiment}
  alias Ket.Tenancy

  @key "feedback"
  @kinds ~w(bug idea praise question other)
  @defaults %{
    "sentiment_options" => nil,
    "kinds" => @kinds,
    "email_field" => true,
    "screenshots" => true,
    "consent_text" => nil,
    "ai_triage" => false,
    "ai_triage_daily_cap" => 2_000,
    "cluster_threshold" => 0.82,
    "survey_cooldown_days" => 14,
    "look" => nil
  }
  @kind ~r/\A[a-z][a-z0-9_]{0,31}\z/

  @doc "The setting keys."
  def keys, do: Map.keys(@defaults)

  @doc "The built-in feedback kinds."
  def builtin_kinds, do: @kinds

  @doc "What is stored at one scope (a project's or an environment's `settings` JSON), only valid known keys."
  @spec stored(map() | nil) :: map()
  def stored(settings) do
    s =
      case settings do
        %{@key => %{} = s} -> s
        _ -> %{}
      end

    for {k, _} <- @defaults, valid?(k, s[k]), into: %{}, do: {k, s[k]}
  end

  @doc """
  The effective settings of an environment (or, with `env = nil`, of the project scope alone), plus `"source"` (of
  `sentiment_options`), `"removed"` (recently removed options of both scopes) and `"version"` (a hash: the ETag).
  """
  @spec effective(map(), map() | nil) :: map()
  def effective(project, env) do
    p = stored(project.settings)
    e = if env, do: stored(env.settings), else: %{}

    base =
      Map.new(@defaults, fn {k, default} ->
        {k, Map.get(e, k, Map.get(p, k, default))}
      end)

    source =
      cond do
        e["sentiment_options"] -> "env"
        p["sentiment_options"] -> "project"
        true -> "builtin"
      end

    base = %{base | "sentiment_options" => base["sentiment_options"] || Sentiment.builtin()}
    removed = removed(project.settings) ++ if(env, do: removed(env.settings), else: [])

    version =
      :crypto.hash(:sha256, :erlang.term_to_binary(base))
      |> Base.url_encode64()
      |> binary_part(0, 16)

    Map.merge(base, %{"source" => source, "removed" => removed, "version" => version})
  end

  defp removed(settings) do
    case settings do
      %{@key => %{"sentiment_removed" => list}} when is_list(list) -> list
      _ -> []
    end
  end

  @doc "The effective settings of environment `env_id` (nil when it does not exist)."
  @spec for_env(String.t()) :: map() | nil
  def for_env(env_id) do
    with %{} = env <- Tenancy.get_environment(env_id),
         %{} = project <- Tenancy.get_project(env.project_id),
         do: Map.merge(effective(project, env), %{"env" => env, "project" => project})
  end

  @doc """
  Applies `patch` (string or atom keys; a key with nil clears it at this scope) to `project` (env nil) or `env`.
  Locks the row, validates, records removed options. `{:ok, {old_stored, new_stored}}` or `{:error, e}`.
  """
  @spec update(map(), map() | nil, map()) :: {:ok, {map(), map()}} | {:error, Error.t()}
  def update(project, env, patch) do
    with {:ok, patch} <- validate(patch) do
      {row, before} = scope_before(project, env)
      old = stored(row.settings)
      new = old |> Map.merge(patch) |> Map.reject(fn {_, v} -> is_nil(v) end)

      raw =
        (get_in(row.settings || %{}, [@key]) || %{})
        |> Map.merge(new)
        |> Map.drop(for {k, nil} <- patch, do: k)
        |> Map.put(
          "sentiment_removed",
          history(row.settings, before, new_effective(project, env, new))
        )

      settings = Map.put(row.settings || %{}, @key, raw)

      result =
        if env,
          do: Tenancy.update_environment(row, %{settings: settings}),
          else: Tenancy.update_project(row, %{settings: settings})

      with {:ok, _} <- result, do: {:ok, {old, new}}
    end
  end

  # re-read under lock: `settings` is rewritten whole, a stale copy would revert a concurrent change
  defp scope_before(project, nil) do
    p = Tenancy.lock_project(project)
    {p, effective(p, nil)["sentiment_options"]}
  end

  defp scope_before(project, env) do
    e = Tenancy.lock_environment(env)
    {e, effective(project, e)["sentiment_options"]}
  end

  defp new_effective(project, nil, new),
    do: effective(%{project | settings: %{@key => new}}, nil)["sentiment_options"]

  defp new_effective(project, env, new),
    do: effective(project, %{env | settings: %{@key => new}})["sentiment_options"]

  defp history(settings, before, now_list) do
    now = System.os_time(:second)

    kept =
      for %{"removed_at" => at} = r <- removed(settings), now - at < Sentiment.grace_s(), do: r

    values = MapSet.new(now_list, & &1["value"])
    gone = for o <- before, o["value"] not in values, do: %{"option" => o, "removed_at" => now}
    # a re-added option no longer counts as removed
    Enum.reject(kept, &(&1["option"]["value"] in values)) ++ gone
  end

  defp validate(patch) do
    patch
    |> Enum.map(fn {k, v} -> {to_string(k), v} end)
    |> Enum.filter(fn {k, _} -> Map.has_key?(@defaults, k) end)
    |> Enum.reduce_while({:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case check(k, v) do
        {:ok, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp check(_k, nil), do: {:ok, nil}
  defp check("sentiment_options", v), do: Sentiment.validate(v)
  defp check("look", v), do: Look.validate(v)

  defp check(k, v) do
    if valid?(k, v),
      do: {:ok, v},
      else: {:error, Error.new(:invalid_input, "invalid #{k}", %{reason: k})}
  end

  defp valid?(_k, nil), do: false
  defp valid?("sentiment_options", v), do: match?({:ok, _}, Sentiment.validate(v))
  defp valid?("look", v), do: Look.valid?(v)

  defp valid?("kinds", v),
    do:
      is_list(v) and length(v) in 1..20 and length(Enum.uniq(v)) == length(v) and
        Enum.all?(v, &(is_binary(&1) and &1 =~ @kind))

  defp valid?("consent_text", v), do: is_binary(v) and String.length(v) <= 500
  defp valid?("ai_triage_daily_cap", v), do: is_integer(v) and v in 0..1_000_000
  defp valid?("cluster_threshold", v), do: is_number(v) and v >= 0.5 and v <= 0.99
  defp valid?("survey_cooldown_days", v), do: is_integer(v) and v in 0..365
  defp valid?(_bool, v), do: is_boolean(v)
end
