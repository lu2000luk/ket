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
       `has_screenshot`) through the edge's server ingest path, when the row has a user.

  Estimated rows (`source = "estimated"`) and re-mirrors after an edit (`mirror_only`) do step 3 only. A retry
  repeats every step; each is idempotent (hook bridge writes dedupe on the trigger id, the tables replace by id).
  """
  use Oban.Worker, queue: :default, max_attempts: 10

  alias Ket.Error
  alias Ket.Feedback.{Entry, Inbox, Settings, Store}
  alias Ket.Repo
  alias Ket.Scripts.{Dispatch, HookUser}

  @hook "feedback.submitted"
  @hook_wait_ms 35_000

  @impl true
  def perform(%Oban.Job{args: %{"id" => id} = args}) do
    with %Entry{deleted_at: nil} = e <- Repo.get(Entry, id),
         %{} = cfg <- Settings.for_env(e.env_id) do
      if args["mirror_only"] == true or e.source == "estimated",
        do: mirror(e, cfg),
        else: submitted(e, cfg)
    else
      # deleted meanwhile: nothing left to tell
      _ -> :ok
    end
  end

  defp submitted(e, cfg) do
    e = Inbox.apply_effects(e, hook(e, cfg), cfg)

    Ket.Webhooks.enqueue(
      "feedback.created",
      e.env_id,
      %Ket.Actor{kind: :system, id: "system"},
      webhook_object(e),
      dedupe: "feedback.created:" <> e.id
    )

    with :ok <- mirror(e, cfg), do: event(e)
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

  defp event(%{app_user_id: nil, anonymous_id: nil}), do: :ok

  defp event(e) do
    ev = %{
      "event" => "$feedback",
      "uuid" => uuid(e.id),
      "ts" => DateTime.to_unix(e.inserted_at, :millisecond),
      "app_user_id" => e.app_user_id,
      "anonymous_id" => e.anonymous_id,
      "properties" =>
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
