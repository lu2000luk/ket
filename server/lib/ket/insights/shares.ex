defmodule Ket.Insights.Shares do
  @moduledoc """
  Public read-only links and iframe embeds of a dashboard or a saved insight (`share_links`, `shl_` ids; 08 §2.14,
  OD-15). Viewers are not members: the token (`ket_shr_<43 base62>`, shown once, stored as its SHA-256) is their
  only credential, and they can only run the target's stored queries.

  - `mode` `link` is a standalone page (`frame-ancestors 'none'`); `embed` may be framed by `allowed_origins`
    (`frame_ancestors/1`). An embed created with `signed: true` gets an HMAC key (shown once, kept as a
    `Ket.Vault` envelope): its URLs must carry `exp` (unix seconds, ≤ now + 24 h), optional `filters`
    (base64url JSON) and `sig` = base64url HMAC-SHA256(key, "<token>.<exp>.<filters>") (`verify/3`); the signed
    filters are added to `locked_filters`.
  - `locked_filters` (AST filters) are ANDed into every query the share runs, server side.
  - Unknown, expired and revoked tokens are all `not_found` (no oracle).
  - `last_viewed_at` is written at most once per minute; at most 4 queries of one share run at once (`slot/3`).
  - `allow_export` (default off) lets viewers download files of the shared target in `export_formats` (any of
    `csv xlsx png pdf`, default `csv png`; 15 §6.9): `shares.export`, always masked, 4 renders at once per share.
  """
  use Ket.ID.Schema, prefix: "shl"

  import Ecto.Query, only: [from: 2, select: 3]

  alias Ket.{Error, Repo}
  alias Ket.Insights.{Dashboards, Saved}
  alias Ket.Query.{Ast, Filter, Limits}

  @type t :: %__MODULE__{}

  @alphabet "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
  @prefix "ket_shr_"
  @max_days 365
  @max_exp_secs 24 * 3600
  @max_concurrent 4
  @max_filters 20
  @export_formats ~w(csv xlsx png pdf)
  # CSP source syntax: `*`, or http(s)://host[:port] with an optional leading `*.`; no char that breaks the header
  @origin ~r/\A(?:\*|https?:\/\/(?:(?:\*\.)?[a-z0-9-]+(?:\.[a-z0-9-]+)*|\[[0-9a-f:.]+\])(?::\d{1,5})?)\z/i
  @ranges %{"1h" => 1, "24h" => 24, "7d" => 168, "30d" => 720, "90d" => 2160}

  schema "share_links" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :target_type, :string
    field :target_id, :string
    field :mode, :string
    field :token_hash, :binary, redact: true
    field :token_hint, :string
    field :embed_secret_enc, :binary, redact: true
    field :allowed_origins, Ket.Types.JSON, default: []
    field :locked_filters, Ket.Types.JSON, default: []
    field :max_range_days, :integer, default: 90
    field :label, :string
    field :expires_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    field :created_by, :string
    field :last_viewed_at, :utc_datetime_usec
    field :allow_export, :boolean, default: false
    field :export_formats, Ket.Types.JSON, default: ["csv", "png"]
    timestamps(updated_at: false)
  end

  @doc "The file formats a share may allow (`export_formats`)."
  def export_formats, do: @export_formats

  @doc "The range presets a viewer can pick (hours each)."
  def ranges, do: @ranges

  @doc "`active`, `expired` or `revoked` at `now`."
  @spec status(t, DateTime.t()) :: String.t()
  def status(s, now \\ DateTime.utc_now()) do
    cond do
      s.revoked_at -> "revoked"
      DateTime.compare(s.expires_at, now) != :gt -> "expired"
      true -> "active"
    end
  end

  @doc """
  Creates a share of `target_type` `target_id` in the environment `target` (`%{org_id, project_id, env_id}`).
  `attrs`: `mode`, `expires_in_days` (1..365, default 30), `allowed_origins`, `locked_filters`, `max_range_days`,
  `label`, `signed`, `allow_export`, `export_formats`. Returns the share, the token and (signed embeds) the HMAC
  key: both are never shown again.
  """
  @spec create(map, map, String.t()) ::
          {:ok, t, String.t(), String.t() | nil} | {:error, Error.t()}
  def create(target, attrs, created_by) do
    token = @prefix <> random(43)
    mode = attrs[:mode] || "link"
    secret = if mode == "embed" and attrs[:signed], do: random(43)

    with :ok <- shareable(target.project_id, attrs.target_type, attrs.target_id),
         {:ok, origins} <- origins(mode, attrs[:allowed_origins] || []),
         {:ok, filters} <- filters(attrs[:locked_filters] || []),
         {:ok, formats} <- formats(attrs[:export_formats]),
         {:ok, enc} <- seal(secret, token),
         {:ok, s} <-
           Repo.insert(%__MODULE__{
             org_id: target.org_id,
             project_id: target.project_id,
             env_id: target.env_id,
             target_type: attrs.target_type,
             target_id: attrs.target_id,
             mode: mode,
             token_hash: hash(token),
             token_hint: String.slice(token, -4, 4),
             embed_secret_enc: enc,
             allowed_origins: origins,
             locked_filters: filters,
             max_range_days: attrs[:max_range_days] || 90,
             label: attrs[:label],
             allow_export: attrs[:allow_export] == true,
             export_formats: formats,
             expires_at: expiry(attrs[:expires_in_days]),
             created_by: created_by
           }) do
      {:ok, s, token, secret}
    end
  end

  defp expiry(days),
    do: DateTime.add(DateTime.utc_now(), min(days || 30, @max_days) * 86_400, :second)

  # SQL cannot be shared (08 §2.14: raw rows cannot be masked, OD-26); dashboards may hold SQL tiles, which stay blank
  defp shareable(project_id, "dashboard", id) do
    with {:ok, _} <- Dashboards.get(project_id, id), do: :ok
  end

  defp shareable(project_id, "insight", id) do
    case Saved.get(project_id, id) do
      {:ok, %{query: %{"kind" => "sql"}}} ->
        {:error, Error.new(:invalid_input, "SQL insights cannot be shared publicly")}

      {:ok, _} ->
        :ok

      e ->
        e
    end
  end

  defp formats(nil), do: {:ok, ["csv", "png"]}

  defp formats(list) when is_list(list) do
    list = Enum.uniq(list)

    if list != [] and Enum.all?(list, &(&1 in @export_formats)),
      do: {:ok, Enum.filter(@export_formats, &(&1 in list))},
      else:
        {:error,
         Error.new(
           :invalid_input,
           "export_formats: one or more of #{Enum.join(@export_formats, ", ")}"
         )}
  end

  defp origins("link", []), do: {:ok, []}

  defp origins("link", _),
    do: {:error, Error.new(:invalid_input, "allowed_origins is for embeds only")}

  defp origins("embed", list) do
    list = Enum.uniq(list)

    # an embed with no origin could never be framed (`frame-ancestors 'none'`)
    if length(list) in 1..20 and Enum.all?(list, &origin?/1),
      do: {:ok, list},
      else:
        {:error,
         Error.new(
           :invalid_input,
           "allowed_origins: 1 to 20 origins like https://app.example.com, https://*.example.com or *"
         )}
  end

  @doc "Whether `o` is `*` (any site), an origin `scheme://host[:port]` or `scheme://*.domain` (http(s), no path)."
  def origin?(o) when is_binary(o), do: Regex.match?(@origin, o)

  def origin?(_), do: false

  @doc """
  Normalizes filters given as an AST filter list, or as an object `{prop => value}` (each an `eq` filter on the
  event property), and validates them as the query planner would, so a bad one fails here and not on every view.
  """
  @spec filters(term) :: {:ok, [map]} | {:error, Error.t()}
  def filters(%{} = map) when not is_struct(map),
    do:
      filters(
        Enum.map(map, fn {k, v} ->
          %{"scope" => "event", "prop" => to_string(k), "op" => "eq", "value" => v}
        end)
      )

  def filters(list) when is_list(list) do
    list = Enum.map(list, &stringify/1)

    cond do
      length(list) > @max_filters ->
        {:error, Error.new(:invalid_input, "filters: up to #{@max_filters} filter objects")}

      bad = Enum.find_value(list, &filter_error/1) ->
        {:error, bad}

      true ->
        {:ok, list}
    end
  end

  def filters(_), do: {:error, Error.new(:invalid_input, "filters must be a list or an object")}

  # nil when `f` is a valid AST filter, else the error
  defp filter_error(f) do
    with {:ok, cast} <- OpenApiSpex.cast_value(f, Ast.Filter.schema()),
         {:ok, _} <- Filter.check(cast, Limits.defaults()) do
      nil
    else
      {:error, %Error{} = e} -> %{e | message: "filters: " <> e.message}
      {:error, _} -> Error.new(:invalid_input, "filters: each needs a scope, an op and a prop")
    end
  end

  defp stringify(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(other), do: other

  defp seal(nil, _token), do: {:ok, nil}

  defp seal(secret, token) do
    case Ket.Vault.encrypt(secret, aad(token)) do
      {:ok, env, _kid} ->
        {:ok, env}

      {:error, _} ->
        {:error, Error.new(:unavailable, "the vault has no key to protect the embed secret")}
    end
  end

  # bound to the token's hash: an envelope copied to another row does not open
  defp aad(token), do: "share_links:" <> Base.encode16(hash(token), case: :lower)

  @doc """
  One page of the org's shares, newest first, and the count of matches; `opts`: `env_id`, `project_id`,
  `target_id`, `mode`, `status` (active, expired, revoked), `include_revoked`, `q` (label or target name), `limit`,
  `after`.
  """
  @spec page(String.t(), keyword) ::
          {:ok, {[t], String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def page(org_id, opts) do
    q = from(s in __MODULE__, where: s.org_id == ^org_id)
    q = if v = opts[:env_id], do: from(s in q, where: s.env_id == ^v), else: q
    q = if v = opts[:project_id], do: from(s in q, where: s.project_id == ^v), else: q
    q = if v = opts[:target_id], do: from(s in q, where: s.target_id == ^v), else: q
    q = if v = opts[:mode], do: from(s in q, where: s.mode == ^v), else: q

    q =
      if opts[:include_revoked] || opts[:status] == "revoked",
        do: q,
        else: from(s in q, where: is_nil(s.revoked_at))

    q
    |> by_status(opts[:status], DateTime.utc_now())
    |> search(org_id, opts[:q])
    |> Repo.Page.counted([desc: :inserted_at, desc: :id], opts[:limit], opts[:after])
  end

  defp by_status(q, "revoked", _now), do: from(s in q, where: not is_nil(s.revoked_at))

  defp by_status(q, "expired", now),
    do: from(s in q, where: is_nil(s.revoked_at) and s.expires_at <= ^now)

  defp by_status(q, "active", now),
    do: from(s in q, where: is_nil(s.revoked_at) and s.expires_at > ^now)

  defp by_status(q, _, _now), do: q

  # the label, or the name of the shared dashboard or insight in one of the org's projects; target_id is plain
  # text while the targets' ids are typed, so the matching ids are loaded first
  # shortcut: at most 1000 matching names per kind, enough for one org; a join per target type if that is hit
  defp search(q, org_id, text) when is_binary(text) and text != "" do
    projects = from(s in __MODULE__, where: s.org_id == ^org_id, select: s.project_id)

    names = fn schema ->
      Repo.all(
        from(r in Repo.Page.search(schema, [:name], text),
          where: is_nil(r.deleted_at) and r.project_id in subquery(projects),
          select: r.id,
          limit: 1000
        )
      )
    end

    ids = names.(Dashboards) ++ names.(Saved)
    labeled = Repo.Page.search(__MODULE__, [:label], text)

    from(s in q,
      where: s.id in subquery(select(labeled, [l], l.id)) or s.target_id in ^ids
    )
  end

  defp search(q, _org_id, _text), do: q

  @spec get(String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def get(org_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(__schema__(:type, :id), id),
         %__MODULE__{} = s <-
           Repo.one(from s in __MODULE__, where: s.id == ^id and s.org_id == ^org_id) do
      {:ok, s}
    else
      _ -> {:error, Error.new(:not_found, "share not found")}
    end
  end

  @doc "Revokes a share (every node: the token is read from the database on each view). Idempotent."
  @spec revoke(String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def revoke(org_id, id) do
    with {:ok, s} <- get(org_id, id) do
      if s.revoked_at,
        do: {:ok, s},
        else: s |> Ecto.Changeset.change(revoked_at: DateTime.utc_now()) |> Repo.update()
    end
  end

  @doc "The live share a token names; unknown, expired and revoked tokens are all `:error`."
  @spec authenticate(term) :: {:ok, t} | :error
  def authenticate(@prefix <> rest = token) when byte_size(rest) == 43 do
    now = DateTime.utc_now()

    case Repo.one(from s in __MODULE__, where: s.token_hash == ^hash(token)) do
      %__MODULE__{} = s -> if status(s, now) == "active", do: {:ok, s}, else: :error
      nil -> :error
    end
  end

  def authenticate(_), do: :error

  @doc """
  The signed-embed check (08 §2.14): a share with an embed key needs `exp` (≤ now + 24 h, not past) and `sig`
  over `"<token>.<exp>.<filters>"`; returns the extra filters of the signed `filters` param. Shares without a key
  ignore the params and add nothing.
  """
  @spec verify(t, String.t(), map, DateTime.t()) :: {:ok, [map]} | {:error, Error.t()}
  def verify(share, token, params, now \\ DateTime.utc_now())
  def verify(%__MODULE__{embed_secret_enc: nil}, _token, _params, _now), do: {:ok, []}

  def verify(share, token, params, now) do
    exp = params[:exp]
    f = params[:filters] || ""
    t = DateTime.to_unix(now)

    with true <- is_integer(exp) and is_binary(params[:sig]),
         true <- exp > t and exp <= t + @max_exp_secs,
         {:ok, key} <- Ket.Vault.decrypt(share.embed_secret_enc, aad(token)),
         true <- Plug.Crypto.secure_compare(sign(key, token, exp, f), params[:sig]) do
      decode_filters(f)
    else
      _ -> {:error, Error.new(:not_found, "share not found")}
    end
  end

  @doc "The signature of a signed embed URL (what the customer's backend computes)."
  @spec sign(String.t(), String.t(), integer, String.t()) :: String.t()
  def sign(key, token, exp, filters),
    do:
      :hmac
      |> :crypto.mac(:sha256, key, "#{token}.#{exp}.#{filters}")
      |> Base.url_encode64(padding: false)

  defp decode_filters(""), do: {:ok, []}

  defp decode_filters(f) do
    with {:ok, json} <- Base.url_decode64(f, padding: false),
         {:ok, value} <- Jason.decode(json),
         {:ok, list} <- filters(value) do
      {:ok, list}
    else
      _ -> {:error, Error.new(:invalid_input, "filters must be base64url JSON filters")}
    end
  end

  @doc "Records a view, at most once per minute per share."
  @spec touch(t) :: :ok
  def touch(%__MODULE__{} = s) do
    now = DateTime.utc_now()
    cutoff = DateTime.add(now, -60, :second)

    if is_nil(s.last_viewed_at) or DateTime.compare(s.last_viewed_at, cutoff) == :lt,
      do:
        Repo.update_all(
          from(x in __MODULE__,
            where: x.id == ^s.id and (is_nil(x.last_viewed_at) or x.last_viewed_at < ^cutoff)
          ),
          set: [last_viewed_at: now]
        )

    :ok
  end

  @doc "The CSP `frame-ancestors` directive the page of this share is served with."
  @spec frame_ancestors(t) :: String.t()
  def frame_ancestors(%__MODULE__{mode: "embed", allowed_origins: [_ | _] = o}),
    do: "frame-ancestors " <> Enum.join(o, " ")

  def frame_ancestors(_share), do: "frame-ancestors 'none'"

  @doc "The viewer's range: a preset within `max_range_days`, else the target's saved range (or 7d) when it fits."
  @spec range(t, String.t() | nil, String.t() | nil) :: {:ok, String.t()} | {:error, Error.t()}
  def range(share, wanted, saved) do
    pick = wanted || if(Map.has_key?(@ranges, saved), do: saved, else: "7d")

    cond do
      not Map.has_key?(@ranges, pick) ->
        {:error,
         Error.new(:invalid_input, "range must be one of #{Enum.join(Map.keys(@ranges), ", ")}")}

      @ranges[pick] <= share.max_range_days * 24 ->
        {:ok, pick}

      wanted ->
        {:error,
         Error.new(:invalid_input, "this share allows ranges up to #{share.max_range_days} days")}

      true ->
        {:ok, largest(share.max_range_days)}
    end
  end

  defp largest(days),
    do:
      @ranges
      |> Enum.filter(fn {_, h} -> h <= days * 24 end)
      |> Enum.max_by(&elem(&1, 1))
      |> elem(0)

  @doc """
  The AST a share runs for one stored insight: the range (relative to now), the interval (the dashboard's, else
  hour up to 48 h and day above), and `filters` (dashboard, locked and signed) ANDed with the insight's own; a stat
  tile of a trend also gets the previous period.
  """
  @spec query_for(map, map) :: map
  def query_for(q, %{range: range} = o) do
    q
    |> Map.delete("viz")
    |> Map.put("date_range", %{"from" => "-" <> range})
    |> interval(o[:interval] || if(@ranges[range] <= 48, do: "hour", else: "day"))
    |> add_filters(o[:filters] || [])
    |> compare(o[:compare])
  end

  defp interval(%{"kind" => k} = q, _i) when k in ["paths", "funnel_correlation"], do: q
  defp interval(q, i), do: Map.put(q, "interval", i)

  defp add_filters(q, []), do: q
  defp add_filters(q, fs), do: Map.put(q, "filters", (q["filters"] || []) ++ fs)

  defp compare(%{"kind" => "trends"} = q, true), do: Map.put(q, "compare", "previous_period")
  defp compare(q, _), do: q

  @doc """
  Runs `fun` in one of the share's #{@max_concurrent} slots of `kind` (`:share` for views, `:share_export` for
  file renders, counted apart); `rate_limited` when all are busy.
  """
  @spec slot(String.t(), atom, (-> result)) :: result | {:error, Error.t()} when result: term
  def slot(share_id, kind \\ :share, fun) do
    key = {kind, share_id}
    {:ok, _} = Registry.register(Ket.Insights.Slots, key, nil)

    try do
      if Registry.count_match(Ket.Insights.Slots, key, :_) <= @max_concurrent,
        do: fun.(),
        else:
          {:error,
           Error.new(:rate_limited, "too many requests of this share at once", %{retry_after: 1})}
    after
      Registry.unregister(Ket.Insights.Slots, key)
    end
  end

  defp hash(token), do: :crypto.hash(:sha256, token)

  # unbiased: bytes ≥ 248 (= 4 × 62) are dropped
  defp random(n) do
    s =
      for <<b <- :crypto.strong_rand_bytes(n * 2)>>, b < 248,
        into: "",
        do: <<:binary.at(@alphabet, rem(b, 62))>>

    if byte_size(s) >= n, do: binary_part(s, 0, n), else: random(n)
  end
end
