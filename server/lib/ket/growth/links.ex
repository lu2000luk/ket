defmodule Ket.Growth.Links do
  @moduledoc """
  Tracked short links (05 §14.2): `/l/<slug>` redirects (302) to `destination_url` with the link's UTM parameters
  added, until it expires or is archived (then 404). Each redirect emits `$link_click` (`link`, `slug` and the
  UTMs; the visitor is a cookieless daily id), which `stats/5` counts.

  As built (#119): a link has an `lnk_` id and a globally unique slug (7 random base62 chars, or a custom one of
  3-64 `[A-Za-z0-9_-]`), since `/l/<slug>` carries no env; links can be updated (name, destination, UTMs, expiry).
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Growth, Repo}
  alias Ket.Growth.Link

  @alphabet ~c"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
  @slug ~r/\A[A-Za-z0-9_-]{3,64}\z/
  @utm ~w(source medium campaign term content id)
  @tries 5

  @doc "A page of the env's links, newest first (`archived: true` includes archived ones)."
  @spec list(String.t(), map()) :: {:ok, {[Link.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, filters) do
    q = from(l in Link, where: l.env_id == ^env_id)
    q = if filters[:archived], do: q, else: from(l in q, where: is_nil(l.archived_at))
    Repo.Page.query(q, [desc: :id], filters[:limit], filters[:after])
  end

  @doc "One link of `env_id` by `lnk_` id or slug."
  @spec get(String.t(), String.t()) :: {:ok, Link.t()} | {:error, Error.t()}
  def get(env_id, id_or_slug) when is_binary(id_or_slug) do
    l =
      case Ket.ID.decode(id_or_slug, "lnk") do
        {:ok, _} -> Repo.get_by(Link, id: id_or_slug, env_id: env_id)
        _ -> Repo.get_by(Link, slug: id_or_slug, env_id: env_id)
      end

    if l, do: {:ok, l}, else: {:error, Error.new(:not_found, "no such link")}
  end

  def get(_env_id, _), do: {:error, Error.new(:not_found, "no such link")}

  @doc "Creates a link: `destination_url`, optional `slug`, `name`, `utm`, `expires_at`."
  @spec create(String.t(), map(), String.t()) :: {:ok, Link.t()} | {:error, Error.t()}
  def create(env_id, attrs, created_by) do
    with {:ok, fields} <- fields(attrs),
         :ok <-
           if(fields[:destination_url], do: :ok, else: invalid("destination_url is required")),
         {:ok, slug} <- custom_slug(attrs[:slug]) do
      row = struct(Link, Map.merge(fields, %{env_id: env_id, created_by: created_by}))
      insert(row, slug, if(slug, do: 1, else: @tries))
    end
  end

  defp custom_slug(nil), do: {:ok, nil}

  defp custom_slug(s) when is_binary(s) do
    if Regex.match?(@slug, s),
      do: {:ok, s},
      else: invalid("slug must match ^[A-Za-z0-9_-]{3,64}$")
  end

  defp custom_slug(_), do: invalid("slug must be a string")

  defp insert(_row, slug, 0) do
    if slug,
      do: {:error, Error.new(:conflict, "this slug is taken", %{reason: "slug"})},
      else: {:error, Error.new(:unavailable, "could not allocate a slug, retry")}
  end

  defp insert(row, slug, n) do
    %{row | slug: slug || new_slug()}
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:slug)
    |> Repo.insert()
    |> case do
      {:ok, l} -> {:ok, l}
      {:error, %Ecto.Changeset{}} -> insert(row, slug, n - 1)
    end
  end

  @doc "A fresh random slug: 7 base62 characters."
  def new_slug, do: for(_ <- 1..7, into: "", do: <<Enum.random(@alphabet)>>)

  @doc "Updates a link's `name`, `destination_url`, `utm` or `expires_at` (null clears name and expiry)."
  @spec update(String.t(), String.t(), map()) :: {:ok, {Link.t(), Link.t()}} | {:error, Error.t()}
  def update(env_id, id, attrs) do
    with {:ok, l} <- get(env_id, id),
         {:ok, fields} <- fields(Map.drop(attrs, [:slug])),
         {:ok, new} <- l |> Ecto.Changeset.change(fields) |> Repo.update() do
      Growth.forget(l.id)
      {:ok, {l, new}}
    end
  end

  @doc "Archives a link: its redirect stops. Idempotent."
  @spec archive(String.t(), String.t()) :: {:ok, {Link.t(), Link.t()}} | {:error, Error.t()}
  def archive(env_id, id) do
    with {:ok, l} <- get(env_id, id) do
      if l.archived_at do
        {:ok, {l, l}}
      else
        {:ok, new} = l |> Ecto.Changeset.change(archived_at: DateTime.utc_now()) |> Repo.update()
        Growth.forget(l.id)
        {:ok, {l, new}}
      end
    end
  end

  defp fields(attrs) do
    Enum.reduce_while(
      Map.take(attrs, [:name, :destination_url, :utm, :expires_at]),
      {:ok, %{}},
      fn {k, v}, {:ok, acc} ->
        case field(k, v) do
          {:ok, v} -> {:cont, {:ok, Map.put(acc, k, v)}}
          {:error, _} = e -> {:halt, e}
        end
      end
    )
  end

  defp field(k, nil) when k in [:name, :expires_at], do: {:ok, nil}
  defp field(:name, v) when is_binary(v) and byte_size(v) in 1..200, do: {:ok, v}

  defp field(:destination_url, v) when is_binary(v) and byte_size(v) <= 4096 do
    case URI.new(v) do
      {:ok, %URI{scheme: s, host: h}} when s in ["http", "https"] and is_binary(h) and h != "" ->
        {:ok, v}

      _ ->
        invalid("destination_url must be an http(s) URL")
    end
  end

  defp field(:utm, v) when is_map(v) do
    utm = Map.new(v, fn {k, x} -> {to_string(k), x} end)

    cond do
      Map.keys(utm) -- @utm != [] ->
        invalid("utm keys are #{Enum.join(@utm, ", ")}")

      Enum.any?(utm, fn {_, x} -> not is_binary(x) or byte_size(x) > 200 end) ->
        invalid("bad utm value")

      true ->
        {:ok, Map.reject(utm, fn {_, x} -> x == "" end)}
    end
  end

  defp field(:expires_at, %DateTime{} = v), do: {:ok, v}

  defp field(:expires_at, v) when is_binary(v) do
    case DateTime.from_iso8601(v) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> invalid("expires_at must be an ISO 8601 time")
    end
  end

  defp field(k, _v), do: invalid("invalid #{k}")

  @doc "A link's API form (`url` is the short URL, under the env's own redirector when `settings` name one)."
  def render(%Link{} = l, settings \\ nil) do
    %{
      id: l.id,
      env_id: l.env_id,
      slug: l.slug,
      url: Growth.Redirects.short_url(settings, :link, l.slug),
      name: l.name,
      destination_url: l.destination_url,
      utm: l.utm || %{},
      target: target(l),
      created_by: l.created_by,
      expires_at: l.expires_at,
      archived_at: l.archived_at,
      inserted_at: l.inserted_at,
      updated_at: l.updated_at
    }
  end

  @doc "The redirect target: the destination with `utm_<k>` added for every UTM value."
  def target(%Link{} = l) do
    Enum.reduce(l.utm || %{}, l.destination_url, fn {k, v}, url ->
      Growth.Referrals.with_param(url, "utm_" <> k, v)
    end)
  end

  @doc """
  The redirect of `/l/<slug>`: `{:ok, %{location, env_id, link, slug, utm}}` for a live link, else `:error`.
  Cached per node for an hour (expiry is checked on every hit).
  """
  @spec resolve(String.t()) :: {:ok, map()} | :error
  def resolve(slug) when is_binary(slug) do
    if Regex.match?(@slug, slug) do
      {:l, slug}
      |> Growth.cached(&owner/1, fn -> load(slug) end)
      |> live(DateTime.utc_now())
    else
      :error
    end
  end

  defp owner({:ok, %{link: id}}), do: id
  defp owner(:error), do: nil

  defp live({:ok, %{expires_at: exp} = hit}, now) do
    if exp && DateTime.compare(exp, now) != :gt,
      do: :error,
      else: {:ok, Map.delete(hit, :expires_at)}
  end

  defp live(:error, _now), do: :error

  defp load(slug) do
    case Repo.one(from(l in Link, where: l.slug == ^slug and is_nil(l.archived_at))) do
      %Link{} = l ->
        {:ok,
         %{
           location: target(l),
           env_id: l.env_id,
           link: l.id,
           slug: l.slug,
           utm: l.utm || %{},
           expires_at: l.expires_at
         }}

      nil ->
        :error
    end
  end

  @doc """
  A link's clicks over `[from, to)` from the analytics store: `%{clicks, visitors, by_day: [%{day, clicks}]}`
  (`visitors`: distinct daily ids). Opts: `conn`, `database`.
  """
  @spec stats(String.t(), String.t(), DateTime.t(), DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def stats(env_id, id, from, to, opts \\ []) do
    with {:ok, l} <- get(env_id, id) do
      db = Keyword.get(opts, :database, Growth.database())
      true = Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, db)

      sql = """
      SELECT toString(toDate(ts)) AS day, count() AS clicks, #{Ket.Analytics.dialect().uniq("anonymous_id", :approx, nil)} AS visitors
      FROM #{db}.events
      WHERE env_id = {env:UUID} AND event = '$link_click' AND toString(properties.link) = {link:String}
        AND ts >= fromUnixTimestamp64Milli({from:Int64}) AND ts < fromUnixTimestamp64Milli({to:Int64})
      GROUP BY day ORDER BY day
      """

      params = %{
        "env" => Growth.uuid(env_id),
        "link" => l.id,
        "from" => DateTime.to_unix(from, :millisecond),
        "to" => DateTime.to_unix(to, :millisecond)
      }

      case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
        {:ok, %{rows: rows}} ->
          {:ok,
           %{
             link: l.id,
             slug: l.slug,
             clicks: Enum.sum_by(rows, &Enum.at(&1, 1)),
             visitors: Enum.sum_by(rows, &Enum.at(&1, 2)),
             by_day: Enum.map(rows, fn [d, c, _] -> %{day: d, clicks: c} end)
           }}

        {:error, e} ->
          {:error, Error.ch_unavailable(__MODULE__, e)}
      end
    end
  end

  defp invalid(msg), do: {:error, Error.new(:invalid_input, msg)}
end
