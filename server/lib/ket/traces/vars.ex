defmodule Ket.Traces.Vars do
  @moduledoc """
  The variables a request trace expression reads (13 §16.2): the KEX `vars:` schema (`schema/0`), the
  documented list behind `request_trace_settings.variables` (`list/0`), and `context/1`, which turns the flat
  `"request.type"` map a trace collects into the nested map the KIR evaluator reads. Absent values are null, and a
  comparison with null is false (05 §3.3, OD-47).
  """

  @vars [
    {"request.id", :string, "req_… id of the request"},
    {"request.type", :string,
     "ingest, flags, ofrep, computed, ai, api, mcp, git, otlp, webhook, objects, oauth, other"},
    {"request.route", :string,
     "route template, e.g. /ai/v1/chat/completions or /api/v1/flags/{key}"},
    {"request.listener", :string, "public (the admin port is never traced) or otlp_grpc"},
    {"request.method", :string, "HTTP method"},
    {"request.op", :string, "Op name of an API or MCP call, else \"\""},
    {"request.source", :string, "dashboard, scripts, custom_route, ai_proxy, other"},
    {"request.time", :number, "start, epoch ms"},
    {"request.hour", :number, "0-23 (UTC)"},
    {"request.weekday", :number, "1-7, ISO, Monday = 1 (UTC)"},
    {"request.ip", :string,
     "client IP after the trusted-proxy rules; request.ip.inCidr(\"10.0.0.0/8\")"},
    {"request.user_agent", :string, "User-Agent header"},
    {"request.bytes_in", :number, "request body bytes (Content-Length)"},
    {"request.sdk", :string, "SDK name/version the request names, else \"\""},
    {"response.status", :number, "HTTP status"},
    {"response.error_code", :string, "Ket error code or provider error class, \"\" when none"},
    {"response.duration_ms", :number, "root start to the last byte to the client"},
    {"response.ttfb_ms", :number, "root start to the first byte to the client"},
    {"response.post_ms", :number, "work after the response so far"},
    {"response.bytes_out", :number, "response body bytes"},
    {"response.streamed", :bool, "chunked or streamed response"},
    {"response.client_aborted", :bool, "the client went away before the end"},
    {"geo.country", :string, "ISO country code (CDN headers or GeoIP)"},
    {"geo.region", :string, "region"},
    {"geo.city", :string, "city"},
    {"geo.continent", :string, "continent code (CDN headers)"},
    {"geo.asn", :number, "autonomous system number"},
    {"edge.kind", :string,
     "the edge the request came through: railway (null without a trusted edge)"},
    {"edge.region", :string, "the edge's region, e.g. us-west2"},
    {"edge.queue_ms", :number,
     "time between the edge and Ket's start (X-Request-Start), clamped to 0..15 min"},
    {"replica.id", :string, "the Railway replica that served it (null off Railway)"},
    {"replica.region", :string, "the region of that replica"},
    {"auth.kind", :string, "pk, sk, pat, sat, vk, session, oauth, none"},
    {"auth.key_id", :string, "key_… or \"\""},
    {"auth.member_id", :string, "mem_… or \"\""},
    {"user.id", :string, "the end user the request names"},
    {"user.app_id", :string, "the app's own user id"},
    {"user.verified", :bool, "the user id is verified (user token)"},
    {"env.id", :string, "env_…"},
    {"env.kind", :string, "production, staging, development, custom"},
    {"project.id", :string, "prj_…"},
    {"ai.model", :string, "requested model"},
    {"ai.alias", :string, "resolved alias"},
    {"ai.provider", :string, "provider slug"},
    {"ai.upstream_model", :string, "served model"},
    {"ai.cache", :string, "hit, miss, bypass, semantic"},
    {"ai.attempts", :number, "upstream attempts"},
    {"ai.input_tokens", :number, "input tokens"},
    {"ai.output_tokens", :number, "output tokens"},
    {"ai.cost_micros", :number, "cost in micro-units of the billing currency"},
    {"ai.ttft_ms", :number, "time to first token"},
    {"scripts.ids", :list, "scr_ ids that ran on the request path"},
    {"scripts.hooks", :list, "hook ids that ran on the request path"},
    {"scripts.count", :number, "script invocations on the request path"},
    {"scripts.errors", :number, "of those, errors and timeouts"},
    {"scripts.max_ms", :number, "the slowest invocation"},
    {"scripts.chain_id", :string, "the request's script chain id"},
    {"scripts.grouped", :bool, "the chain ran grouped in one worker"},
    {"cache.hits", :list,
     "caches that answered: flags_snapshot, kex, vault, bundle, ai_response, shard_profile"},
    {"trace.span_count", :number, "spans recorded"},
    {"trace.error_count", :number, "spans that failed"},
    {"trace.client_traced", :bool,
     "the request carried a valid traceparent (the caller's trace)"},
    {"trace.client_sampled", :bool, "that traceparent's sampled flag"}
  ]

  @schema Map.new(@vars, fn {name, type, _} -> {name, type} end)

  @sources ~w(dashboard scripts custom_route ai_proxy other)

  @doc "The request sources of `source/1`, the `request_traces.list` filter's values."
  @spec sources() :: [String.t()]
  def sources, do: @sources

  @doc """
  Who sent a request, from its flat variables: `dashboard` (a member session, i.e. the Ket dashboard),
  `ai_proxy` (`/ai/`), `custom_route` (a script's HTTP route, `/c/v1/fn/`), `scripts` (a script actor, or an
  incoming webhook that script hooks handle), else `other`.
  """
  @spec source(map()) :: String.t()
  def source(v) do
    cond do
      v["auth.kind"] == "session" -> "dashboard"
      v["request.type"] == "ai" -> "ai_proxy"
      String.starts_with?(to_string(v["request.route"]), "/c/v1/fn/") -> "custom_route"
      v["auth.kind"] == "script" or v["request.type"] == "webhook" -> "scripts"
      true -> "other"
    end
  end

  @doc "The KEX variable schema (`Ket.Flags.Expr.compile/2` `vars:`)."
  @spec schema() :: %{String.t() => atom()}
  def schema, do: @schema

  @doc "Every variable with its type and meaning, in the 13 §16.2 order."
  @spec list() :: [%{name: String.t(), type: String.t(), description: String.t()}]
  def list,
    do: for({n, t, d} <- @vars, do: %{name: n, type: Atom.to_string(t), description: d})

  @doc """
  The evaluator context of flat variables (`%{"request.type" => "ai"}` → `%{"request" => %{"type" => "ai"}}`).
  Only declared variables are kept, so a value can never shadow a namespace.
  """
  @spec context(map()) :: map()
  def context(vars) do
    Enum.reduce(vars, %{}, fn {k, v}, acc ->
      case @schema do
        %{^k => _} ->
          [ns, field] = String.split(k, ".", parts: 2)
          Map.update(acc, ns, %{field => v}, &Map.put(&1, field, v))

        _ ->
          acc
      end
    end)
  end
end
