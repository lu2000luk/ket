defmodule Ket.Feedback.Jobs.Submitted do
  @moduledoc """
  The after-write steps of one `feedback` row (06 §3.2 "writer"), inserted in the row's transaction so a committed
  row always gets them, on queue `default`:

    1. the sync `feedback.submitted` hook, awaited (5 s default, `FeedbackContext`), and its effects
       (`feedback.set_category`, `feedback.add_tags`, `feedback.set_sentiment`) applied in one update; the
       `feedback.submitted.background` variant is fired, not awaited;
    2. the `feedback.created` webhook (deduplicated per row);
    3. the ClickHouse mirrors (`Ket.Feedback.Store`), with the effects already applied;
    4. the `$feedback` event (props `$feedback_id`, `kind`, `source`, `sentiment_value`, `sentiment_score`,
       `rating`, `rating_scale`, `category`, `$crash_id`, `$ai_conversation_id`, `$ai_message_id`,
       `has_screenshot`) through the edge's server ingest path, when the row has a user;
    5. for a survey response (06 §3.5): `$survey_response` (props `$survey_id`, `$feedback_id`, `survey_key`,
       `rating`, `rating_scale`, `nps_category`, `sentiment_value`, `sentiment_score`, `answers`) and the user's
       `$survey.<srv_id>` User Store mark.

  A survey response also runs the `feedback.surveyResponse` hook and its `.background` twin (`SurveyContext`:
  `survey {id, key}`, `answers`, `user`, `feedback`) before step 5. A response imported from a form platform
  (`metadata.import`, `Ket.Feedback.Imports`) adds `$survey_source` (the platform) and `$import_integration` to
  `$survey_response`; a backfilled one (`metadata.import.backfill`) runs no hooks (12 §9.3).

  Estimated rows (`source = "estimated"`) and re-mirrors after an edit (`mirror_only`) do step 3 only. A test
  survey response (`metadata.test`, `surveys.submit_test`) does none: no hook, webhook, mirror or event. A retry
  repeats every step; each is idempotent (hook bridge writes dedupe on the trigger id, the tables replace by id).
  """
  use Oban.Worker, queue: :default, max_attempts: 10

  alias Ket.Error
  alias Ket.Feedback.{Entry, Inbox, Settings, Store, Survey, Surveys}
  alias Ket.Repo
  alias Ket.Scripts.{Dispatch, HookUser}

  @hook "feedback.submitted"
  @survey_hook "feedback.surveyResponse"
  @hook_wait_ms 35_000

  @impl true
  def perform(%Oban.Job{args: %{"id" => id} = args}) do
    with %Entry{deleted_at: nil} = e <- Repo.get(Entry, id),
         false <- match?(%{"test" => true}, e.metadata),
         %{} = cfg <- Settings.for_env(e.env_id) do
      if args["mirror_only"] == true or e.source == "estimated",
        do: mirror(e, cfg),
        else: submitted(e, cfg)
    else
      # deleted meanwhile, or a test response: nothing to tell
      _ -> :ok
    end
  end

  defp submitted(e, cfg) do
    hooks? = not backfill?(e)
    e = if hooks?, do: Inbox.apply_effects(e, hook(e, cfg), cfg), else: e
    if hooks? and e.survey_id, do: survey_hook(e, cfg)

    Ket.Webhooks.enqueue(
      "feedback.created",
      e.env_id,
      %Ket.Actor{kind: :system, id: "system"},
      webhook_object(e),
      dedupe: "feedback.created:" <> e.id
    )

    with :ok <- mirror(e, cfg),
         :ok <- event(e),
         do: survey(e)
  end

  # 06 §3.5: a survey response is also `$survey_response` (the NPS trend), and its user is not asked again
  defp survey(%{survey_id: nil}), do: :ok

  defp survey(e) do
    at = DateTime.to_unix(e.inserted_at, :millisecond)
    if e.user_id && markable?(e), do: Surveys.mark_responded(e.env_id, e.user_id, e.survey_id, at)

    # free text stays in the feedback row (masked there); the analytics event keeps scores and choices
    imported = (e.metadata || %{})["import"] || %{}

    answers =
      ((e.metadata || %{})["answers"] || %{})
      |> Map.drop(open_text_ids(e.survey_id))
      |> Map.reject(fn {k, _} -> String.ends_with?(k, ".other") end)

    props =
      %{
        "$survey_id" => e.survey_id,
        "$feedback_id" => e.id,
        "survey_key" => (e.metadata || %{})["survey_key"],
        "rating" => e.rating,
        "rating_scale" => e.rating_scale,
        "nps_category" => nps_category(e),
        "sentiment_value" => e.sentiment_value,
        "sentiment_score" => e.sentiment_score,
        "answers" => answers,
        "$survey_source" => imported["platform"],
        "$import_integration" => imported["integration"]
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    send_event(e, "$survey_response", props, survey_uuid(e.id))
  end

  defp backfill?(e), do: match?(%{"import" => %{"backfill" => true}}, e.metadata)

  # 03 §6.2 `feedback.surveyResponse` (trigger, log on failure): awaited like `feedback.submitted`, no effects
  defp survey_hook(e, cfg) do
    ctx = fn -> survey_ctx(e, cfg) end
    opts = [trigger_id: "survey:" <> e.id, user: e.user_id]
    Dispatch.run(e.env_id, @survey_hook <> ".background", ctx, opts)

    case Dispatch.run(e.env_id, @survey_hook, ctx, opts) do
      %Task{} = t -> Task.yield(t, @hook_wait_ms) || Task.shutdown(t)
      _ -> :ok
    end
  end

  @doc false
  # the 03 §7 SurveyContext of a survey response row
  def survey_ctx(e, cfg) do
    meta = e.metadata || %{}

    ctx(e, cfg)
    |> Map.merge(%{
      "survey" => %{"id" => e.survey_id, "key" => meta["survey_key"]},
      "answers" => meta["answers"] || %{}
    })
  end

  defp open_text_ids(survey_id) do
    case Repo.get(Survey, survey_id) do
      %{questions: qs} -> for %{"type" => "open_text", "id" => id} <- qs, do: id
      nil -> []
    end
  end

  # an unproven claimed appId may not mark that user answered (unless the env accepts claimed identities)
  defp markable?(e),
    do:
      e.identity_verified or is_nil(e.app_user_id) or
        not Ket.Keys.require_verified_identity?(e.env_id)

  defp nps_category(%{rating_scale: 10, rating: r}) when r >= 9, do: "promoter"
  defp nps_category(%{rating_scale: 10, rating: r}) when r >= 7, do: "passive"
  defp nps_category(%{rating_scale: 10, rating: r}) when is_integer(r), do: "detractor"
  defp nps_category(_e), do: nil

  # a second event of the same row needs its own stable uuid (events dedupe on it)
  defp survey_uuid(id) do
    Ecto.UUID.load!(binary_part(:crypto.hash(:sha256, "survey:" <> id), 0, 16))
  end

  defp mirror(e, cfg) do
    case Store.mirror(e, DateTime.to_unix(e.inserted_at, :millisecond), cfg["env"].retention_days) do
      :ok -> :ok
      {:error, reason} -> {:error, "clickhouse: #{inspect(reason)}"}
    end
  end

  defp hook(e, cfg) do
    ctx = fn -> ctx(e, cfg) end
    opts = [trigger_id: e.id, user: e.user_id]
    Dispatch.run(e.env_id, @hook <> ".background", ctx, opts)

    case Dispatch.run(e.env_id, @hook, ctx, opts) do
      %Task{} = t ->
        case Task.yield(t, @hook_wait_ms) || Task.shutdown(t) do
          {:ok, {:ok, %{effects: fx}}} -> fx
          _ -> []
        end

      {:ok, %{effects: fx}} ->
        fx

      _ ->
        []
    end
  end

  @doc false
  # the 03 §7 FeedbackContext of a row
  def ctx(e, cfg) do
    %{
      "client" => nil,
      "feedback" => %{
        "id" => e.id,
        "text" => e.message,
        "rating" => e.rating,
        "ratingScale" => e.rating_scale,
        "kind" => e.kind,
        "category" => e.category,
        "tags" => e.tags || [],
        "sentiment" =>
          e.sentiment_value &&
            %{
              "value" => e.sentiment_value,
              "label" => e.sentiment_label,
              "score" => e.sentiment_score
            },
        "source" => e.source,
        "url" => e.url,
        "crashId" => e.crash_id,
        "aiConversationId" => e.ai_conversation_id,
        "ts" => DateTime.to_iso8601(e.inserted_at)
      },
      "sentimentOptions" => cfg["sentiment_options"],
      "user" => user(e)
    }
  end

  defp user(%{user_id: nil}), do: nil

  defp user(e),
    do:
      HookUser.build(e.env_id, %{
        id: e.user_id,
        app_id: e.app_user_id,
        anonymous_id: e.anonymous_id,
        verified: e.identity_verified
      })

  defp webhook_object(e), do: Map.drop(Inbox.render(e, mask_pii: true), [:screenshot_url])

  defp event(e) do
    props =
      Map.reject(
        %{
          "$feedback_id" => e.id,
          "kind" => e.kind,
          "source" => e.source,
          "sentiment_value" => e.sentiment_value,
          "sentiment_score" => e.sentiment_score,
          "rating" => e.rating,
          "rating_scale" => e.rating_scale,
          "category" => e.category,
          "$crash_id" => e.crash_id,
          "$ai_conversation_id" => e.ai_conversation_id,
          "$ai_message_id" => e.ai_message_id,
          "has_screenshot" => e.screenshot_key != nil
        },
        fn {_, v} -> is_nil(v) end
      )

    send_event(e, "$feedback", props, uuid(e.id))
  end

  defp send_event(%{app_user_id: nil, anonymous_id: nil}, _name, _props, _uuid), do: :ok

  defp send_event(e, name, props, uuid) do
    ev = %{
      "event" => name,
      "uuid" => uuid,
      "ts" => DateTime.to_unix(e.inserted_at, :millisecond),
      "app_user_id" => e.app_user_id,
      "anonymous_id" => e.anonymous_id,
      "properties" => props
    }

    case append(e.env_id, ev) do
      {:ok, _} -> :ok
      {:error, %Error{} = err} -> {:error, err.message}
    end
  end

  defp uuid(id) do
    {:ok, {_, bin}} = Ket.ID.decode(id)
    Ecto.UUID.load!(bin)
  end

  # the WAL is on edge nodes (`Ket.Ingest.append_server/3`)
  defp append(env_id, ev) do
    nodes = Ket.Cluster.members(:edge)

    if nodes == [] or node() in nodes do
      Ket.Ingest.append_server(env_id, [ev], key_id: "feedback")
    else
      try do
        :erpc.call(
          Enum.random(nodes),
          Ket.Ingest,
          :append_server,
          [env_id, [ev], [key_id: "feedback"]],
          15_000
        )
      catch
        _, _ -> {:error, Error.new(:unavailable, "no edge node took the event")}
      end
    end
  end
end
