defmodule Ket.AI.Satisfaction.Estimator do
  @moduledoc """
  The estimate pipeline of 04 §13.3.

  1. `provisional/4` when the response completes (`Ket.AI.Satisfaction.Writer`, from the proxy): server features
     only, the project's promoted model (else `heuristic-1`), `stage = 'provisional'`.
  2. `estimate/3` when the window closes: the next user message of the conversation (`Jobs.Estimate`, +10 s so the
     SDK signals are queryable; it carries the follow-up features and the judge's answer), or `window_ms` (10 min)
     after the response (`Jobs.Sweep`, `ended = 1`). It merges the SDK signals of `events`, the follow-up and the
     judge into the provisional row's features and writes `stage = 'final'`.
  3. Late signals (an `$ai_interaction` received after the estimate, found by `Jobs.Sweep`) re-estimate as
     `stage = 'updated'`, at most 3 times per message. A message without new input is skipped, so a repeated job is
     harmless.

  Labels: the newest explicit thumbs / rating / sentiment (weight 1.0, also `explicit_rating`), else the judge's
  `(satisfaction - 1) / 4` as a weak label (weight 0.3). Every final or updated estimate runs the
  `ai.satisfactionEstimated` hook.

  Estimated feedback (06 §3.1): a final or updated estimate with `confidence ≥ confidence_threshold` is written
  as the message's `source = "estimated"` feedback row (`Ket.Feedback.record_estimate/2`, one row per message,
  replaced by later estimates). The sentiment options are the env's effective list (`feedback_settings`, 06 §3.6;
  `options/1`, cached 30 s).
  """
  alias Ket.AI.Satisfaction
  alias Ket.AI.Satisfaction.{Learn, Settings, Store}
  alias Ket.Scripts.Dispatch
  require Logger

  @max_updates 3
  @judge_weight 0.3

  @doc "The effective sentiment options of `env_id` (06 §3.6)."
  @spec options(String.t()) :: [map()]
  def options(env_id), do: Settings.options(env_id)

  @doc """
  The provisional row of a finished response. `obs`: `env_id`, `message_id`, `conversation_id`, `user_id`,
  `alias_id`, `upstream_model`, `status`, `finish_reason`, `ttft_ms`, `ewma_ms`, `out_tokens`, `at` (unix ms).
  """
  @spec provisional(map(), String.t() | nil, map(), [map()]) :: map()
  def provisional(obs, project_id, model, options) do
    features = Satisfaction.server_features(obs)
    s = Satisfaction.score(model, features)
    at = obs[:at] || System.os_time(:millisecond)

    %{
      env_id: obs.env_id,
      project_id: project_id,
      ts: at,
      msg_ts: at,
      message_id: obs.message_id,
      conversation_id: obs[:conversation_id],
      user_id: obs[:user_id],
      alias_id: obs[:alias_id],
      upstream_model: obs[:upstream_model],
      stage: "provisional",
      features: features
    }
    |> Map.merge(view(s, model, options))
  end

  defp view(s, model, options),
    do: %{
      model_version: model["version"],
      score: s.score,
      confidence: s.confidence,
      top_factors: s.top_factors,
      predicted_rating: Satisfaction.rating(s.score),
      predicted_value: Satisfaction.predicted_value(options, s.score)
    }

  @doc """
  Closes the windows of `items` of `env_id` (`%{"id" => msg_id, "followup" => map | nil, "judge" => 1..5 | nil,
  "ended" => boolean}`). Returns `{:ok, written}`. Opts: `conn`, `database` (Store), `now` (unix ms), `model`.
  """
  @spec estimate(String.t(), [map()], keyword()) ::
          {:ok, non_neg_integer()} | {:error, Ket.Error.t()}
  def estimate(_env_id, [], _opts), do: {:ok, 0}

  def estimate(env_id, items, opts) do
    items = items |> Enum.reverse() |> Enum.uniq_by(& &1["id"]) |> Enum.reverse()
    ids = Enum.map(items, & &1["id"])

    with {:ok, latest} <- Store.latest(env_id, ids, opts),
         rows = Map.values(latest),
         since = (rows |> Enum.map(& &1.msg_ts) |> Enum.min(fn -> 0 end)) - 60_000,
         {:ok, signals} <- Store.signals(env_id, Map.keys(latest), since, opts) do
      settings = Settings.cached(env_id)
      options = options(env_id)
      now = Keyword.get(opts, :now, System.os_time(:millisecond))

      new =
        Enum.flat_map(items, fn item ->
          safe_next(
            latest[item["id"]],
            item,
            Map.get(signals, item["id"], []),
            options,
            now,
            opts
          )
        end)

      with :ok <- insert(new, opts) do
        Enum.each(new, &after_estimate(&1, settings))
        {:ok, length(new)}
      end
    end
  end

  # one bad message (hostile signals) is skipped and logged, never fails the batch or the sweep
  defp safe_next(%{} = prev, item, signals, options, now, opts) do
    case next(prev, item, signals, options, now, opts) do
      %{} = row -> [row]
      _ -> []
    end
  rescue
    e ->
      Logger.warning(
        "ket ai satisfaction: estimate of #{prev.message_id} skipped: #{Exception.message(e)}"
      )

      []
  end

  defp safe_next(_prev, _item, _signals, _options, _now, _opts), do: []

  defp insert(rows, opts) do
    case Store.insert(rows, opts) do
      :ok -> :ok
      {:error, _} -> {:error, Ket.Error.new(:unavailable, "analytics store unavailable")}
    end
  end

  @doc false
  # the next row of `prev` with `item` and the message's `signals`, or nil when nothing new arrived
  def next(prev, item, signals, options, now, opts \\ []) do
    new? = fresh?(prev, signals) or input?(prev, item)
    stage = stage(prev, new?)
    if stage, do: build(prev, item, signals, options, now, stage, opts)
  end

  defp fresh?(prev, signals), do: Enum.any?(signals, &((&1["received"] || 0) > prev.ts))

  # a follow-up or judge answer already merged (a retried job) is not new
  defp input?(prev, item) do
    (item["followup"] != nil and Map.get(prev.features, "followed", 0) == 0) or
      (is_integer(item["judge"]) and item["judge"] != prev.judge)
  end

  defp stage(prev, new?) do
    cond do
      prev.stage == "provisional" -> "final"
      prev.updates >= @max_updates -> nil
      new? -> "updated"
      true -> nil
    end
  end

  defp build(prev, item, signals, options, now, stage, opts) do
    {sdk, label} = Satisfaction.sdk(signals, options)
    judge = if is_integer(item["judge"]), do: item["judge"], else: prev.judge || 0

    features =
      prev.features
      |> Map.drop(~w(copy share regenerate edit stop abandon dwell_ms))
      |> Map.merge(sdk)
      |> merge_followup(item)
      |> Map.put("judge", judge)

    {label, weight, explicit} =
      cond do
        label != nil -> {label, 1.0, Satisfaction.rating(label)}
        judge >= 1 -> {(judge - 1) / 4, @judge_weight, nil}
        true -> {nil, 0.0, nil}
      end

    model = Keyword.get_lazy(opts, :model, fn -> Learn.current(prev.project_id) end)
    s = Satisfaction.score(model, features)

    prev
    |> Map.merge(view(s, model, options))
    |> Map.merge(%{
      ts: max(now, prev.ts + 1),
      stage: stage,
      features: features,
      label: label,
      label_weight: weight,
      explicit_rating: explicit,
      judge: judge,
      updates: if(stage == "updated", do: prev.updates + 1, else: prev.updates)
    })
  end

  defp merge_followup(f, %{"followup" => %{} = fu}), do: f |> Map.delete("ended") |> Map.merge(fu)

  defp merge_followup(f, %{"ended" => true}) do
    if Map.get(f, "followed", 0) > 0, do: f, else: Map.put(f, "ended", 1)
  end

  defp merge_followup(f, _item), do: f

  defp after_estimate(row, settings) do
    ctx = %{
      "conversationId" => row.conversation_id,
      "messageId" => row.message_id,
      "score" => row.score,
      "stage" => row.stage,
      "predictedValue" => row.predicted_value,
      "predictedRating" => row.predicted_rating,
      "confidence" => row.confidence,
      "modelVersion" => row.model_version,
      "topFactors" => row.top_factors,
      "signals" => Satisfaction.inputs(row.features),
      "explicitScore" => if(row.label_weight == 1.0, do: row.label)
    }

    Dispatch.run(row.env_id, "ai.satisfactionEstimated", fn -> ctx end,
      trigger_id: "#{row.message_id}:#{row.stage}:#{row.updates}",
      user: row.user_id
    )

    feedback(row, settings)
  end

  # 04 §13.3: covered estimates become the message's estimated feedback row; a failed write is logged, the
  # estimate itself is already stored
  defp feedback(row, settings) do
    if row.stage in ["final", "updated"] and row.confidence >= settings["confidence_threshold"] do
      est = %{
        message_id: row.message_id,
        score: row.score,
        conversation_id: row.conversation_id,
        user_id: row.user_id,
        confidence: row.confidence,
        predicted_value: row.predicted_value,
        model_version: row.model_version,
        stage: row.stage,
        signals: Satisfaction.inputs(row.features)
      }

      with {:error, e} <- Ket.Feedback.record_estimate(row.env_id, est),
           do:
             Logger.warning(
               "ket ai satisfaction: estimated feedback of #{row.message_id}: #{e.message}"
             )
    end

    :ok
  end
end
