defmodule Ket.MCP do
  @moduledoc """
  The MCP server's protocol layer (07 §4): one JSON-RPC message in, one answer out, no session state. The
  transport (`KetWeb.MCP`, Streamable HTTP on `POST /mcp`; `ket mcp` in `@ket/cli` bridges stdio to it) authenticates,
  negotiates and calls `handle/2`.

  Protocol revisions (07 §4.1, §4.3): **2026-07-28** natively (no `initialize`: every request carries
  `_meta["io.modelcontextprotocol/protocolVersion"]`; `server/discover`; results carry `resultType`, list and read
  results `ttlMs`/`cacheScope`, every result `_meta["io.modelcontextprotocol/serverInfo"]`), and **2025-11-25** /
  **2025-06-18** (and 2025-03-26, the version a 2025 client without the header means) in a compat mode:
  `initialize` (answered with a signed, stateless `Mcp-Session-Id`, `Ket.MCP.Session`), `ping`,
  `notifications/*` (202). Other versions: `-32022` with `supported`.

  Methods: `server/discover`, `initialize`, `ping`, `tools/list`, `tools/call`, `resources/list`,
  `resources/templates/list`, `resources/read`, `prompts/list`, `prompts/get`, `completion/complete`. Tools are the
  Op registry (`Ket.Ops.Catalog`), shaped per request by the `ctx` (`toolsets`, `read_only`, `profile`, the token):
  see `listed?/2`. A tool call runs `Ket.Ops.run/4` as the token's actor; its `%Ket.Error{}` becomes a tool result
  with `isError: true` and `structuredContent: {code, message, ...details}` (07 §4.13), except a permission the
  token's scopes lack, which is an HTTP 403 `insufficient_scope` step-up (`{:step_up, scope, reply}`).
  A call `Ket.Ops` gates for confirmation goes through `Ket.MCP.Confirm` (07 §4.7: a proposal, then MRTR form or
  URL elicitation, or `confirmation_required` with an approval URL).

  As built (Milestone F, #108): no `subscriptions/listen` (the catalog changes only with a release, so
  `listChanged` is false), no tasks extension and no MCP Apps `ui://` views yet.
  """
  use Boundary,
    deps: [Ket.Actor, Ket.Authz, Ket.Config, Ket.Docs, Ket.Error, Ket.Ops, Ket.Tenancy, Ket.Trace],
    exports: [RequestState, Session]

  alias Ket.{Actor, Error}
  alias Ket.MCP.{Confirm, Prompts, Resources}
  alias Ket.Ops.Catalog

  @modern "2026-07-28"
  @compat ~w(2025-11-25 2025-06-18)
  # what a 2025 client means without an MCP-Protocol-Version header (2025-06-18 spec)
  @default_legacy "2025-03-26"
  @supported [@modern | @compat]
  @pv "io.modelcontextprotocol/protocolVersion"
  @server_info_key "io.modelcontextprotocol/serverInfo"
  @list_ttl 300_000

  @type ctx :: %{
          required(:actor) => Actor.t() | nil,
          required(:era) => :modern | :legacy,
          optional(:version) => String.t(),
          optional(:toolsets) => :all | [String.t()],
          optional(:read_only) => boolean(),
          optional(:profile) => :full | :docs,
          optional(:ip) => String.t() | nil,
          optional(:user_agent) => String.t() | nil,
          optional(:base) => String.t()
        }

  @doc "The protocol versions this server speaks (`server/discover` `supportedVersions`)."
  def supported, do: @supported

  @doc "This server's `Implementation` (`serverInfo`)."
  def server_info,
    do: %{
      "name" => "ket",
      "title" => "Ket",
      "version" => to_string(Application.spec(:ket, :vsn) || "0.0.0")
    }

  @doc """
  The revision governing one message: `{:ok, :modern | :legacy, version}`, or a `-32022` error. The `_meta` version
  wins over the `MCP-Protocol-Version` header; `initialize` is always compat; none at all is a 2025 client.
  """
  @spec negotiate(map(), String.t() | nil) ::
          {:ok, :modern | :legacy, String.t()} | {:error, map()}
  def negotiate(%{"method" => "initialize"} = msg, _header) do
    asked = get_in(msg, ["params", "protocolVersion"])
    {:ok, :legacy, if(asked in @compat, do: asked, else: hd(@compat))}
  end

  def negotiate(msg, header) do
    case meta_version(msg) || header do
      nil -> {:ok, :legacy, @default_legacy}
      @modern -> {:ok, :modern, @modern}
      v when v in [@default_legacy | @compat] -> {:ok, :legacy, v}
      v -> {:error, unsupported(msg, v)}
    end
  end

  defp meta_version(%{"params" => %{"_meta" => %{@pv => v}}}) when is_binary(v), do: v
  defp meta_version(_msg), do: nil

  defp unsupported(msg, v),
    do:
      error_reply(msg["id"], -32_022, "unsupported protocol version #{inspect(v)}", %{
        "supported" => @supported,
        "requested" => if(String.valid?(v), do: v, else: inspect(v))
      })

  @doc """
  2026-07-28 `Mcp-Method` / `Mcp-Name` / `MCP-Protocol-Version` header checks (07 §4.3): required on modern
  requests, matching the body when present on compat ones. `headers` is `%{method, name, version}` (raw values;
  `=?base64?…?=` names are decoded). `:ok` or a `-32020` HeaderMismatch reply.
  """
  @spec check_headers(map(), :modern | :legacy, map()) :: :ok | {:error, map()}
  def check_headers(msg, era, headers) do
    method = msg["method"]
    name = name_of(method, msg["params"])
    request? = Map.has_key?(msg, "id")

    problem =
      cond do
        not same?(headers.method, method, era == :modern and request?) ->
          "Mcp-Method"

        name != nil and not same?(decode(headers.name), name, era == :modern) ->
          "Mcp-Name"

        era == :modern and headers.version not in [nil, meta_version(msg)] ->
          "MCP-Protocol-Version"

        true ->
          nil
      end

    if problem,
      do:
        {:error,
         error_reply(msg["id"], -32_020, "#{problem} header does not match the request body")},
      else: :ok
  end

  defp same?(nil, _body, required?), do: not required?
  defp same?(header, body, _required?), do: header == body

  defp name_of(method, %{"name" => n})
       when method in ["tools/call", "prompts/get"] and is_binary(n), do: n

  defp name_of("resources/read", %{"uri" => u}) when is_binary(u), do: u
  defp name_of(_method, _params), do: nil

  defp decode("=?base64?" <> rest = raw) do
    with true <- String.ends_with?(rest, "?="),
         {:ok, v} <- rest |> String.trim_trailing("?=") |> Base.decode64() do
      v
    else
      _ -> raw
    end
  end

  defp decode(raw), do: raw

  @doc """
  Answers one message: `{:reply, map}` (a JSON-RPC response), `:accepted` (a notification or a client response:
  HTTP 202) or `{:step_up, scope, map}` (HTTP 403 `insufficient_scope` for `scope`, with that JSON-RPC error).
  """
  @spec handle(map(), ctx()) :: {:reply, map()} | :accepted | {:step_up, String.t(), map()}
  def handle(%{"method" => method, "id" => id} = msg, ctx) when is_binary(method) do
    params = if is_map(msg["params"]), do: msg["params"], else: %{}

    case dispatch(method, params, ctx) do
      {:ok, result} ->
        {:reply, %{"jsonrpc" => "2.0", "id" => id, "result" => envelope(result, method, ctx)}}

      {:error, code, message, data} ->
        {:reply, error_reply(id, code, message, data)}

      {:step_up, scope} ->
        {:step_up, scope,
         error_reply(id, -32_003, "insufficient_scope: needs #{scope}", %{"scope" => scope})}
    end
  end

  def handle(%{"method" => method}, _ctx) when is_binary(method), do: :accepted

  def handle(%{"id" => _} = msg, _ctx) when is_map_key(msg, "result") or is_map_key(msg, "error"),
    do: :accepted

  def handle(msg, _ctx),
    do: {:reply, error_reply(msg["id"], -32_600, "not a JSON-RPC 2.0 request")}

  @doc false
  def error_reply(id, code, message, data \\ nil) do
    error = %{"code" => code, "message" => message}

    %{
      "jsonrpc" => "2.0",
      "id" => id,
      "error" => if(data, do: Map.put(error, "data", data), else: error)
    }
  end

  # 2026-07-28: every result is typed and names the server; compat results stay plain (2025 `ping` is strict `{}`)
  defp envelope(result, _method, %{era: :legacy}), do: result

  defp envelope(result, _method, _ctx) do
    result
    |> Map.put_new("resultType", "complete")
    |> Map.update(
      "_meta",
      %{@server_info_key => server_info()},
      &Map.put(&1, @server_info_key, server_info())
    )
  end

  # -- methods ----------------------------------------------------------------------------------------------------

  defp dispatch("server/discover", _params, ctx) do
    {:ok,
     %{
       "supportedVersions" => @supported,
       "capabilities" => capabilities(ctx),
       "serverInfo" => server_info(),
       "instructions" => instructions(ctx),
       "ttlMs" => @list_ttl,
       "cacheScope" => "public"
     }}
  end

  defp dispatch("initialize", _params, ctx) do
    {:ok,
     %{
       "protocolVersion" => ctx[:version] || hd(@compat),
       "capabilities" => capabilities(ctx),
       "serverInfo" => server_info(),
       "instructions" => instructions(ctx)
     }}
  end

  defp dispatch("ping", _params, _ctx), do: {:ok, %{}}

  defp dispatch("tools/list", _params, ctx) do
    tools = for t <- Catalog.tools(), listed?(t, ctx), do: t
    {:ok, cacheable(%{"tools" => tools}, ctx)}
  end

  defp dispatch("tools/call", %{"name" => name} = params, ctx) when is_binary(name) do
    args = params["arguments"] || %{}

    with {:ok, _tool, op} <- callable(name, ctx),
         true <- is_map(args) || {:error, -32_602, "arguments must be an object", nil} do
      # 13 §15.2 `mcp.call <tool>`: the Op's own spans inside it
      Ket.Trace.span("mcp.call " <> name, fn -> call_tool(op, args, params, ctx) end)
    end
  end

  defp dispatch("resources/list", _params, ctx),
    do: {:ok, cacheable(%{"resources" => Resources.list(ctx)}, ctx)}

  defp dispatch("resources/templates/list", _params, ctx),
    do: {:ok, cacheable(%{"resourceTemplates" => Resources.templates(ctx)}, ctx)}

  defp dispatch("resources/read", %{"uri" => uri}, ctx) when is_binary(uri) do
    with {:ok, contents} <- Resources.read(uri, ctx),
         do: {:ok, Map.merge(%{"contents" => contents}, cache_hints(60_000, ctx))}
  end

  defp dispatch("prompts/list", _params, ctx),
    do:
      {:ok,
       cacheable(%{"prompts" => if(ctx[:profile] == :docs, do: [], else: Prompts.list())}, ctx)}

  defp dispatch("prompts/get", %{"name" => name} = params, ctx) when is_binary(name) do
    if ctx[:profile] == :docs,
      do: {:error, -32_602, "no prompt #{inspect(name)}", nil},
      else: Prompts.get(name, params["arguments"] || %{})
  end

  defp dispatch("completion/complete", %{"ref" => ref, "argument" => %{"name" => arg} = a}, ctx)
       when is_map(ref) and is_binary(arg) do
    values = Resources.complete(arg, if(is_binary(a["value"]), do: a["value"], else: ""), ctx)

    {:ok,
     %{
       "completion" => %{
         "values" => Enum.take(values, 100),
         "total" => length(values),
         "hasMore" => length(values) > 100
       }
     }}
  end

  defp dispatch(method, _params, _ctx)
       when method in ~w(tools/call resources/read prompts/get completion/complete),
       do: {:error, -32_602, "invalid params for #{method}", nil}

  defp dispatch(method, _params, _ctx), do: {:error, -32_601, "method not found: #{method}", nil}

  defp capabilities(ctx) do
    base = %{
      "tools" => %{"listChanged" => false},
      "resources" => %{"subscribe" => false, "listChanged" => false},
      "completions" => %{}
    }

    if ctx[:profile] == :docs, do: base, else: Map.put(base, "prompts", %{"listChanged" => false})
  end

  defp instructions(%{profile: :docs}),
    do:
      "Ket docs: docs_search to find pages, docs_read to read one, docs_sections to browse the tree, " <>
        "docs_script_api for the script API, ops_describe for one API operation."

  defp instructions(_ctx),
    do:
      "Ket: product analytics, feature flags, crash reporting, scripts and an AI proxy, self-hosted. Start with " <>
        "projects_list, then environments_list; environment tools take env_id. tools/list shows the core tools: " <>
        "find others with ops_search and run them with ops_call, or reconnect with ?toolsets=all. " <>
        "docs_search answers how-to questions."

  defp cacheable(result, ctx), do: Map.merge(result, cache_hints(@list_ttl, ctx))

  defp cache_hints(_ttl, %{era: :legacy}), do: %{}
  defp cache_hints(ttl, _ctx), do: %{"ttlMs" => ttl, "cacheScope" => "private"}

  # -- tools ------------------------------------------------------------------------------------------------------

  @doc """
  Whether `tools/list` shows `tool` for `ctx`: the docs profile shows docs tools and `ops_describe` only; `toolsets`
  `:all` everything, else the named toolsets (`core` = the Ops marked `core`); `read_only` only `risk: :read` (and
  not `ops_call`); a token sees only tools its scopes and grants reach (`Ket.Ops.Catalog.visible?/2`), no token
  (public docs) only the docs profile.
  """
  @spec listed?(map(), ctx()) :: boolean()
  def listed?(tool, ctx) do
    {:ok, _, op} = Catalog.fetch(tool["name"])
    allowed?(op, ctx) and toolset?(op, ctx[:toolsets] || ["core"]) and reaches?(op, ctx[:actor])
  end

  # profile and read-only bind calls too; toolsets only shape the list
  # the docs profile is the docs site's five tools (30 §10.1); public docs (no actor) only the docs reads
  @docs_profile ~w(docs.search docs.read docs.sections docs.script_api ops.describe)
  @public_docs ~w(docs.search docs.read docs.sections docs.script_api)

  defp allowed?(op, ctx) do
    docs_ok = ctx[:profile] != :docs or op.name in @docs_profile
    ro_ok = ctx[:read_only] != true or (op.risk == :read and op.name != "ops.call")
    docs_ok and ro_ok and (ctx[:actor] != nil or op.name in @public_docs)
  end

  defp toolset?(_op, :all), do: true

  defp toolset?(op, sets),
    do: "all" in sets or to_string(op.toolset) in sets or (op.core and "core" in sets)

  defp reaches?(_op, nil), do: true
  defp reaches?(op, actor), do: Catalog.visible?(actor, op)

  defp callable(name, ctx) do
    with {:ok, _tool, op} = ok <- Catalog.fetch(name),
         true <- allowed?(op, ctx) do
      if ctx[:actor] == nil or Catalog.scoped?(ctx.actor, op.permission),
        do: ok,
        else: {:step_up, op.permission}
    else
      _ -> {:error, -32_602, "unknown tool #{inspect(name)}", nil}
    end
  end

  defp call_tool(op, args, _params, %{actor: nil}) do
    # public docs profile (KET_MCP_PUBLIC_DOCS): no actor, only the docs reads, which read the local tree
    result =
      with {:ok, input} <- Ket.Ops.cast_input(op, Map.put(args, "org_id", "public")),
           do: op.module.run(nil, input, [])

    {:ok, tool_result(result)}
  end

  defp call_tool(op, args, params, ctx) do
    case Confirm.call(op, image_inline(op, args), params, ctx) do
      {:result, result} -> {:ok, tool_result(result)}
      {:input_required, result} -> {:ok, result}
      {:rpc_error, code, message} -> {:error, code, message, nil}
    end
  end

  # 15 §6.7: an `insights_export` PNG comes back inline, so the model can look at the chart
  defp image_inline(%{name: "insights.export"}, %{"format" => "png"} = args),
    do: Map.put(args, "inline", true)

  defp image_inline(_op, args), do: args

  @doc false
  # an Op result as a tools/call result; a PNG file (`content_type` image/png with `content_base64`, ≤ 1 MiB) is an
  # image content block instead of base64 text
  def tool_result({:ok, out}) do
    data = Catalog.json(out)
    {data, image} = image_block(data)

    base = %{
      "content" => [%{"type" => "text", "text" => Jason.encode!(data)} | image],
      "isError" => false
    }

    if is_map(data), do: Map.put(base, "structuredContent", data), else: base
  end

  def tool_result({:error, %Error{} = e}) do
    %{cause: cause, fix: fix} = Error.explain(e)

    data =
      Map.merge(Catalog.json(e.details), %{
        "code" => to_string(e.code),
        "message" => e.message,
        "cause" => cause,
        "fix" => Catalog.json(fix)
      })

    %{
      "content" => [
        %{"type" => "text", "text" => "#{e.code}: #{e.message}\n" <> Jason.encode!(data)}
      ],
      "structuredContent" => data,
      "isError" => true
    }
  end

  @image_max 1_048_576

  defp image_block(%{"content_type" => "image/png", "content_base64" => b64} = data)
       when is_binary(b64) and byte_size(b64) <= div(@image_max * 4, 3) + 4,
       do:
         {Map.delete(data, "content_base64"),
          [%{"type" => "image", "data" => b64, "mimeType" => "image/png"}]}

  defp image_block(data), do: {data, []}

  @doc false
  # a `%Ket.Error{}` as a JSON-RPC error (resources, prompts): not found / invalid input are -32602
  def rpc_error(%Error{code: code} = e) when code in [:not_found, :invalid_input, :invalid_id],
    do: {:error, -32_602, e.message, Catalog.json(Map.put(e.details, :code, code))}

  def rpc_error(%Error{} = e),
    do: {:error, -32_000, "#{e.code}: #{e.message}", %{"code" => to_string(e.code)}}

  @doc """
  Whether `actor` may open an MCP connection at all (07 §4.10): a member token (`pat`, OAuth `mcp`) or a `sat`
  whose scopes and grants cover `mcp:connect`. App keys (`sk`, `pk`) and agent tokens are refused.
  """
  @spec connect?(Actor.t()) :: boolean()
  def connect?(%Actor{kind: kind} = actor) when kind in [:member, :service_account, :mcp],
    do: Catalog.scoped?(actor, "mcp:connect") and Ket.Authz.any_grant?(actor, "mcp:connect")

  def connect?(_actor), do: false
end
