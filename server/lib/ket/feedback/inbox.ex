defmodule Ket.Feedback.Inbox do
  @moduledoc """
  Reads and edits of `feedback` rows (06 §3.3, Ops `feedback.list/get/update/bulk_update`), the effects of the
  `feedback.submitted` hook, and estimated feedback (`record_estimate/2`, 04 §13.3).

  Edits never touch the stored sentiment snapshot unless the edit sets `sentiment` itself (then it is resolved
  against the current options, like a submit); config changes never rewrite rows (06 §3.6).

  Masking (OD-26): without `pii:read` (`mask_pii: true`) `email`, `app_user_id` and `anonymous_id` are null. The
  screenshot is a 1 h `Ket.Storage.presign_get/3` link.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  require Logger

  alias Ket.Error
  alias Ket.Feedback.{Clusters, Entry, Sentiment, Settings}
  alias Ket.Feedback.Jobs.Submitted
  alias Ket.Repo

  @max_tags 32
  @max_tag 64
  @screenshot_ttl 3_600

  @filters ~w(status source kind sentiment_value crash_id app_user_id ai_conversation_id ai_message_id
              assignee_member_id category ai_category ai_sentiment_value priority cluster_id survey_id)a

  @doc """
  A page of `env_id`'s feedback, newest first. `filters`: the `@filters` fields (exact match), `q` (search: a
  case-insensitive substring of the message or the AI summary), `tag` (rows carrying that tag), `triaged`
  (true / false: AI triage done or pending), `since` / `until` (submit time), `limit`, `after`. Estimated rows
  (`source = "estimated"`) are listed only when `source: "estimated"` is asked for, test survey responses
  (`metadata.test`, from `surveys.submit_test`) only with `include_test: true`.
  """
  @spec list(String.t(), map()) :: {:ok, {[Entry.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, filters) do
    q = from(e in Entry, where: e.env_id == ^env_id and is_nil(e.deleted_at))
    q = if filters[:source], do: q, else: where(q, [e], e.source != "estimated")
    q = if filters[:include_test] == true, do: q, else: without_test(q)

    q =
      Enum.reduce(@filters, q, fn f, q ->
        case filters[f] do
          nil -> q
          v -> where(q, [e], field(e, ^f) == ^v)
        end
      end)

    q
    |> search(filters[:q])
    |> tag(filters[:tag])
    |> triaged(filters[:triaged])
    |> range(filters[:since], filters[:until])
    |> Repo.Page.query([desc: :id], filters[:limit], filters[:after])
  rescue
    Ecto.Query.CastError ->
      {:error, Error.new(:invalid_input, "a filter value has the wrong form")}
  end

  @doc """
  `q` (on `Entry` as the first binding) without test survey responses (`metadata.test`, `surveys.submit_test`):
  they stay out of the inbox by default and out of AI triage and clustering.
  """
  @spec without_test(Ecto.Query.t()) :: Ecto.Query.t()
  def without_test(q) do
    if Repo.dialect() == :postgres,
      do: where(q, [e], fragment("(?->>'test') IS DISTINCT FROM 'true'", e.metadata)),
      else: where(q, [e], fragment("coalesce(json_extract(?, '$.test'), 0) != 1", e.metadata))
  end

  # `%` and `\` are dropped (neither database escapes them without ESCAPE); `_` matches one character
  defp search(q, s) when is_binary(s) and s != "" do
    pattern = "%" <> (s |> String.downcase() |> String.replace(["%", "\\"], "")) <> "%"

    where(
      q,
      [e],
      like(fragment("lower(?)", e.message), ^pattern) or
        like(fragment("lower(?)", e.ai_summary), ^pattern)
    )
  end

  defp search(q, _s), do: q

  defp tag(q, t) when is_binary(t) do
    if Repo.dialect() == :postgres,
      # Postgrex JSON-encodes a jsonb parameter itself: pass the list, not its JSON text
      do: where(q, [e], fragment("? @> ?::jsonb", e.tags, ^[t])),
      else:
        where(q, [e], fragment("EXISTS (SELECT 1 FROM json_each(?) WHERE value = ?)", e.tags, ^t))
  end

  defp tag(q, _t), do: q

  defp triaged(q, true), do: where(q, [e], not is_nil(e.ai_triaged_at))
  defp triaged(q, false), do: where(q, [e], is_nil(e.ai_triaged_at))
  defp triaged(q, _), do: q

  defp range(q, since, until) do
    q = if since, do: where(q, [e], e.inserted_at >= ^since), else: q
    if until, do: where(q, [e], e.inserted_at < ^until), else: q
  end

  @doc "One row of `env_id`, or a not_found error."
  @spec get(String.t(), String.t()) :: {:ok, Entry.t()} | {:error, Error.t()}
  def get(env_id, id) do
    case Ket.ID.decode(id, "fbk") do
      {:ok, _} ->
        case Repo.get_by(Entry, id: id, env_id: env_id) do
          %Entry{deleted_at: nil} = e -> {:ok, e}
          _ -> not_found()
        end

      _ ->
        not_found()
    end
  end

  defp not_found, do: {:error, Error.new(:not_found, "no such feedback")}

  @doc """
  The env's triage vocabulary from its latest `n` rows (default 2000): `categories` and `tags` most used first, and
  `assignees` (member id => the categories of the rows assigned to them, most used first).
  """
  @spec vocabulary(String.t(), pos_integer()) :: %{
          categories: [String.t()],
          tags: [String.t()],
          assignees: %{String.t() => [String.t()]}
        }
  def vocabulary(env_id, n \\ 2_000) do
    rows =
      Repo.all(
        from(e in Entry,
          where: e.env_id == ^env_id and is_nil(e.deleted_at),
          order_by: [desc: e.inserted_at],
          limit: ^n,
          select: {e.category, e.tags, e.assignee_member_id}
        )
      )

    %{
      categories: rows |> Enum.map(&elem(&1, 0)) |> Enum.reject(&is_nil/1) |> by_use(50),
      tags: rows |> Enum.flat_map(&List.wrap(elem(&1, 1))) |> by_use(100),
      assignees:
        rows
        |> Enum.filter(fn {c, _, a} -> c && a end)
        |> Enum.group_by(&elem(&1, 2), &elem(&1, 0))
        |> Map.new(fn {a, cs} -> {a, by_use(cs, 5)} end)
    }
  end

  defp by_use(values, n),
    do:
      values
      |> Enum.frequencies()
      |> Enum.sort_by(fn {v, c} -> {-c, v} end)
      |> Enum.take(n)
      |> Enum.map(&elem(&1, 0))

  @doc "The JSON view of a row. Opts: `mask_pii` (true hides email and the app's user ids), `screenshot_url`."
  @spec render(Entry.t(), keyword()) :: map()
  def render(%Entry{} = e, opts \\ []) do
    mask? = Keyword.get(opts, :mask_pii, true)

    %{
      id: e.id,
      env_id: e.env_id,
      source: e.source,
      kind: e.kind,
      status: e.status,
      priority: e.priority,
      category: e.category,
      tags: e.tags || [],
      assignee_member_id: e.assignee_member_id,
      message: e.message,
      rating: e.rating,
      rating_scale: e.rating_scale,
      sentiment: sentiment(e),
      estimated_score: e.estimated_score,
      email: if(mask?, do: nil, else: email(e)),
      url: e.url,
      user_id: e.user_id,
      app_user_id: if(mask?, do: nil, else: e.app_user_id),
      anonymous_id: if(mask?, do: nil, else: e.anonymous_id),
      identity_verified: e.identity_verified,
      session_id: e.session_id,
      crash_id: e.crash_id,
      issue_id: e.issue_id,
      event_id: e.event_id,
      ai_conversation_id: e.ai_conversation_id,
      ai_message_id: e.ai_message_id,
      ai_request_id: e.ai_request_id,
      has_screenshot: e.screenshot_key != nil,
      screenshot_url: if(opts[:screenshot_url], do: screenshot_url(e)),
      metadata: e.metadata || %{},
      ai: %{
        category: e.ai_category,
        sentiment_value: e.ai_sentiment_value,
        sentiment_score: e.ai_sentiment_score,
        urgency: e.ai_urgency,
        summary: e.ai_summary,
        language: e.ai_language
      },
      cluster_id: e.cluster_id,
      survey_id: e.survey_id,
      ai_triaged_at: e.ai_triaged_at,
      inserted_at: e.inserted_at,
      updated_at: e.updated_at
    }
  end

  defp sentiment(%{sentiment_value: nil}), do: nil

  defp sentiment(e),
    do: %{value: e.sentiment_value, label: e.sentiment_label, score: e.sentiment_score}

  defp email(%{contact_email: nil}), do: nil

  defp email(e) do
    case Ket.Vault.decrypt(e.contact_email, "feedback:" <> e.id) do
      {:ok, email} -> email
      _ -> nil
    end
  end

  defp screenshot_url(%{screenshot_key: nil}), do: nil

  defp screenshot_url(e) do
    case Ket.Storage.presign_get(e.screenshot_key, @screenshot_ttl) do
      {:ok, url} -> url
      _ -> nil
    end
  end

  # -- edits

  @doc """
  Applies `patch` (`status`, `assignee_member_id`, `priority` 1..5, `category`, `tags`, `sentiment`; a nil value
  clears `assignee_member_id`, `priority` or `category`) to row `id` of `env_id`. `{:ok, {old, new}}`.
  """
  @spec update(String.t(), String.t(), map()) ::
          {:ok, {Entry.t(), Entry.t()}} | {:error, Error.t()}
  def update(env_id, id, patch) do
    with {:ok, e} <- get(env_id, id),
         {:ok, changes} <- changes(env_id, patch),
         {:ok, new} <- e |> Ecto.Changeset.change(stamp(changes)) |> Repo.update() do
      remirror(new)
      {:ok, {e, new}}
    end
  end

  @doc "Applies `patch` (no `sentiment`) to up to 100 rows of `env_id`; returns how many changed."
  @spec bulk_update(String.t(), [String.t()], map()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def bulk_update(env_id, ids, patch) do
    with {:ok, changes} <- changes(env_id, Map.delete(patch, :sentiment)) do
      ids = Enum.filter(ids, &match?({:ok, _}, Ket.ID.decode(&1, "fbk")))
      set = changes |> stamp() |> Map.to_list()

      {n, updated} =
        Repo.update_all(
          from(e in Entry,
            where: e.env_id == ^env_id and e.id in ^ids and is_nil(e.deleted_at),
            select: e.id
          ),
          set: set
        )

      remirror_all(updated, changes)
      {:ok, n}
    end
  end

  defp stamp(changes), do: Map.put(changes, :updated_at, DateTime.utc_now())

  # an edit re-mirrors the row (tags, category and sentiment are in the ClickHouse rows)
  defp remirror(e), do: Oban.insert(Submitted.new(%{id: e.id, mirror_only: true}))

  # of a bulk edit's fields only tags are in the ClickHouse rows
  defp remirror_all(ids, %{tags: _}),
    do: Oban.insert_all(for id <- ids, do: Submitted.new(%{id: id, mirror_only: true}))

  defp remirror_all(_ids, _changes), do: :ok

  defp changes(env_id, patch) do
    Enum.reduce_while(patch, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      case change(env_id, k, v) do
        {:ok, kv} -> {:cont, {:ok, Map.merge(acc, kv)}}
        {:error, _} = e -> {:halt, e}
      end
    end)
  end

  defp change(_env, :status, v) do
    if v in Entry.statuses(), do: {:ok, %{status: v}}, else: invalid("status")
  end

  defp change(_env, :priority, nil), do: {:ok, %{priority: nil}}
  defp change(_env, :priority, v) when v in 1..5, do: {:ok, %{priority: v}}
  defp change(_env, :priority, _), do: invalid("priority")
  defp change(_env, :assignee_member_id, nil), do: {:ok, %{assignee_member_id: nil}}

  defp change(_env, :assignee_member_id, v) do
    if match?({:ok, _}, Ket.ID.decode(v, "mem")),
      do: {:ok, %{assignee_member_id: v}},
      else: invalid("assignee_member_id")
  end

  defp change(_env, :category, nil), do: {:ok, %{category: nil}}

  defp change(_env, :category, v) when is_binary(v) and byte_size(v) in 1..@max_tag,
    do: {:ok, %{category: v}}

  defp change(_env, :category, _), do: invalid("category")

  defp change(_env, :tags, v) do
    case tags([], v) do
      {:ok, t} -> {:ok, %{tags: t}}
      :error -> invalid("tags")
    end
  end

  defp change(env_id, :sentiment, v) when is_binary(v) do
    with %{} = cfg <- Settings.for_env(env_id) || invalid("sentiment"),
         {:ok, {sv, sl, ss}} <-
           Sentiment.resolve(v, cfg["sentiment_options"], cfg["removed"]),
         do: {:ok, %{sentiment_value: sv, sentiment_label: sl, sentiment_score: ss}}
  end

  defp change(_env, k, _v), do: invalid(to_string(k))

  defp invalid(field),
    do: {:error, Error.new(:invalid_input, "invalid #{field}", %{reason: field})}

  @doc false
  # `old` plus `add` (deduplicated, at most 32 tags of 1..64 bytes); :error on a bad tag
  def tags(old, add) when is_list(add) do
    if Enum.all?(add, &(is_binary(&1) and byte_size(&1) in 1..@max_tag)),
      do: {:ok, Enum.take(Enum.uniq(old ++ add), @max_tags)},
      else: :error
  end

  def tags(_old, _add), do: :error

  # -- hook effects (06 §3.2): applied in one update, an invalid effect is a logged no-op

  @doc "Applies `feedback.set_category|add_tags|set_sentiment` effects to `e` under settings `cfg`."
  @spec apply_effects(Entry.t(), [map()], map()) :: Entry.t()
  def apply_effects(e, [], _cfg), do: e

  def apply_effects(e, effects, cfg) do
    changes = Enum.reduce(effects, %{}, &effect(&1, &2, e, cfg))

    if changes == %{} do
      e
    else
      case e |> Ecto.Changeset.change(stamp(changes)) |> Repo.update() do
        {:ok, e} -> e
        {:error, _} -> e
      end
    end
  end

  defp effect(%{"t" => "feedback.set_category", "v" => v}, acc, _e, _cfg)
       when is_binary(v) and byte_size(v) in 1..@max_tag,
       do: Map.put(acc, :category, v)

  defp effect(%{"t" => "feedback.add_tags", "v" => v}, acc, e, _cfg) do
    case tags(Map.get(acc, :tags, e.tags || []), List.wrap(v)) do
      {:ok, t} -> Map.put(acc, :tags, t)
      :error -> skip(acc, "feedback.add_tags")
    end
  end

  defp effect(%{"t" => "feedback.set_sentiment", "v" => v}, acc, _e, cfg) when is_binary(v) do
    case Sentiment.resolve(v, cfg["sentiment_options"], cfg["removed"]) do
      {:ok, {sv, sl, ss}} ->
        Map.merge(acc, %{sentiment_value: sv, sentiment_label: sl, sentiment_score: ss})

      {:error, _} ->
        skip(acc, "feedback.set_sentiment")
    end
  end

  defp effect(%{"t" => t}, acc, _e, _cfg), do: skip(acc, t)

  defp skip(acc, t) do
    Logger.info("feedback hook effect #{t} ignored: invalid value")
    acc
  end

  # -- estimated feedback (04 §13.3, 06 §3.1)

  @doc """
  Upserts the estimated feedback row of an assistant message (`source = "estimated"`, `rating` null): `est` has
  `message_id` (`msg_`), `score` 0..1, and optionally `conversation_id`, `user_id`, `confidence`,
  `predicted_value`, `model_version`, `stage`, `signals`. One row per message; a later estimate replaces it.
  """
  @spec record_estimate(String.t(), map()) :: {:ok, Entry.t()} | {:error, Error.t()}
  def record_estimate(env_id, %{message_id: "msg_" <> _ = msg, score: score} = est)
      when is_number(score) and score >= 0 and score <= 1 do
    meta =
      %{
        "confidence" => est[:confidence],
        "predicted_value" => est[:predicted_value],
        "model_version" => est[:model_version],
        "stage" => est[:stage],
        "signals" => est[:signals]
      }
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    now = DateTime.utc_now()

    result =
      Repo.transact(fn ->
        with {:ok, e} <- upsert(estimate(env_id, msg), env_id, msg, score, meta, est, now) do
          {:ok, _} = Oban.insert(Submitted.new(%{id: e.id}))
          {:ok, e}
        end
      end)

    case result do
      {:ok, e} -> {:ok, e}
      {:error, _} -> {:error, Error.new(:unavailable, "feedback store unavailable")}
    end
  rescue
    DBConnection.ConnectionError ->
      {:error, Error.new(:unavailable, "feedback store unavailable")}
  end

  def record_estimate(_env_id, _est),
    do: {:error, Error.new(:invalid_input, "an estimate needs message_id and score")}

  defp estimate(env_id, msg),
    do:
      Repo.one(
        from(e in Entry,
          where: e.env_id == ^env_id and e.source == "estimated" and e.ai_message_id == ^msg,
          limit: 1
        )
      )

  # a concurrent estimate of the same message may insert first (unique index `feedback_estimate`): update that one
  defp upsert(nil, env_id, msg, score, meta, est, now) do
    e = new_estimate(env_id, msg, score, meta, est, now)
    fields = e |> Map.from_struct() |> Map.drop([:__meta__])

    case Repo.insert_all(Entry, [fields], on_conflict: :nothing) do
      {1, _} -> {:ok, e}
      {0, _} -> upsert(estimate(env_id, msg), env_id, msg, score, meta, est, now)
    end
  end

  defp upsert(%Entry{} = e, _env_id, _msg, score, meta, _est, now),
    do:
      e
      |> Ecto.Changeset.change(estimated_score: score / 1, metadata: meta, updated_at: now)
      |> Repo.update()

  defp new_estimate(env_id, msg, score, meta, est, now) do
    %Entry{
      id: Ket.ID.generate("fbk"),
      env_id: env_id,
      source: "estimated",
      kind: "other",
      estimated_score: score / 1,
      user_id: id_or_nil(est[:user_id], "usr"),
      ai_conversation_id: id_or_nil(est[:conversation_id], "cnv"),
      ai_message_id: msg,
      metadata: meta,
      tags: [],
      inserted_at: now,
      updated_at: now
    }
  end

  # -- erasure (06 C8, §5.6)

  @doc """
  Deletes every feedback row of person `user_id` (`usr_`, `Ket.ID.derive_user/3`) in `env_id`, with their
  screenshots. The ClickHouse mirrors are erased by the DSR path (`ket:dsr`). Returns how many rows went.
  """
  @spec erase_subject(String.t(), String.t()) :: {:ok, non_neg_integer()}
  def erase_subject(env_id, "usr_" <> _ = user_id) do
    {n, rows} =
      Repo.delete_all(
        from(e in Entry,
          where: e.env_id == ^env_id and e.user_id == ^user_id,
          select: {e.screenshot_key, e.cluster_id}
        )
      )

    for {k, _} <- rows, k != nil, do: Ket.Storage.delete(k)
    Clusters.recount(Enum.map(rows, &elem(&1, 1)))
    {:ok, n}
  end

  defp id_or_nil(v, prefix) when is_binary(v),
    do: if(match?({:ok, _}, Ket.ID.decode(v, prefix)), do: v)

  defp id_or_nil(_, _), do: nil
end
