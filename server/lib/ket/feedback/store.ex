defmodule Ket.Feedback.Store do
  @moduledoc """
  The ClickHouse mirrors of a `feedback` row (06 §3.3, C5), written by `Ket.Feedback.Jobs.Submitted` after the
  hook's effects, one RowBinary insert per table:

    * `feedback` (0005, SQL-exposed and exported): analytics. `text` is the message, `properties` holds `kind`,
      `category`, `url`, `crash_id` and `metadata`; `estimated`/`confidence` mark satisfaction estimates. A missing
      rating is `rating = -1` (0 is a valid NPS answer).
    * `feedback_texts` (0174): search and AI clustering; `version` is the row's `updated_at` in unix seconds, so a
      re-mirror after an edit replaces the old version.

  Both are ReplacingMergeTree tables: a retried job inserts the same rows again harmlessly. The connection is
  `Ket.CH.Write` on the `KET_CH_URL` database; `config :ket, Ket.Feedback, conn:, database:` (tests).
  """
  alias Ket.Feedback.Entry

  @zero <<0::128>>
  @dt "DateTime64(3, 'UTC')"
  @lc "LowCardinality(String)"

  @feedback [
    env_id: "UUID",
    ts: @dt,
    uuid: "UUID",
    user_id: "UUID",
    distinct_id: "String",
    session_id: "UUID",
    client_id: "UUID",
    source: @lc,
    survey_id: "UUID",
    question_id: @lc,
    rating: "Int16",
    rating_scale: "UInt8",
    sentiment_value: @lc,
    sentiment_score: "Nullable(Float32)",
    text: "String",
    tags: "Array(#{@lc})",
    ai_conversation_id: "String",
    ai_message_id: "String",
    estimated: "UInt8",
    confidence: "Float32",
    attachment_keys: "Array(String)",
    properties: "String",
    received_at: @dt,
    retention_days: "UInt16"
  ]

  @texts [
    env_id: "UUID",
    ts: @dt,
    feedback_id: "UUID",
    user_id: "UUID",
    app_user_id: "String",
    anonymous_id: "String",
    kind: @lc,
    rating: "Nullable(Int16)",
    source: @lc,
    sentiment_value: @lc,
    sentiment_score: "Nullable(Float32)",
    message: "String",
    embedding_model: @lc,
    embedding: "Array(Float32)",
    version: "UInt32",
    retention_days: "UInt16"
  ]

  @doc "Mirrors `e` (created at `ts`, unix ms) with `retention_days` into both tables."
  @spec mirror(Entry.t(), integer(), pos_integer(), keyword()) :: :ok | {:error, term()}
  def mirror(%Entry{} = e, ts, retention_days, opts \\ []) do
    at = DateTime.from_unix!(ts, :millisecond)

    with :ok <- insert("feedback", @feedback, feedback_row(e, at, retention_days), opts),
         do: insert("feedback_texts", @texts, texts_row(e, at, retention_days), opts)
  end

  defp feedback_row(e, at, retention) do
    props = %{
      "kind" => e.kind,
      "category" => e.category,
      "url" => e.url,
      "crash_id" => e.crash_id,
      "metadata" => e.metadata
    }

    %{
      env_id: bin(e.env_id),
      ts: at,
      uuid: bin(e.id),
      user_id: bin(e.user_id),
      distinct_id: s(e.app_user_id || e.anonymous_id),
      session_id: uuid_bin(e.session_id),
      client_id: bin(e.client_id),
      source: e.source,
      survey_id: @zero,
      question_id: "",
      rating: or_default(e.rating, -1),
      rating_scale: or_default(e.rating_scale, 0),
      sentiment_value: s(e.sentiment_value),
      sentiment_score: e.sentiment_score,
      text: s(e.message),
      tags: or_default(e.tags, []),
      ai_conversation_id: s(e.ai_conversation_id),
      ai_message_id: s(e.ai_message_id),
      estimated: estimated(e.source),
      confidence: or_default(e.metadata["confidence"], 0) / 1,
      attachment_keys: List.wrap(e.screenshot_key),
      properties: Jason.encode!(props),
      received_at: e.inserted_at,
      retention_days: retention
    }
  end

  defp texts_row(e, at, retention) do
    %{
      env_id: bin(e.env_id),
      ts: at,
      feedback_id: bin(e.id),
      user_id: bin(e.user_id),
      app_user_id: s(e.app_user_id),
      anonymous_id: s(e.anonymous_id),
      kind: e.kind,
      rating: e.rating,
      source: e.source,
      sentiment_value: s(e.sentiment_value),
      sentiment_score: e.sentiment_score,
      message: s(e.message),
      embedding_model: "",
      embedding: [],
      version: DateTime.to_unix(e.updated_at),
      retention_days: retention
    }
  end

  defp insert(table, cols, row, opts) do
    names = Enum.map(cols, fn {c, _} -> Atom.to_string(c) end)
    types = Enum.map(cols, &elem(&1, 1))
    data = Ch.RowBinary.encode_rows([for({c, _} <- cols, do: Map.fetch!(row, c))], types)
    settings = if table == "feedback", do: [input_format_binary_read_json_as_string: 1], else: []

    Ket.CH.insert_rowbinary(db(opts) <> "." <> table, names, data,
      conn: cfg(opts, :conn) || Ket.CH.Write,
      settings: settings
    )
  end

  defp s(v), do: v || ""
  defp or_default(nil, d), do: d
  defp or_default(v, _d), do: v
  defp estimated("estimated"), do: 1
  defp estimated(_), do: 0

  defp bin(nil), do: @zero

  defp bin(id) do
    {:ok, {_, b}} = Ket.ID.decode(id)
    b
  end

  defp uuid_bin(nil), do: @zero
  defp uuid_bin(u), do: Ecto.UUID.dump!(u)

  defp cfg(opts, key),
    do: opts[key] || Keyword.get(Application.get_env(:ket, Ket.Feedback, []), key)

  # the KET_CH_URL database; tests pass `database`
  defp db(opts) do
    db =
      cfg(opts, :database) ||
        case Application.get_env(:ket, :boot, [])
             |> Keyword.get(:ch_url)
             |> then(&(&1 && URI.parse(&1).path)) do
          p when p in [nil, "", "/"] -> "ket"
          p -> String.trim_leading(p, "/")
        end

    if db =~ ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/, do: db, else: "ket"
  end
end
