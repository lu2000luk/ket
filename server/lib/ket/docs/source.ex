defmodule Ket.Docs.Source do
  @moduledoc """
  Answers the docs Ops (`docs.search`, `docs.read`, `docs.sections`, `docs.script_api`; 30 §14.2) from a source:
  `local` (the active local tree, `Ket.Docs`), `remote` (the docs MCP, `Ket.Docs.Remote`) or `auto` (default: the
  remote when one is configured and its breaker is closed, falling back to the local tree when it fails; a remote
  tool's own answer, e.g. `not_found`, is kept). Every answer carries `source` (`local` or `remote`) and `version`
  (`version` is passed to the remote only). Public callers (no actor: the docs profile with `KET_MCP_PUBLIC_DOCS`)
  always read the local tree, so two instances pointing at each other never loop and anonymous calls cause no egress.

  Remote answers are cut to the local shapes (strings capped); the agent wraps every tool result as untrusted
  content (07 §5.14), so remote docs reach its model as data.
  """
  alias Ket.Docs.Remote
  alias Ket.Error

  @tools %{
    search: "docs_search",
    read: "docs_read",
    sections: "docs_sections",
    script_api: "docs_script_api"
  }

  @doc "Runs docs tool `kind` for the Op's `input`; `public?` forces the local tree."
  @spec run(:search | :read | :sections | :script_api, map(), boolean()) ::
          {:ok, map()} | {:error, Error.t()}
  def run(kind, input, public? \\ false) do
    source = if public?, do: "local", else: input[:source] || "auto"

    case answer(kind, input, source) do
      {:answer, e} -> {:error, e}
      other -> other
    end
  end

  defp answer(kind, input, "local"), do: local(kind, input)
  defp answer(kind, input, "remote"), do: remote(kind, input)

  defp answer(kind, input, _auto) do
    if Remote.available?(),
      do: fallback(remote(kind, input), kind, input),
      else: local(kind, input)
  end

  # a failed remote falls back; its tool's own answer does not
  defp fallback({:error, _}, kind, input), do: local(kind, input)
  defp fallback(other, _kind, _input), do: other

  # -- local ----------------------------------------------------------------------------------------------------------

  defp local(:search, input) do
    results =
      for r <- Ket.Docs.search(input.query, input[:limit] || 8),
          do: put_url(r, r.path)

    {:ok, tag(%{results: results}, "local", Ket.Docs.version())}
  end

  defp local(:read, input) do
    case Ket.Docs.read(input.path, input[:section]) do
      {:ok, md} ->
        {:ok,
         tag(put_url(%{path: input.path, markdown: md}, input.path), "local", Ket.Docs.version())}

      {:error, :not_found} ->
        {:error, Error.new(:not_found, "no such docs page or section")}
    end
  end

  defp local(:sections, input) do
    case Ket.Docs.sections(input[:path]) do
      {:ok, tree} -> {:ok, tag(tree, "local", Ket.Docs.version())}
      {:error, :not_found} -> {:error, Error.new(:not_found, "no such docs section")}
    end
  end

  defp local(:script_api, input) do
    case Ket.Docs.script_api(input.symbol) do
      {:ok, decl} ->
        {:ok, tag(%{symbol: input.symbol, declaration: decl}, "local", Ket.Docs.version())}

      {:error, :not_found} ->
        {:error, Error.new(:not_found, "no such symbol in @ket/script-types")}
    end
  end

  defp put_url(map, path) do
    case Ket.Docs.site_url(path) do
      nil -> map
      url -> Map.put(map, :url, url)
    end
  end

  defp tag(map, source, version), do: Map.merge(map, %{source: source, version: version})

  # -- remote ---------------------------------------------------------------------------------------------------------

  defp remote(kind, input) do
    case Remote.call(@tools[kind], args(kind, input)) do
      {:ok, data, server_version} ->
        {:ok,
         tag(shape(kind, data, input), "remote", input[:version] || server_version || "unknown")}

      {:tool_error, e} ->
        {:answer, e}

      {:error, _} = error ->
        error
    end
  end

  defp args(:search, i),
    do: compact(%{"query" => i.query, "limit" => i[:limit], "version" => i[:version]})

  defp args(:read, i),
    do: compact(%{"path" => i.path, "section" => i[:section], "version" => i[:version]})

  defp args(:sections, i), do: compact(%{"path" => i[:path], "version" => i[:version]})
  defp args(:script_api, i), do: compact(%{"symbol" => i.symbol, "version" => i[:version]})

  defp compact(map), do: Map.reject(map, fn {_, v} -> v in [nil, ""] end)

  defp shape(:search, data, input) do
    results =
      for r <- list(data["results"]), is_map(r), is_binary(r["path"]) do
        compact_atoms(%{
          path: str(r["path"], 300),
          title: str(r["title"], 300) || str(r["path"], 300),
          snippet: str(r["snippet"], 1000) || "",
          score: if(is_number(r["score"]), do: r["score"], else: 0),
          section: str(r["section"], 200),
          url: str(r["url"], 1000)
        })
      end

    %{results: Enum.take(results, input[:limit] || 8)}
  end

  defp shape(:read, data, input),
    do:
      compact_atoms(%{
        path: str(data["path"], 300) || input.path,
        markdown: str(data["markdown"], 300_000) || "",
        title: str(data["title"], 300),
        url: str(data["url"], 1000)
      })

  defp shape(:sections, data, input),
    do: %{
      path: str(data["path"], 300) || input[:path] || "",
      sections: sections(data["sections"], 4)
    }

  defp shape(:script_api, data, input),
    do: %{symbol: input.symbol, declaration: str(data["declaration"], 64_000) || ""}

  defp sections(_items, 0), do: []

  defp sections(items, depth) do
    for s <- Enum.take(list(items), 500), is_map(s), is_binary(s["path"]) do
      compact_atoms(%{
        path: str(s["path"], 300),
        title: str(s["title"], 300) || str(s["path"], 300),
        description: str(s["description"], 500),
        children: if(is_list(s["children"]), do: sections(s["children"], depth - 1)),
        more: if(s["more"] == true, do: true)
      })
    end
  end

  defp list(v) when is_list(v), do: v
  defp list(_v), do: []

  defp str(v, max) when is_binary(v), do: String.slice(v, 0, max)
  defp str(_v, _max), do: nil

  defp compact_atoms(map), do: Map.reject(map, fn {_, v} -> v == nil end)
end
