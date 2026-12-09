defmodule Ket.Feedback.Ingest do
  @moduledoc """
  The feedback edge path (06 §3.1, §3.2). `Ket.Crashes.Ingest` hands over the feedback items of an envelope on
  `/i/v1/envelope` and the Sentry routes (`accept/4`); Op `feedback.create` comes in through `submit/3`.

  Items: `ket.feedback` (06 §3.2), Sentry's `feedback` (an event with `contexts.feedback`: `message`,
  `contact_email`, `url`, `associated_event_id`) and its legacy `user_report` (`event_id`, `email`, `comments`).
  At most 10 per envelope (more: `too_many_feedback`).

  Per item: feedback bucket (`Ket.Ingest.RateLimit.check_feedback/2`: 10/min per anonymous or app user id, 100/s
  per env) → validation (kind in the configured kinds, `sentiment` resolved against the effective options and
  frozen as value/label/score, `rating` within `rating_scale` 2..10, `message` cut at 10,000 characters, `metadata`
  ≤ 4 KiB, `source` a project feedback-source registry key other than `estimated`) → consent (identifiers are
  stripped when `analytics` is denied, unless the user typed an email) → the screenshot (the attachment item the
  item names in `screenshot_attachment`, or for Sentry feedback the envelope's first image attachment; PNG, JPEG or
  WebP by magic bytes, ≤ 5 MiB) to `Ket.Storage` kind `feedback-media` → the email encrypted with `Ket.Vault`
  (bound to the row id) → one transaction: the `feedback` row and its `Ket.Feedback.Jobs.Submitted` job (hook,
  ClickHouse mirror, `$feedback`, webhook). The row id is always minted here (UUIDv7, so the inbox is
  chronological); the client's `feedback_id` (Sentry: `event_id`) is only `client_key`, unique per env
  (`ON CONFLICT DO NOTHING`, so a retry is a duplicate that returns the stored id).

  Text fields lose NUL bytes (Postgres refuses them in text and jsonb; metadata holding one is refused), `url`
  keeps only absolute http(s) URLs, `email` must look like an address. Edge items obey the widget config:
  `email_field: false` drops the email, `screenshots: false` drops the attachment (`screenshot_dropped`).

  Crash dialog (06 §3.1): an item linked to a crash (`links.crash_id`, a Sentry `associated_event_id` or
  `user_report.event_id`), or sent in the same envelope as a crash, gets `crash_id` and source `crash_dialog`.

  An erased or objecting data subject's item (`Ket.Compliance.Suppression.drop?/4`, 06 §5.6.5) is acknowledged and
  dropped (warning `dsr_suppressed`).

  Seam: PII scrubbing of `message` (`Ket.Compliance.PII.scrub/3`, 06 §5.4.2, #93) does not exist yet; it goes in
  `protect/2`. Client binding of keys does not exist: `client_id` is nil.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.Compliance.Suppression
  alias Ket.Error
  alias Ket.Feedback.{Entry, Sentiment, Settings, Surveys}
  alias Ket.Feedback.Jobs.Submitted
  alias Ket.Ingest.{RateLimit, Tail}
  alias Ket.{Repo, Tenancy}

  require Logger

  @max_items 10
  @max_message 10_000
  @max_metadata 4_096
  # 20 open-text answers of 2,000 characters (up to 4 bytes each), plus the client's 4 KiB
  @max_survey_metadata 196_608
  @max_screenshot 5 * 1024 * 1024
  @types ~w(ket.feedback feedback user_report)

  @doc "The envelope item types this path takes."
  def types, do: @types

  @typedoc """
  `keep_ids?` (consent kept identifiers), `user_tokens` (Ket user tokens of the request and envelope header),
  `crash_id` (the event id of a crash in the same envelope, or nil), `attachments` (the envelope's spooled
  attachment items: `%{headers, ref: %{path, size}}`).
  """
  @type ctx :: %{
          keep_ids?: boolean(),
          user_tokens: [String.t() | nil],
          crash_id: String.t() | nil,
          attachments: [map()]
        }

  @doc """
  Accepts the feedback `items` of one envelope for `auth` (`%{kind, env_id}`). Returns `{results, used, warnings}`:
  one `{:ok, %{id, duplicate}}` or `{:error, %Ket.Error{}}` per item, the attachment items taken as screenshots
  (uploaded: the caller deletes their spool files) and warning counts.
  """
  @spec accept(map(), [map()], ctx()) :: {[{:ok, map()} | {:error, Error.t()}], [map()], map()}
  def accept(auth, items, ctx) do
    {now, over} = Enum.split(items, @max_items)
    warnings = if over == [], do: %{}, else: %{too_many_feedback: length(over)}

    case Settings.for_env(auth.env_id) do
      nil ->
        {Enum.map(now, fn _ -> {:error, Error.new(:not_found, "no such environment")} end), [],
         warnings}

      cfg ->
        {rs, used, w} = Enum.reduce(now, {[], [], warnings}, &step(auth, &1, cfg, ctx, &2))
        {Enum.reverse(rs), used, w}
    end
  end

  defp step(auth, item, cfg, ctx, {rs, used, w}) do
    {r, att, w2} = one(auth, item, cfg, ctx)
    {[r | rs], att ++ used, Map.merge(w, w2, fn _, a, b -> a + b end)}
  end

  defp one(auth, %{type: type, payload: payload}, cfg, ctx) do
    with {:ok, %{} = json} <- decode(payload),
         {:ok, f} <- normalize(type, json, ctx),
         :ok <- rate(auth.env_id, f),
         {:ok, row} <- build(f, cfg, auth.kind == :sk),
         :ok <- suppression(auth.env_id, row) do
      row = row |> widget(cfg) |> protect(ctx.keep_ids?)
      row = %{row | identity_verified: verified?(auth, row, ctx.user_tokens)}
      {row, used, w} = screenshot(row, f, cfg, ctx.attachments)
      result = submit(row, cfg)
      orphan(row, result)
      {result, used, w}
    else
      {:error, %Error{}} = e ->
        {e, [], %{}}

      {:suppressed, id} ->
        {{:ok, %{id: id, duplicate: false}}, [], %{dsr_suppressed: 1}}

      _ ->
        {{:error, Error.new(:invalid_input, "the feedback item is not a JSON object")}, [], %{}}
    end
  end

  # 06 §5.6.5: an erased or objecting subject's feedback is accepted and dropped (warning `dsr_suppressed`)
  defp suppression(env_id, row) do
    ts = DateTime.to_unix(row.inserted_at, :millisecond)

    if Suppression.drop?(env_id, ts, row.anonymous_id, row.app_user_id),
      do: {:suppressed, row.id},
      else: :ok
  end

  defp decode(payload) do
    Jason.decode(payload)
  rescue
    _ -> :error
  end

  defp rate(env_id, f) do
    case RateLimit.check_feedback(env_id, f.anonymous_id || f.app_user_id) do
      :ok ->
        :ok

      {:error, secs} ->
        {:error, Error.new(:rate_limited, "feedback rate limit exceeded", %{retry_after: secs})}
    end
  end

  # -- the three item shapes to one field map

  @doc false
  def normalize("ket.feedback", j, ctx) do
    user = map(j["user"])
    links = map(j["links"])
    ai = map(links["ai"])
    crash = uuid(links["crash_id"]) || ctx.crash_id

    meta =
      map(j["metadata"])
      |> put_new("$release", str(j["release"], 200))
      |> put_new("$client", str(j["client"], 64))

    {:ok,
     %{
       id: uuid(j["feedback_id"]),
       kind: str(j["kind"], 32),
       sentiment: str(j["sentiment"], 32),
       rating: j["rating"],
       rating_scale: j["rating_scale"],
       message: text(j["message"]),
       email: str(j["email"], 254),
       url: str(j["url"], 2048),
       session_id: uuid(j["session_id"]),
       app_user_id: str(user["app_user_id"], 200),
       anonymous_id: str(user["anonymous_id"], 200),
       crash_id: crash,
       event_id: uuid(links["event_id"]),
       ai_conversation_id: prefixed(ai["conversation_id"], "cnv"),
       ai_message_id: prefixed(ai["message_id"], "msg"),
       ai_request_id: prefixed(ai["ai_request_id"], "air"),
       screenshot: str(j["screenshot_attachment"], 200),
       metadata: meta,
       source: str(j["source"], 32) || if(crash, do: "crash_dialog")
     }}
  end

  def normalize("feedback", j, ctx) do
    fb = map(map(j["contexts"])["feedback"])
    user = map(j["user"])
    crash = uuid(fb["associated_event_id"]) || ctx.crash_id

    {:ok,
     sentry(%{
       id: uuid(j["event_id"]),
       message: text(fb["message"]),
       email: str(fb["contact_email"], 254) || str(user["email"], 254),
       url: str(fb["url"], 2048),
       app_user_id: str(user["id"], 200),
       crash_id: crash,
       screenshot: :image,
       metadata: %{} |> put_new("$release", str(j["release"], 200)),
       source: if(crash, do: "crash_dialog", else: "widget")
     })}
  end

  def normalize("user_report", j, ctx) do
    crash = uuid(j["event_id"]) || ctx.crash_id

    # one report per crash, as in Sentry: the crash's event id doubles as the client key (a retry dedupes)
    {:ok,
     sentry(%{
       id: crash,
       message: text(j["comments"]),
       email: str(j["email"], 254),
       crash_id: crash,
       source: "crash_dialog"
     })}
  end

  defp sentry(f) do
    Map.merge(
      %{
        kind: nil,
        sentiment: nil,
        rating: nil,
        rating_scale: nil,
        url: nil,
        session_id: nil,
        app_user_id: nil,
        anonymous_id: nil,
        event_id: nil,
        ai_conversation_id: nil,
        ai_message_id: nil,
        ai_request_id: nil,
        screenshot: nil,
        metadata: %{}
      },
      f
    )
  end

  # -- validation and the row

  @doc """
  The `feedback` row of field map `f` under the env's effective settings `cfg` (`Settings.for_env/1`).
  `server?`: a secret-key or member caller (identity verified).
  """
  @spec build(map(), map(), boolean()) :: {:ok, map()} | {:error, Error.t()}
  def build(f, cfg, server? \\ false) do
    env = cfg["env"]
    kinds = cfg["kinds"]

    with {:ok, kind} <- kind(f.kind, kinds),
         {:ok, source} <- source(f.source, cfg["project"]),
         # the client's own metadata keeps the 4 KiB bound; checked survey answers get their own
         :ok <- metadata(without_answers(f.metadata), @max_metadata),
         {:ok, f, scfg} <- Surveys.response(f, source, cfg),
         {:ok, sentiment} <- sentiment(f.sentiment, scfg),
         {:ok, {rating, scale}} <- rating(f.rating, f.rating_scale),
         :ok <-
           metadata(
             f.metadata,
             if(source == "survey", do: @max_survey_metadata, else: @max_metadata)
           ) do
      id = Ket.ID.generate("fbk")
      now = DateTime.utc_now()
      {sv, sl, ss} = sentiment || {nil, nil, nil}

      {:ok,
       %{
         id: id,
         env_id: env.id,
         client_id: nil,
         client_key: f.id,
         source: source,
         kind: kind,
         rating: rating,
         rating_scale: scale,
         sentiment_value: sv,
         sentiment_label: sl,
         sentiment_score: ss,
         estimated_score: nil,
         message: clean(f.message),
         email: email(clean(f.email)),
         contact_email: nil,
         url: http_url(f.url),
         user_id: user_id(env.id, clean(f.anonymous_id), clean(f.app_user_id)),
         app_user_id: clean(f.app_user_id),
         anonymous_id: clean(f.anonymous_id),
         session_id: f.session_id,
         identity_verified: server?,
         crash_id: f.crash_id,
         event_id: f.event_id,
         ai_conversation_id: f.ai_conversation_id,
         ai_message_id: f.ai_message_id,
         ai_request_id: f.ai_request_id,
         screenshot_key: nil,
         metadata: f.metadata,
         survey_id: Map.get(f, :survey_id),
         tags: [],
         inserted_at: now,
         updated_at: now
       }}
    end
  end

  defp kind(nil, kinds), do: {:ok, if("other" in kinds, do: "other", else: hd(kinds))}

  defp kind(k, kinds) do
    if k in kinds,
      do: {:ok, k},
      else: {:error, Error.new(:invalid_input, "unknown kind #{inspect(k)}", %{reason: "kind"})}
  end

  defp sentiment(nil, _cfg), do: {:ok, nil}

  defp sentiment(v, cfg), do: Sentiment.resolve(v, cfg["sentiment_options"], cfg["removed"])

  defp rating(nil, _), do: {:ok, {nil, nil}}

  defp rating(r, scale) when is_integer(r) do
    scale = scale || 5

    if is_integer(scale) and scale in 2..10 and r in 0..scale,
      do: {:ok, {r, scale}},
      else:
        {:error,
         Error.new(:invalid_input, "rating must be 0..rating_scale (2..10)", %{reason: "rating"})}
  end

  defp rating(_, _),
    do: {:error, Error.new(:invalid_input, "rating must be an integer", %{reason: "rating"})}

  defp source(nil, _project), do: {:ok, "api"}
  defp source("estimated", _project), do: invalid_source("estimated")

  defp source(s, project) do
    keys =
      for r <- Tenancy.list_registries(project.id, :feedback_source),
          r.archived_at == nil,
          do: r.key

    if s in keys, do: {:ok, s}, else: invalid_source(s)
  end

  defp invalid_source(s),
    do:
      {:error,
       Error.new(:invalid_input, "unknown feedback source #{inspect(s)}", %{reason: "source"})}

  # checked survey answers and the import record of a form response (`Ket.Feedback.Imports`) have their own bounds
  defp without_answers(%{} = m), do: Map.drop(m, ["answers", "import"])
  defp without_answers(m), do: m

  defp metadata(m, max) do
    json = Jason.encode!(m)

    cond do
      byte_size(json) > max ->
        {:error,
         Error.new(:invalid_input, "metadata is over #{div(max, 1_024)} KiB", %{
           reason: "metadata"
         })}

      # Jason writes a NUL as the escape `\u0000`
      String.contains?(json, ~S(\u0000)) ->
        {:error, Error.new(:invalid_input, "metadata holds a NUL byte", %{reason: "metadata"})}

      true ->
        :ok
    end
  end

  # Postgres refuses NUL in text columns
  defp clean(nil), do: nil

  defp clean(v) do
    case String.replace(v, <<0>>, "") do
      "" -> nil
      v -> v
    end
  end

  defp http_url(nil), do: nil

  defp http_url(u) do
    case URI.parse(u) do
      %URI{scheme: s, host: h} when s in ["http", "https"] and is_binary(h) and h != "" -> u
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp email(e) when is_binary(e), do: if(e =~ ~r/\A[^@\s]+@[^@\s]+\z/, do: e)
  defp email(_), do: nil

  # the widget config (06 §3.6) binds edge items too: a disabled email field keeps no email
  defp widget(row, %{"email_field" => false}), do: %{row | email: nil}
  defp widget(row, _cfg), do: row

  # 06 §3.2: user-initiated, so allowed under `necessary`; identifiers go when analytics is denied, unless the user
  # typed an email. Seam: Ket.Compliance.PII.scrub/3 of `message` (#93) runs here.
  defp protect(row, true), do: row
  defp protect(%{email: e} = row, false) when is_binary(e), do: row

  defp protect(row, false),
    do: %{row | app_user_id: nil, anonymous_id: nil, session_id: nil, user_id: nil}

  # 01 §4.7: sk traffic, or a valid Ket user token naming the app user
  defp verified?(%{kind: :sk}, _row, _tokens), do: true

  defp verified?(auth, %{app_user_id: app}, tokens) when is_binary(app) do
    Enum.any?(tokens, fn
      t when is_binary(t) -> Ket.Keys.verify_user_token(auth.env_id, t) == {:ok, app}
      _ -> false
    end)
  end

  defp verified?(_auth, _row, _tokens), do: false

  # -- the screenshot

  defp screenshot(row, %{screenshot: nil}, _cfg, _atts), do: {row, [], %{}}

  defp screenshot(row, f, %{"screenshots" => false}, atts) do
    case pick(f.screenshot, atts) do
      nil -> {row, [], %{}}
      att -> {row, [att], %{screenshot_dropped: 1}}
    end
  end

  defp screenshot(row, f, cfg, atts) do
    case pick(f.screenshot, atts) do
      nil ->
        {row, [], %{}}

      att ->
        case upload(row, att, cfg) do
          {:ok, key} -> {%{row | screenshot_key: key}, [att], %{}}
          :error -> {row, [att], %{screenshot_dropped: 1}}
        end
    end
  end

  defp pick(:image, atts),
    do:
      Enum.find(atts, fn %{headers: h} ->
        ct = h["content_type"]
        name = h["filename"]

        (is_binary(ct) and String.starts_with?(ct, "image/")) or
          (is_binary(name) and Path.extname(name) in ~w(.png .jpg .jpeg .webp))
      end)

  defp pick(name, atts), do: Enum.find(atts, &(&1.headers["filename"] == name))

  defp upload(row, %{ref: %{path: path, size: size}}, cfg) when size <= @max_screenshot do
    with {:ok, data} <- read_spooled(path),
         {:ok, ext} <- image(data),
         ids = %{org_id: cfg["project"].org_id, project_id: cfg["project"].id, env_id: row.env_id},
         key = Ket.Storage.key(ids, "feedback-media", row.id, ext),
         {:ok, _} <- Ket.Storage.put(key, data) do
      {:ok, key}
    else
      _ -> :error
    end
  end

  defp upload(_row, _att, _cfg), do: :error

  # the path is a server-generated spool file of this request (`Ket.Crashes.Spool`), never client input
  # sobelow_skip ["Traversal.FileModule"]
  defp read_spooled(path), do: File.read(path)

  @doc false
  def image(<<0x89, "PNG", _::binary>>), do: {:ok, "png"}
  def image(<<0xFF, 0xD8, 0xFF, _::binary>>), do: {:ok, "jpg"}
  def image(<<"RIFF", _::32, "WEBP", _::binary>>), do: {:ok, "webp"}
  def image(_), do: :error

  # -- the write

  @doc """
  Inserts `row` (a `build/3` row; `email` is encrypted here) and its `Submitted` job in one transaction.
  `{:ok, %{id, duplicate}}`; a duplicate id writes nothing.
  """
  @spec submit(map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def submit(row, _cfg) do
    case stored_id(row) do
      nil -> write(row)
      id -> {:ok, %{id: id, duplicate: true}}
    end
  rescue
    e in DBConnection.ConnectionError ->
      Logger.warning("feedback write failed: #{Exception.message(e)}")
      {:error, Error.new(:unavailable, "feedback store unavailable", %{retry_after: 5})}
  end

  # the stored row of the same client key in the same env
  defp stored_id(%{client_key: nil}), do: nil

  defp stored_id(row),
    do:
      Repo.one(
        from(e in Entry,
          where: e.env_id == ^row.env_id and e.client_key == ^row.client_key,
          select: e.id
        )
      )

  defp write(row) do
    fields = row |> encrypt_email() |> Map.delete(:email)

    case Repo.transact(fn -> insert(fields) end) do
      {:ok, false} ->
        tail(fields)
        {:ok, %{id: row.id, duplicate: false}}

      {:ok, true} ->
        {:ok, %{id: stored_id(row), duplicate: true}}

      {:error, _} ->
        {:error, Error.new(:unavailable, "feedback store unavailable", %{retry_after: 5})}
    end
  end

  # the row and its job, or nothing for an id already stored: `{:ok, duplicate?}`
  defp insert(fields) do
    case Repo.insert_all(Entry, [fields],
           on_conflict: :nothing,
           conflict_target: [:env_id, :client_key]
         ) do
      {1, _} ->
        {:ok, _} = Oban.insert(Submitted.new(%{id: fields.id}))
        {:ok, false}

      {0, _} ->
        {:ok, true}
    end
  end

  # a screenshot uploaded for a row that was not stored (duplicate or failed write) is deleted
  defp orphan(%{screenshot_key: nil}, _result), do: :ok
  defp orphan(_row, {:ok, %{duplicate: false}}), do: :ok
  defp orphan(row, _result), do: Ket.Storage.delete(row.screenshot_key)

  # the live tail's feedback stream (02 §6.9): nothing happens unless someone watches
  defp tail(row), do: Tail.publish_rows(row.env_id, "feedback", [tail_row(row)])

  defp tail_row(row),
    do: %{
      id: row.id,
      ts: DateTime.to_iso8601(row.inserted_at),
      source: row.source,
      kind: row.kind,
      sentiment_value: row.sentiment_value,
      rating: row.rating,
      message: row.message && String.slice(row.message, 0, 500),
      crash_id: row.crash_id,
      has_screenshot: row.screenshot_key != nil
    }

  defp encrypt_email(%{email: nil} = row), do: row

  defp encrypt_email(row) do
    case Ket.Vault.encrypt(row.email, "feedback:" <> row.id) do
      {:ok, ct, _kid} ->
        %{row | contact_email: ct}

      {:error, reason} ->
        Logger.warning("feedback email dropped: no encryption key (#{inspect(reason)})")
        row
    end
  end

  # -- helpers

  defp map(%{} = m), do: m
  defp map(_), do: %{}

  defp put_new(m, _k, nil), do: m
  defp put_new(m, k, v), do: Map.put_new(m, k, v)

  defp str(v, max) when is_binary(v), do: v |> clean() |> then(&(&1 && String.slice(&1, 0, max)))
  defp str(_, _), do: nil

  defp text(v), do: str(v, @max_message)

  @doc false
  # a dashed UUID, 32 hex digits or a prefixed id (`crs_…`) to the dashed UUID; anything else is nil
  def uuid(v) when is_binary(v) and byte_size(v) <= 64 do
    hex = v |> String.downcase() |> String.replace("-", "")

    cond do
      byte_size(hex) == 32 and hex =~ ~r/\A[0-9a-f]{32}\z/ ->
        Ecto.UUID.load!(Base.decode16!(hex, case: :lower))

      match?({:ok, {_, _}}, Ket.ID.decode(v)) ->
        {:ok, {_, bin}} = Ket.ID.decode(v)
        Ecto.UUID.load!(bin)

      true ->
        nil
    end
  end

  def uuid(_), do: nil

  # `prefix_…`, or a plain UUID re-encoded with `prefix`
  defp prefixed(v, prefix) when is_binary(v) do
    case Ket.ID.decode(v, prefix) do
      {:ok, _} -> v
      _ -> if u = uuid(v), do: Ket.ID.encode(prefix, Ecto.UUID.dump!(u))
    end
  end

  defp prefixed(_, _), do: nil

  defp user_id(_env_id, nil, nil), do: nil

  defp user_id(env_id, _anon, app) when is_binary(app),
    do: Ket.ID.derive_user(env_id, :app_user, app)

  defp user_id(env_id, anon, nil), do: Ket.ID.derive_user(env_id, :anonymous, anon)

  @doc """
  Accepts one feedback field map from a server caller (Op `feedback.create`, the form imports): no rate limit.
  `opts`: `verified` (the identity is proven, default true), `at` (the row's time instead of now: an imported
  response's submit time), `with_row` (the result also carries the built `row`).
  """
  @spec create(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def create(env_id, f, opts \\ []) do
    case Settings.for_env(env_id) do
      nil ->
        {:error, Error.new(:not_found, "no such environment")}

      cfg ->
        base = %{id: nil, message: nil, email: nil, crash_id: nil, source: nil}
        f = Map.merge(sentry(base), f)

        with {:ok, row} <- build(f, cfg, Keyword.get(opts, :verified, true)),
             row = at(row, opts[:at]),
             {:ok, result} <- submit(row, cfg) do
          {:ok, if(opts[:with_row], do: Map.put(result, :row, row), else: result)}
        end
    end
  end

  defp at(row, %DateTime{} = t) do
    t = %{t | microsecond: {elem(t.microsecond, 0), 6}}
    %{row | inserted_at: t, updated_at: t}
  end

  defp at(row, _), do: row
end
