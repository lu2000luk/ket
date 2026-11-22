defmodule Ket.AI.Search do
  @moduledoc """
  The search-provider registry of the `web` plugin (04 §25.2, `Ket.AI.SearchProvider`) and its clients.

  Rows are project-level, keyed by slug. The apiKey is write-only: `api_key` stores it as the project secret
  `ai_search_<slug>_key` with that value in every environment of the project, `api_key_secret` points at an
  existing project secret (per-environment values). Changes flush the AI snapshot after commit; the proxy reads the
  compiled providers of its environment from there (`compiled/2`).

  Clients (`query/4`), one per kind, over `Ket.Egress` with the project's script egress policy (03 §5.5; the
  `Ket.AI` `allow_hosts` setting lets tests reach a loopback mock):

    * `exa`: `POST /search` (`x-api-key`), `{query, numResults, contents: {text: {maxCharacters}}}`
    * `tavily`: `POST /search` (`Authorization: Bearer`), `{query, max_results}`
    * `brave`: `GET /res/v1/web/search?q=&count=` (`X-Subscription-Token`)
    * `serper`: `POST /search` (`X-API-KEY`), `{q, num}`
    * `searxng`: `GET /search?q=&format=json` (optional `Authorization: Bearer`)

  Every answer becomes `[%{title, url, snippet}]` (snippets cut to 1000 characters). shortcut: the `custom` kind
  (script hook `ai.search(slug).query`) needs the per-slug AI script dispatch of #139; add it there.
  """
  import Ecto.Query

  alias Ket.AI.{Redacted, SearchProvider, Snapshot, Usage}
  alias Ket.{Error, Repo, Secrets, Tenancy}
  alias Ket.Scripts.EgressPolicy

  @timeout_ms 10_000
  @max_body 2 * 1024 * 1024
  @snippet_max 1000
  @title_max 300
  @url_max 2048

  @type compiled :: %{
          slug: String.t(),
          kind: atom(),
          base_url: String.t(),
          api_key: Redacted.t() | nil,
          price_micros: non_neg_integer(),
          max_results: pos_integer() | nil,
          usable: boolean(),
          unusable_reason: String.t() | nil
        }
  @type result :: %{title: String.t(), url: String.t(), snippet: String.t()}

  @doc "The secret name a search provider's key is stored under."
  def key_secret_name(slug), do: "ai_search_#{slug}_key"

  # --- registry -----------------------------------------------------------------------------------------------------

  @doc "The project's search providers, by slug."
  @spec list(String.t()) :: [SearchProvider.t()]
  def list(project_id),
    do: Repo.all(from(s in SearchProvider, where: s.project_id == ^project_id, order_by: s.slug))

  @doc "One search provider by slug."
  @spec get(String.t(), String.t()) :: {:ok, SearchProvider.t()} | {:error, Error.t()}
  def get(project_id, slug) do
    case Repo.get_by(SearchProvider, project_id: project_id, slug: slug) do
      nil ->
        {:error, Error.new(:not_found, "no search provider #{inspect(slug)} in this project")}

      row ->
        {:ok, row}
    end
  end

  @doc "`%{secret_id => name}` of the rows' key secrets (for `has_key` in views)."
  @spec key_names([SearchProvider.t()]) :: %{String.t() => String.t()}
  def key_names(rows),
    do: rows |> Enum.map(& &1.api_key_secret_id) |> Enum.reject(&is_nil/1) |> Secrets.names()

  @doc """
  Creates a search provider. `attrs`: `slug`, `kind`, `base_url?` (the kind's default), `price_micros?`,
  `settings?`, `disabled?`, and the key: `api_key` or `api_key_secret`.
  """
  @spec create(String.t(), map(), String.t()) :: {:ok, SearchProvider.t()} | {:error, term()}
  def create(project_id, attrs, by) do
    tx(fn ->
      with {:ok, prj} <- project(project_id),
           :ok <- free(project_id, attrs[:slug]),
           {:ok, row} <-
             %SearchProvider{project_id: project_id}
             |> SearchProvider.changeset(fields(attrs))
             |> Repo.insert(),
           {:ok, row} <- store_key(prj, row, attrs, by) do
        changed(prj)
        {:ok, row}
      end
    end)
  end

  @doc """
  Updates a search provider: `kind`, `base_url`, `price_micros`, `settings`, `disabled`, the key (`api_key`,
  `api_key_secret`, or `remove_key: true`). Returns the row and the audit changes (keys as `has_key`).
  """
  @spec update(String.t(), String.t(), map(), String.t()) ::
          {:ok, SearchProvider.t(), map()} | {:error, term()}
  def update(project_id, slug, attrs, by) do
    # a transaction returns {:ok, _} or {:error, _}: the pair travels as one value
    result =
      tx(fn ->
        with {:ok, prj} <- project(project_id),
             {:ok, old} <- get(project_id, slug),
             {:ok, row} <- old |> SearchProvider.changeset(fields(attrs)) |> Repo.update(),
             {:ok, row} <- update_key(prj, row, attrs, by) do
          changed(prj)
          {:ok, {row, diff(old, row)}}
        end
      end)

    with {:ok, {row, d}} <- result, do: {:ok, row, d}
  end

  @doc "Deletes a search provider and its own key secret (`ai_search_<slug>_key`)."
  @spec delete(String.t(), String.t()) :: {:ok, SearchProvider.t()} | {:error, term()}
  def delete(project_id, slug) do
    tx(fn ->
      with {:ok, prj} <- project(project_id),
           {:ok, row} <- get(project_id, slug),
           {:ok, _} <- Repo.delete(row),
           :ok <- drop_key(row) do
        changed(prj)
        {:ok, row}
      end
    end)
  end

  defp project(project_id) do
    case Tenancy.get_project(project_id) do
      nil -> {:error, Error.new(:not_found, "no project #{project_id}")}
      p -> {:ok, p}
    end
  end

  defp free(project_id, slug) when is_binary(slug) do
    case get(project_id, slug) do
      {:ok, _} ->
        {:error,
         Error.new(:conflict, "a search provider of this project has the slug #{inspect(slug)}")}

      _ ->
        :ok
    end
  end

  defp free(_project_id, _slug), do: :ok

  defp fields(attrs) do
    attrs
    |> Map.take([:slug, :kind, :base_url, :price_micros, :settings])
    |> then(fn a ->
      case Map.fetch(attrs, :disabled) do
        {:ok, true} -> Map.put(a, :disabled_at, DateTime.utc_now())
        {:ok, false} -> Map.put(a, :disabled_at, nil)
        _ -> a
      end
    end)
  end

  defp diff(old, new) do
    [:kind, :base_url, :price_micros, :settings, :disabled_at, :api_key_secret_id]
    |> Enum.reject(&(Map.get(old, &1) == Map.get(new, &1)))
    |> Map.new(fn
      :api_key_secret_id ->
        {:has_key, [old.api_key_secret_id != nil, new.api_key_secret_id != nil]}

      k ->
        {k, [Map.get(old, k), Map.get(new, k)]}
    end)
  end

  defp update_key(_prj, row, %{remove_key: true}, _by) do
    with :ok <- drop_key(row),
         do: row |> Ecto.Changeset.change(api_key_secret_id: nil) |> Repo.update()
  end

  defp update_key(prj, row, attrs, by), do: store_key(prj, row, attrs, by)

  defp store_key(prj, row, attrs, by) do
    cond do
      is_binary(attrs[:api_key_secret]) ->
        with {:ok, s} <- Secrets.get(row.project_id, attrs.api_key_secret),
             do: set_secret(row, s.id)

      is_binary(attrs[:api_key]) ->
        with {:ok, envs} <- envs(row.project_id),
             {:ok, s} <- own_secret(prj, row, by),
             :ok <- rotate(row.project_id, s.id, envs, attrs.api_key, by),
             do: set_secret(row, s.id)

      true ->
        {:ok, row}
    end
  end

  defp envs(project_id) do
    case Tenancy.list_environments(project_id) do
      [] -> {:error, Error.new(:invalid_input, "the project has no environment to set a key in")}
      envs -> {:ok, Enum.map(envs, & &1.id)}
    end
  end

  defp own_secret(prj, row, by) do
    name = key_secret_name(row.slug)

    case Secrets.get(row.project_id, name) do
      {:ok, s} ->
        {:ok, s}

      {:error, %Error{code: :not_found}} ->
        Secrets.create(
          %{org_id: prj.org_id, project_id: row.project_id},
          %{name: name, description: "apiKey of AI search provider #{row.slug}"},
          by
        )
    end
  end

  defp rotate(project_id, sid, envs, key, by) do
    Enum.reduce_while(envs, :ok, fn env, :ok ->
      case Secrets.rotate(project_id, sid, env, key, by) do
        {:ok, _, _} -> {:cont, :ok}
        e -> {:halt, e}
      end
    end)
  end

  defp set_secret(%{api_key_secret_id: id} = row, id), do: {:ok, row}

  defp set_secret(row, id),
    do: row |> Ecto.Changeset.change(api_key_secret_id: id) |> Repo.update()

  defp drop_key(%{api_key_secret_id: nil}), do: :ok

  defp drop_key(row) do
    sid = row.api_key_secret_id

    shared? =
      Repo.exists?(
        from(s in SearchProvider,
          where:
            s.project_id == ^row.project_id and s.api_key_secret_id == ^sid and
              s.slug != ^row.slug
        )
      )

    if shared? or Map.get(Secrets.names([sid]), sid) != key_secret_name(row.slug) do
      :ok
    else
      case Secrets.delete(row.project_id, sid) do
        {:ok, _} -> :ok
        {:error, %Error{code: :not_found}} -> :ok
        e -> e
      end
    end
  end

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))

  defp changed(prj), do: Repo.after_commit(fn -> Snapshot.flush(:all, prj.org_id) end)

  # --- compiled (the snapshot) ------------------------------------------------------------------------------------

  @doc "The project's search providers compiled for `env_id` (decrypted key, `usable`), by slug."
  @spec compiled(String.t(), String.t()) :: [compiled()]
  def compiled(project_id, env_id) do
    rows = list(project_id)
    names = key_names(rows)
    Enum.map(rows, &compile(&1, env_id, names))
  end

  defp compile(r, env_id, names) do
    c = %{
      slug: r.slug,
      kind: r.kind,
      base_url: r.base_url,
      api_key: nil,
      price_micros: r.price_micros || 0,
      max_results: (r.settings || %{})["max_results"],
      project_id: r.project_id,
      usable: true,
      unusable_reason: nil
    }

    cond do
      r.disabled_at ->
        %{c | usable: false, unusable_reason: "disabled"}

      r.api_key_secret_id == nil ->
        if r.kind == :searxng,
          do: c,
          else: %{c | usable: false, unusable_reason: "no apiKey"}

      true ->
        with name when is_binary(name) <- Map.get(names, r.api_key_secret_id),
             {:ok, key} <- Secrets.value(r.project_id, env_id, name) do
          %{c | api_key: Redacted.wrap(key)}
        else
          _ -> %{c | usable: false, unusable_reason: "no apiKey value in this environment"}
        end
    end
  end

  # --- clients ------------------------------------------------------------------------------------------------------

  @doc """
  Runs one search on `sp` (a compiled provider): `{:ok, [result]}` with at most `max` results, or an
  `upstream_error` / `upstream_timeout` / `forbidden` (egress) error. Never logs the key or the query.
  """
  @spec query(compiled(), String.t(), pos_integer(), keyword()) ::
          {:ok, [result()]} | {:error, Error.t()}
  def query(sp, q, max, opts \\ []) do
    {method, path, headers, body} = request(sp.kind, q, max, Redacted.value(sp.api_key))
    url = String.trim_trailing(sp.base_url, "/") <> path

    with {:ok, egress} <- egress(sp.project_id, opts),
         {:ok, %{status: s, body: b}} when s in 200..299 <-
           Ket.Egress.request(method, url, headers, body, egress) do
      case Usage.decode(b) do
        %{} = json -> {:ok, sp.kind |> results(json) |> Enum.take(max)}
        _ -> {:error, Error.new(:upstream_error, "search provider #{sp.slug} answered no JSON")}
      end
    else
      {:ok, %{status: s}} ->
        {:error, Error.new(:upstream_error, "search provider #{sp.slug} answered #{s}")}

      {:error, %Error{} = e} ->
        {:error, e}

      {:error, :timeout} ->
        {:error,
         Error.new(:upstream_timeout, "search provider #{sp.slug} did not answer in time")}

      {:error, {:blocked, why}} ->
        {:error,
         Error.new(
           :forbidden,
           "search provider #{sp.slug} is blocked by the egress policy (#{why})",
           %{
             reason: "egress_blocked"
           }
         )}

      {:error, _} ->
        {:error, Error.new(:upstream_error, "could not reach search provider #{sp.slug}")}
    end
  end

  defp egress(project_id, opts) do
    allow_hosts = Keyword.get(Application.get_env(:ket, Ket.AI, []), :allow_hosts, [])

    case if(project_id, do: EgressPolicy.rules(project_id), else: nil) do
      {:error, _} = e ->
        e

      policy ->
        policy = policy || %{block_private: false, allow: [], deny: []}

        {:ok,
         [
           timeout: Keyword.get(opts, :timeout, @timeout_ms),
           max_body: @max_body,
           overflow: :error,
           allow_private: not policy.block_private,
           allow: policy.allow,
           deny: policy.deny,
           allow_hosts: allow_hosts
         ]}
    end
  end

  defp request(:exa, q, max, key),
    do:
      {"POST", "/search", json_headers([{"x-api-key", key}]),
       json(%{query: q, numResults: max, contents: %{text: %{maxCharacters: @snippet_max}}})}

  defp request(:tavily, q, max, key),
    do:
      {"POST", "/search", json_headers([{"authorization", "Bearer " <> (key || "")}]),
       json(%{query: q, max_results: max})}

  defp request(:serper, q, max, key),
    do: {"POST", "/search", json_headers([{"x-api-key", key}]), json(%{q: q, num: max})}

  defp request(:brave, q, max, key),
    do:
      {"GET", "/res/v1/web/search?" <> URI.encode_query(%{q: q, count: max}),
       [{"accept", "application/json"}, {"x-subscription-token", key || ""}], ""}

  defp request(:searxng, q, _max, key),
    do:
      {"GET", "/search?" <> URI.encode_query(%{q: q, format: "json"}),
       [
         {"accept", "application/json"}
         | if(key, do: [{"authorization", "Bearer " <> key}], else: [])
       ], ""}

  defp json_headers(extra),
    do:
      [{"content-type", "application/json"}, {"accept", "application/json"}] ++
        Enum.reject(extra, fn {_, v} -> v == nil end)

  defp json(m), do: :json.encode(m)

  defp results(:serper, j),
    do: j |> list("organic") |> Enum.flat_map(&result(&1, "link", "snippet"))

  defp results(:brave, j),
    do:
      j
      |> Map.get("web", %{})
      |> list("results")
      |> Enum.flat_map(&result(&1, "url", "description"))

  defp results(:exa, j), do: j |> list("results") |> Enum.flat_map(&result(&1, "url", "text"))

  defp results(_tavily_or_searxng, j),
    do: j |> list("results") |> Enum.flat_map(&result(&1, "url", "content"))

  defp list(%{} = m, k) do
    case m[k] do
      l when is_list(l) -> l
      _ -> []
    end
  end

  defp list(_, _), do: []

  defp result(%{} = r, url_key, snippet_key) do
    case r[url_key] do
      # every result lands in the system prompt: a provider cannot inject megabytes through a title or URL
      url when is_binary(url) and url != "" and byte_size(url) <= @url_max ->
        [
          %{
            url: url,
            title:
              String.slice(if(is_binary(r["title"]), do: r["title"], else: url), 0, @title_max),
            snippet:
              if(is_binary(r[snippet_key]),
                do: String.slice(r[snippet_key], 0, @snippet_max),
                else: ""
              )
          }
        ]

      _ ->
        []
    end
  end

  defp result(_r, _u, _s), do: []

  @doc """
  The test button (Op `ai_search_providers.test`): one search for `ket` with the key of `env_id`. Returns
  `%{ok, results, latency_ms, error}`; never the key.
  """
  @spec test(String.t(), String.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def test(project_id, env_id, slug) do
    with {:ok, row} <- get(project_id, slug) do
      # a disabled provider is still tested, with its key (compile skips the key of a disabled row)
      sp = compile(%{row | disabled_at: nil}, env_id, key_names([row]))
      sp = if row.disabled_at && sp.usable, do: %{sp | unusable_reason: "disabled"}, else: sp
      t0 = System.monotonic_time(:millisecond)

      result =
        if sp.usable or sp.unusable_reason == "disabled",
          do: query(sp, "ket", 3),
          else: {:error, Error.new(:invalid_input, sp.unusable_reason)}

      ms = System.monotonic_time(:millisecond) - t0

      case result do
        {:ok, rs} -> {:ok, %{ok: true, results: length(rs), latency_ms: ms, error: nil}}
        {:error, e} -> {:ok, %{ok: false, results: 0, latency_ms: ms, error: e.message}}
      end
    end
  end
end
