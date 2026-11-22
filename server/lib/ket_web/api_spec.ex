defmodule KetWeb.ApiSpec do
  @moduledoc """
  OpenAPI document for the public HTTP API (01 §9.3, §9.4), generated, never hand-edited:

  - `/api/v1`: one operation per registered Op (`Ket.Ops.all/0`): `operationId` = Op name, tag = toolset, path
    params from the Op's `http` path, the other input fields as query params (GET, DELETE) or a JSON body (POST,
    PUT, PATCH), `200` with the output schema, `default` an RFC 9457 `Problem`. `events.tail` answers
    `text/event-stream` frames of its output schema.
  - The edge prefixes (`/i/v1`, `/f/v1`, `/ofrep/v1`, `/c/v1`): `edge/0`, hand-written from `KetWeb.Edge.Router`
    and its sub-routers, bodies described loosely (they are SDK wire formats, documented in their modules).

  Regenerate the committed file (CI job `openapi` fails when it is stale):
  `MIX_ENV=test mix openapi.spec.json --spec KetWeb.ApiSpec --pretty priv/openapi/ket.json`.
  """
  @behaviour OpenApiSpex.OpenApi

  alias OpenApiSpex.{
    Components,
    Info,
    MediaType,
    OpenApi,
    Operation,
    Parameter,
    PathItem,
    Reference,
    RequestBody,
    Response,
    Schema,
    SecurityScheme,
    Tag
  }

  @problem %Reference{"$ref": "#/components/schemas/Problem"}

  @impl true
  def spec do
    paths =
      Enum.reduce(op_operations() ++ edge_operations(), %{}, fn {method, path, op}, acc ->
        Map.update(acc, path, struct(PathItem, [{method, op}]), &Map.put(&1, method, op))
      end)

    %OpenApi{
      info: %Info{title: "Ket", version: "0.1.0"},
      paths: paths,
      tags:
        Ket.Ops.all()
        |> Enum.map(& &1.toolset)
        |> Enum.uniq()
        |> Enum.map(&%Tag{name: to_string(&1)})
        |> Kernel.++([%Tag{name: "edge", description: "SDK and app endpoints (01 §2.3)"}]),
      components: %Components{
        schemas: %{"Problem" => problem()},
        securitySchemes: %{
          "bearer" => %SecurityScheme{
            type: "http",
            scheme: "bearer",
            description:
              "a `ket_sk_` secret key or a member token; `ket_pk_` public keys on the edge routes that accept them"
          }
        }
      },
      security: [%{"bearer" => []}]
    }
    |> OpenApiSpex.resolve_schema_modules()
  end

  @doc false
  # `{method, "/api/v1/.../{param}", %Operation{}}` for every registered Op
  # path params of the compile-time Op registry
  # sobelow_skip ["DOS.StringToAtom"]
  def op_operations do
    for op <- Ket.Ops.all() do
      {method, path} = op.http
      %Schema{} = input = op.input.schema()
      props = input.properties || %{}
      required = input.required || []
      path_params = for ":" <> p <- String.split(path, "/"), do: String.to_atom(p)
      rest = Map.drop(props, path_params)

      params =
        Enum.map(path_params, &param(&1, :path, Map.get(props, &1), true)) ++
          query_params(method, rest, required)

      body = body(method, input, rest, Enum.reject(required, &(&1 in path_params)))

      media = if op.name == "events.tail", do: "text/event-stream", else: "application/json"

      {method, oas_path(path),
       %Operation{
         operationId: op.name,
         summary: op.summary,
         description: op.description,
         tags: [to_string(op.toolset)],
         parameters: params,
         requestBody: body,
         responses: %{
           200 => %Response{
             description: op.summary,
             content: %{media => %MediaType{schema: op.output}}
           },
           :default => error_response()
         }
       }}
    end
  end

  defp query_params(method, rest, required) when method in [:get, :delete],
    do: for({k, s} <- Enum.sort(rest), do: param(k, :query, s, k in required))

  defp query_params(_method, _rest, _required), do: []

  defp body(method, %Schema{} = input, rest, required)
       when method in [:post, :put, :patch] and rest != %{},
       do: %RequestBody{
         required: true,
         content: %{
           "application/json" => %MediaType{
             schema: %Schema{input | title: nil, properties: rest, required: required}
           }
         }
       }

  defp body(_method, _input, _rest, _required), do: nil

  defp oas_path(path),
    do: Regex.replace(~r/:([a-z_][a-z0-9_]*)/, path, "{\\1}")

  defp param(name, location, schema, required?),
    do: %Parameter{
      name: name,
      in: location,
      required: required?,
      schema: schema || %Schema{type: :string},
      description: if(is_struct(schema, Schema), do: schema.description)
    }

  defp error_response,
    do: %Response{
      description: "error (RFC 9457 problem details, `code` from `Ket.Error`)",
      content: %{"application/problem+json" => %MediaType{schema: @problem}}
    }

  defp problem,
    do: %Schema{
      title: "Problem",
      type: :object,
      properties: %{
        type: %Schema{type: :string, description: "`urn:ket:error:<code>`"},
        title: %Schema{type: :string},
        status: %Schema{type: :integer},
        code: %Schema{type: :string},
        details: %Schema{
          type: :object,
          description: "e.g. `errors: [{path, message}]` for invalid_input"
        }
      },
      required: [:type, :title, :status, :code]
    }

  # {method, path, summary, request media types (nil: no body), response media, description}
  @json ["application/json"]
  @ingest ["application/json", "application/vnd.ket.kpk", "text/plain"]
  @edge [
    {:get, "/i/v1/capabilities", "Ingest capabilities (codecs, limits)", nil, "application/json",
     "kpk versions, codecs, max body bytes and events; cacheable for a day."},
    {:post, "/i/v1/batch", "Ingest a batch of events", @ingest, "application/json",
     "JSON `{batch: [event...]}` or a kpk frame (`content-encoding` gzip, deflate-raw or zstd); public or secret key."},
    {:post, "/i/v1/e", "Ingest one event", @ingest, "application/json",
     "One logical event (02 §2.1)."},
    {:post, "/i/v1/import", "Import historical events", @ingest, "application/json",
     "Secret key only; explicit uuids and timestamps, no hooks (02 §5.1)."},
    {:post, "/i/v1/compat/posthog/e", "PostHog capture (compat)", @ingest, "application/json",
     nil},
    {:post, "/i/v1/compat/posthog/batch", "PostHog batch (compat)", @ingest, "application/json",
     nil},
    {:post, "/i/v1/compat/posthog/capture", "PostHog capture (compat)", @ingest,
     "application/json", nil},
    {:post, "/i/v1/compat/posthog/i/v0/e", "PostHog i/v0/e (compat)", @ingest, "application/json",
     nil},
    {:post, "/i/v1/compat/segment/v1/{type}", "Segment HTTP API (compat)", @json,
     "application/json",
     "`type` is track, identify, page, screen, group, alias, batch or their one-letter forms."},
    {:post, "/i/v1/envelope", "Crash envelope (Ket SDKs)", ["application/x-sentry-envelope"],
     "application/json", "Sentry envelope format, streamed, up to 25 MiB (06 §2.2)."},
    {:post, "/i/v1/sentry/api/{project}/envelope", "Sentry envelope (DSN compat)",
     ["application/x-sentry-envelope"], "application/json",
     "`x-sentry-auth` carries the public key."},
    {:post, "/i/v1/sentry/api/{project}/store", "Sentry store (DSN compat)", @json,
     "application/json", nil},
    {:post, "/i/v1/hooks/{id}", "Incoming webhook",
     ["application/json", "application/octet-stream"], "application/json",
     "Verified by the endpoint's scheme, then runs `webhooks.receive:<name>` (03 §6.2)."},
    {:post, "/f/v1/evaluate", "Evaluate flags", @json, "application/json",
     "`{context, keys?, client_only?, exposures?}` → `{version, flags: {key: result}}` (05 §6.2)."},
    {:get, "/f/v1/rules", "Flag rules payload (local evaluation)", nil, "application/json",
     "Secret key; gzip, ETag / If-None-Match (05 §4.3)."},
    {:post, "/f/v1/exposures", "Record flag exposures", @json, "application/json",
     "`{context, exposures: [{key, variant, ...}]}` → `{accepted}`."},
    {:get, "/f/v1/stream", "Flag change stream (SSE)", nil, "text/event-stream", nil},
    {:post, "/f/v1/stream", "Flag change stream for clients (SSE)", @json, "text/event-stream",
     nil},
    {:post, "/ofrep/v1/evaluate/flags", "OFREP bulk evaluation", @json, "application/json",
     "OpenFeature Remote Evaluation Protocol 0.4.0."},
    {:post, "/ofrep/v1/evaluate/flags/{key}", "OFREP single flag evaluation", @json,
     "application/json", "OpenFeature Remote Evaluation Protocol 0.4.0."},
    {:get, "/c/v1/values/{key}", "Read a global computed value", nil, "application/json",
     "`{key, value, version, updated_at, expires_at}`; ETag / If-None-Match."},
    {:get, "/c/v1/users/{app_user_id}/values", "Read a user's computed values", nil,
     "application/json", "`?keys=a,b` → `{values: {key: entry | null}}`."},
    {:post, "/c/v1/values:batch_get", "Batch-read computed values", @json, "application/json",
     "`{items: [{key, user?}]}` → `{items: [...]}`."},
    {:get, "/c/v1/users/{app_user_id}/kv", "Read User Store keys", nil, "application/json",
     "`?keys=a,b` → `{values: {key: {value, version, expires_at} | null}}`."},
    {:put, "/c/v1/users/{app_user_id}/kv/{key}", "Write a User Store key", @json,
     "application/json",
     "`{value, ttl_ms?, idem?}`, `If-Match: <version>` (0: must not exist); the users.kv_set Op."},
    {:get, "/c/v1/stream", "Computed value change stream (SSE)", nil, "text/event-stream",
     "`?keys=a,b[&user=…]`."},
    {:get, "/c/v1/socket", "Computed value change stream (WebSocket)", nil, "application/json",
     nil},
    {:get, "/c/v1/compute/{key}", "Read-through computed value", nil, "application/json", nil},
    {:get, "/c/v1/fn/{script}/{path}", "Script HTTP route", nil, "application/json",
     "A script's `http.route`; `path` may span several segments; every method is routed."},
    {:post, "/c/v1/fn/{script}/{path}", "Script HTTP route", @json, "application/json",
     "A script's `http.route`; `path` may span several segments; every method is routed."},
    {:get, "/api/v1/objects/{token}", "Download a stored object (presigned link)", nil,
     "application/octet-stream",
     "The token from an export download link is the only credential; 404 when invalid, 410 when expired."}
  ]

  @doc "The edge routes in the document, as `{method, path}`."
  def edge_routes, do: for({m, p, _, _, _, _} <- @edge, do: {m, p})

  # path params of the static @edge route table
  # sobelow_skip ["DOS.StringToAtom"]
  defp edge_operations do
    for {method, path, summary, req, resp, desc} <- @edge do
      params =
        for "{" <> rest <- String.split(path, "/"),
            do: param(String.trim_trailing(rest, "}") |> String.to_atom(), :path, nil, true)

      body =
        req &&
          %RequestBody{
            required: true,
            content:
              Map.new(req, &{&1, %MediaType{schema: %Schema{type: :string, format: :binary}}})
          }

      id = path |> String.trim_leading("/") |> String.replace(~r/[^a-z0-9]+/i, "_")

      {method, path,
       %Operation{
         operationId: "edge.#{id}.#{method}",
         summary: summary,
         description: desc,
         tags: ["edge"],
         parameters: params,
         requestBody: body,
         responses: %{
           200 => %Response{
             description: summary,
             content: %{resp => %MediaType{schema: %Schema{}}}
           },
           :default => error_response()
         }
       }}
    end
  end
end
