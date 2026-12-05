defmodule Ket.MCP.Resources do
  @moduledoc """
  MCP resources (07 §4.5). Concrete (`resources/list`): `ket://projects` (the projects and environments the token
  sees), `ket://script-types/index.d.ts`, `ket://docs/llms.txt`. Templates (`resources/templates/list`, values via
  `completion/complete`): each is one read Op called as the token's actor, so it is authorized like the tool.

  As built (Milestone F, #108): templates carry the scope id their Op needs (`ket://project/{project_id}/...`,
  `ket://env/{env_id}/...`) instead of the bare ids of the plan's table; script sources, the project brief and the
  query reference are not resources yet (no Op returns script source; the brief comes with the agent, #110).
  Resource not found is `-32602` (2026-07-28).
  """
  alias Ket.MCP
  alias Ket.Ops.Catalog

  @templates [
    %{
      uri: "ket://env/{env_id}/schema",
      name: "env_schema",
      title: "Queryable schema",
      description:
        "Views and property keys sql_query and insights read in one environment, with types",
      op: "sql.schema",
      mime: "application/json"
    },
    %{
      uri: "ket://project/{project_id}/event-catalog",
      name: "event_catalog",
      title: "Event catalog",
      description: "The project's event definitions with descriptions, volumes and properties",
      op: "events.list_definitions",
      mime: "application/json"
    },
    %{
      uri: "ket://env/{env_id}/flags",
      name: "flags",
      title: "Feature flags",
      description: "Flag definitions and their state in one environment",
      op: "flags.list",
      mime: "application/json"
    },
    %{
      uri: "ket://project/{project_id}/scripts/{id}",
      name: "script",
      title: "Script",
      description: "A script (by scr_ id or slug) with its live deployments",
      op: "scripts.get",
      mime: "application/json"
    },
    %{
      uri: "ket://project/{project_id}/insights/{id}",
      name: "insight",
      title: "Saved insight",
      description: "A saved insight's definition",
      op: "insights.get",
      mime: "application/json"
    },
    %{
      uri: "ket://env/{env_id}/issues/{id}",
      name: "issue",
      title: "Crash issue",
      description: "A crash issue with its representative stack, for reading",
      op: "issues.get",
      mime: "text/markdown"
    },
    %{
      uri: "ket://env/{env_id}/journeys/{id}",
      name: "journey",
      title: "Journey",
      description: "A journey (by jrn_ id or key) with its status and draft graph",
      op: "journeys.get",
      mime: "application/json"
    },
    %{
      uri: "ket://docs/{+path}",
      name: "docs",
      title: "Ket docs page",
      description:
        "Any markdown docs file bundled with this server version (paths from ket://docs/llms.txt)",
      op: nil,
      mime: "text/markdown"
    }
  ]

  @concrete [
    %{
      "uri" => "ket://projects",
      "name" => "projects",
      "title" => "Projects and environments",
      "description" => "The projects and environments this token can see, with their ids",
      "mimeType" => "application/json"
    },
    %{
      "uri" => "ket://script-types/index.d.ts",
      "name" => "script_types",
      "title" => "@ket/script-types",
      "description" =>
        "The typed script runtime API (TypeScript declarations) of this server version",
      "mimeType" => "text/typescript"
    },
    %{
      "uri" => "ket://docs/llms.txt",
      "name" => "docs_index",
      "title" => "Docs index (llms.txt)",
      "description" => "Index of the bundled markdown docs; read pages as ket://docs/<path>",
      "mimeType" => "text/markdown"
    }
  ]

  @doc false
  def list(ctx), do: Enum.filter(@concrete, &(docs?(ctx) == false or &1["name"] == "docs_index"))

  @doc false
  def templates(ctx) do
    for t <- @templates, docs?(ctx) == false or t.op == nil do
      %{
        "uriTemplate" => t.uri,
        "name" => t.name,
        "title" => t.title,
        "description" => t.description,
        "mimeType" => t.mime
      }
    end
  end

  # the docs profile, or no token (public docs): only the docs
  defp docs?(ctx), do: ctx[:profile] == :docs or ctx[:actor] == nil

  @doc false
  @spec read(String.t(), MCP.ctx()) ::
          {:ok, [map()]} | {:error, integer(), String.t(), term()} | {:step_up, String.t()}
  def read("ket://docs/llms.txt" = uri, _ctx),
    do: {:ok, [text(uri, "text/markdown", Ket.Docs.llms_txt())]}

  def read("ket://docs/" <> path = uri, _ctx) do
    case Ket.Docs.read(decode(path)) do
      {:ok, md} -> {:ok, [text(uri, "text/markdown", md)]}
      {:error, :not_found} -> not_found(uri)
    end
  end

  def read(uri, ctx) do
    if docs?(ctx), do: not_found(uri), else: read_token(uri, ctx)
  end

  defp read_token("ket://script-types/index.d.ts" = uri, _ctx),
    do: {:ok, [text(uri, "text/typescript", Ket.Docs.script_types())]}

  defp read_token("ket://projects" = uri, ctx) do
    with {:ok, projects} <- projects(ctx) do
      {:ok, [text(uri, "application/json", Jason.encode!(%{projects: projects}))]}
    end
  end

  defp read_token(uri, ctx) do
    case Enum.find_value(@templates, &match(&1, uri)) do
      {%{op: op} = t, vars} when is_binary(op) -> run(t, vars, uri, ctx)
      _ -> not_found(uri)
    end
  end

  defp match(t, uri) do
    re =
      t.uri
      |> Regex.escape()
      |> String.replace("\\{\\+path\\}", "(?<path>.+)")
      |> then(&Regex.replace(~r/\\\{([a-z_]+)\\\}/, &1, "(?<\\1>[^/]+)"))

    case Regex.named_captures(~r/\A#{re}\z/, uri) do
      nil -> nil
      vars -> {t, Map.new(vars, fn {k, v} -> {k, decode(v)} end)}
    end
  end

  # a malformed escape (`%zz`) stays as sent, so it reads as not found instead of raising
  defp decode(s) do
    URI.decode(s)
  rescue
    ArgumentError -> s
  end

  defp run(t, vars, uri, ctx) do
    {:ok, _tool, op} = Catalog.fetch(t.op)

    args =
      if Map.has_key?(op.input.schema().properties, :limit),
        do: Map.put(vars, "limit", 200),
        else: vars

    if Catalog.scoped?(ctx.actor, op.permission),
      do:
        answer(
          Ket.Ops.run(op.name, ctx.actor, args, ip: ctx[:ip], user_agent: ctx[:user_agent]),
          t,
          uri
        ),
      else: {:step_up, op.permission}
  end

  defp answer({:ok, out}, t, uri), do: {:ok, [text(uri, t.mime, render(t, out))]}
  defp answer({:error, %Ket.Error{code: :not_found}}, _t, uri), do: not_found(uri)
  defp answer({:error, e}, _t, _uri), do: MCP.rpc_error(e)

  defp render(%{mime: "text/markdown", name: "issue"}, out) do
    data = Catalog.json(out)
    title = data["title"] || data["message"] || data["id"]
    "# Issue #{title}\n\n```json\n#{Jason.encode!(data, pretty: true)}\n```\n"
  end

  defp render(_t, out), do: Jason.encode!(out)

  defp text(uri, mime, text), do: %{"uri" => uri, "mimeType" => mime, "text" => text}

  defp not_found(uri), do: {:error, -32_602, "resource not found", %{"uri" => uri}}

  # every project of the token's org it can read, each with its environments
  defp projects(%{actor: actor} = ctx) do
    opts = [ip: ctx[:ip], user_agent: ctx[:user_agent]]

    case Ket.Ops.run("projects.list", actor, %{"org_id" => actor.org_id, "limit" => 200}, opts) do
      {:ok, %{projects: ps}} ->
        {:ok,
         for(
           p <- ps,
           do: p |> Map.take([:id, :slug, :name]) |> Map.put(:environments, envs(actor, p, opts))
         )}

      {:error, e} ->
        MCP.rpc_error(e)
    end
  end

  defp envs(actor, p, opts) do
    case Ket.Ops.run("environments.list", actor, %{"project_id" => p.id, "limit" => 200}, opts) do
      {:ok, %{environments: es}} -> Enum.map(es, &Map.take(&1, [:id, :slug, :name, :kind]))
      {:error, _} -> []
    end
  end

  @doc false
  # `completion/complete` values for a resource or prompt argument (07 §4.5): ids of the token's projects and
  # environments, docs paths; at most 100 are sent
  @spec complete(String.t(), String.t(), MCP.ctx()) :: [String.t()]
  def complete("path", value, _ctx),
    do: for({path, _} <- Ket.Docs.files(), String.contains?(path, value), do: path)

  def complete(arg, value, %{actor: %{}} = ctx) when arg in ["env_id", "project_id"] do
    case projects(ctx) do
      {:ok, ps} ->
        items = if arg == "project_id", do: ps, else: Enum.flat_map(ps, & &1.environments)

        for i <- items,
            String.starts_with?(i.id, value) or String.contains?(i.slug, value),
            do: i.id

      _ ->
        []
    end
  end

  def complete(_arg, _value, _ctx), do: []
end
