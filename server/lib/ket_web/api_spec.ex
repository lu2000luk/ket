defmodule KetWeb.ApiSpec do
  @moduledoc """
  OpenAPI document for the public HTTP API (01 §9.3, §9.4), generated, never hand-edited:

  - `/api/v1`: one operation per registered Op (`Ket.Ops.all/0`): `operationId` = Op name, tag = toolset, path
    params from the Op's `http` path, the other input fields as query params (GET, DELETE) or a JSON body (POST,
    PUT, PATCH), `200` with the output schema, `default` an RFC 9457 `Problem`. `events.tail` answers
    `text/event-stream` frames of its output schema. Op metadata rides along as vendor extensions (08 §3.1):
    `x-ket-permission`, `x-ket-scope`, `x-ket-risk`, `x-ket-confirm`, and when set `x-ket-dry-run`,
    `x-ket-idempotent`, `x-ket-long-running`, `x-ket-sensitive` (sudo mode), `x-ket-secret-output`,
    `x-ket-approval`, `x-ket-sunset` (plus `deprecated`), and `x-ket-page` (`{items, cursor}`) on list Ops
    (`page/2`). Every Op also carries `x-ket-errors` (the `Ket.Error` codes it can answer, `errors/1`) and
    `x-ket-examples` (its examples' `{input, note}`); the `200` response has their outputs as `examples`.
  - `api_routes/0`: `POST /api/v1/batch` (`api.batch`), `GET /api/v1/openapi.json` (`api.openapi`) and
    `GET /api/v1/ops` (`api.ops`) of `KetWeb.OpsRouter`, plus the dashboard sign-in and bootstrap routes of
    `KetWeb.Session` (`api.instance`, `api.me`, `api.session.*`, `api.me.*`).
  - The edge prefixes (`/i/v1`, `/f/v1`, `/ofrep/v1`, `/otlp/v1`, `/logpush/v1`, `/c/v1`): `edge/0`, hand-written from `KetWeb.Edge.Router`
    and its sub-routers, bodies described loosely (they are SDK wire formats, documented in their modules).

  Regenerate the committed file (CI job `openapi` fails when it is stale):
  `MIX_ENV=test mix openapi.spec.json --spec KetWeb.ApiSpec --pretty priv/openapi/ket.json`, then the
  `@ket/api` client from it: `pnpm --filter @ket/api generate`.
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
      Enum.reduce(op_operations() ++ api_operations() ++ edge_operations(), %{}, fn {method, path,
                                                                                     op},
                                                                                    acc ->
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
        |> Kernel.++([
          %Tag{name: "api", description: "App API plumbing: the batch call and this document"},
          %Tag{name: "edge", description: "SDK and app endpoints (01 §2.3)"}
        ]),
      components: %Components{
        schemas: %{"Problem" => problem()},
        securitySchemes: %{
          "bearer" => %SecurityScheme{
            type: "http",
            scheme: "bearer",
            description:
              "a `ket_sk_` secret key or a member token; `ket_pk_` public keys on the edge routes that accept them"
          },
          "cookie" => %SecurityScheme{
            type: "apiKey",
            in: "cookie",
            name: "ket_session",
            description:
              "the dashboard session (`POST /api/v1/session`); every non-GET call also sends `x-ket-csrf` from `/api/v1/me`"
          }
        }
      },
      security: [%{"bearer" => []}, %{"cookie" => []}]
    }
    |> OpenApiSpex.resolve_schema_modules()
    |> describe_common()
  end

  # Response fields that mean the same in every Op; a schema's own description wins.
  @common_times %{
    created_at: "when it was created",
    inserted_at: "when it was created",
    updated_at: "when it was last changed",
    started_at: "when it started",
    finished_at: "when it ended"
  }
  @common_strings %{
    env_id: "the environment it belongs to (`env_…`)",
    project_id: "the project it belongs to (`prj_…`)",
    org_id: "the organization it belongs to (`org_…`)"
  }

  defp describe_common(%OpenApi{} = spec) do
    paths =
      Map.new(spec.paths, fn {path, item} ->
        ops = for {method, %Operation{} = op} <- Map.from_struct(item), do: {method, common(op)}
        {path, struct(item, ops)}
      end)

    schemas = Map.new(spec.components.schemas, fn {name, s} -> {name, common(s)} end)
    %{spec | paths: paths, components: %{spec.components | schemas: schemas}}
  end

  defp common(%Operation{responses: %{200 => %Response{content: %{} = content} = ok}} = op) do
    content =
      Map.new(content, fn {type, media} -> {type, %{media | schema: common(media.schema)}} end)

    %{op | responses: Map.put(op.responses, 200, %{ok | content: content})}
  end

  defp common(%Schema{} = s) do
    props =
      s.properties &&
        Map.new(s.properties, fn {name, p} ->
          {name, p |> common() |> default_description(name)}
        end)

    %{
      s
      | properties: props,
        items: common(s.items),
        allOf: s.allOf && Enum.map(s.allOf, &common/1)
    }
  end

  defp common(other), do: other

  defp default_description(%Schema{description: nil, type: :string} = s, name) do
    texts = if s.format == :"date-time", do: @common_times, else: @common_strings
    %{s | description: texts[name]}
  end

  defp default_description(s, _name), do: s

  @public ~w(shares.view shares.export peering.request_create peering.request_status
             legal.verify_hash)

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
         deprecated: if(op.deprecated, do: true),
         # 08 §2.14: the share token in the body is the credential; pairing requests (21 §8.3) have none
         security: if(op.name in @public, do: []),
         extensions: extensions(op, input),
         parameters: params,
         requestBody: body,
         responses: %{
           200 => %Response{
             description: op.summary,
             content: %{media => %MediaType{schema: op.output, examples: output_examples(op)}}
           },
           :default => error_response()
         }
       }}
    end
  end

  defp output_examples(op) do
    examples =
      for {%{output: out} = ex, i} <- Enum.with_index(op.examples, 1),
          into: %{},
          do: {"example#{i}", %OpenApiSpex.Example{summary: ex[:note], value: out}}

    if examples != %{}, do: examples
  end

  @doc """
  The `Ket.Error` codes Op `op` can answer (`x-ket-errors`, 08 §3.1): the ones every call can get (credentials,
  authz, input, missing target, rate limit, internal) plus those its metadata implies.
  """
  def errors(op) do
    {method, _path} = op.http
    write? = op.risk != :read
    models? = Enum.any?(op.exposure, &(&1 in [:mcp, :agent]))

    [
      {:payload_too_large, method in [:post, :put, :patch]},
      {:conflict, write? or op.idempotent},
      {:confirmation_required, models? and (write? or op.confirm != :never)},
      {:approval_required, op.approval},
      {:reauth_required, op.sensitive}
    ]
    |> Enum.flat_map(fn {code, on?} -> if on?, do: [code], else: [] end)
    |> Kernel.++(~w(invalid_input unauthenticated forbidden not_found rate_limited internal)a)
    |> Enum.map(&Atom.to_string/1)
    |> Enum.sort()
  end

  # 08 §3.1 vendor extensions: the Op facts docs, `@ket/api`, MCP and the agent share
  defp extensions(op, %Schema{} = input) do
    %{
      "x-ket-permission" => op.permission,
      "x-ket-scope" => to_string(op.scope),
      "x-ket-risk" => to_string(op.risk),
      "x-ket-confirm" => to_string(op.confirm),
      "x-ket-dry-run" => op.dry_run,
      "x-ket-idempotent" => op.idempotent,
      "x-ket-long-running" => op.long_running,
      "x-ket-sensitive" => op.sensitive,
      "x-ket-secret-output" => op.secret_output,
      "x-ket-approval" => op.approval,
      "x-ket-errors" => errors(op),
      "x-ket-examples" => Enum.map(op.examples, &Map.take(&1, [:input, :note])),
      "x-ket-page" => page(input, op.output.schema(), op.page_items),
      "x-ket-sunset" =>
        op.deprecated && op.deprecated[:sunset] && Date.to_iso8601(op.deprecated.sunset)
    }
    |> Map.reject(fn {_, v} -> is_nil(v) or v == false end)
  end

  @doc """
  The page shape of a list Op (01 §9.4: `limit`/`after` in, the items array plus `next` out): `%{"items" => key,
  "cursor" => "next"}`, nil for other Ops. `items` (the Op's `page_items`) names the paged array when the output
  has several.
  """
  def page(input, output, items \\ nil)

  def page(%Schema{properties: in_props}, %Schema{properties: out_props}, items) do
    arrays = for {k, s} <- out_props || %{}, array?(s), do: to_string(k)

    if Map.has_key?(in_props || %{}, :after) and Map.has_key?(out_props || %{}, :next),
      do: paged(items, arrays)
  end

  def page(_input, _output, _items), do: nil

  defp paged(nil, [one]), do: %{"items" => one, "cursor" => "next"}
  defp paged(nil, _arrays), do: nil

  defp paged(key, arrays),
    do: if(to_string(key) in arrays, do: %{"items" => to_string(key), "cursor" => "next"})

  defp array?(%Schema{type: :array}), do: true
  defp array?(mod) when is_atom(mod) and mod not in [nil, true, false], do: array?(mod.schema())
  defp array?(_schema), do: false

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
        cause: %Schema{type: :string, description: "why it happened"},
        fix: %Schema{
          type: :object,
          description: "how to fix it",
          properties: %{
            text: %Schema{type: :string},
            command: %Schema{type: :string, description: "a command to run on the server"},
            setting: %Schema{type: :string, description: "the env var or setting to change"},
            page: %Schema{
              type: :object,
              description: "the dashboard page that solves it",
              properties: %{
                path: %Schema{
                  type: :string,
                  description: "a route, with `$org`, `$project` and `$env` to fill in"
                },
                label: %Schema{type: :string}
              }
            },
            docs: %Schema{type: :string, description: "a page below `docs/`"}
          },
          required: [:text]
        },
        request_id: %Schema{
          type: :string,
          description: "the `x-request-id` of the call, for support and logs"
        },
        details: %Schema{
          type: :object,
          description: "e.g. `errors: [{path, message}]` for invalid_input"
        }
      },
      required: [:type, :title, :status, :code]
    }

  @doc "The non-Op `/api/v1` routes of `KetWeb.OpsRouter` in the document, as `{method, path}`."
  def api_routes, do: for({m, p, _} <- api_operations(), do: {m, p})

  defp api_operations do
    batch_in = %Schema{
      title: "BatchInput",
      type: :object,
      additionalProperties: false,
      required: [:ops],
      properties: %{
        ops: %Schema{
          type: :array,
          minItems: 1,
          maxItems: 50,
          items: %Schema{
            type: :object,
            additionalProperties: false,
            required: [:name],
            properties: %{
              name: %Schema{type: :string, description: "the Op name (`flags.get`)"},
              input: %Schema{
                type: :object,
                description: "the Op's whole input, path params included"
              }
            }
          }
        }
      }
    }

    batch_out = %Schema{
      title: "BatchOutput",
      type: :object,
      required: [:results],
      properties: %{
        results: %Schema{
          type: :array,
          description: "one per call, in order",
          items: %Schema{
            type: :object,
            required: [:ok],
            properties: %{
              ok: %Schema{type: :boolean},
              output: %Schema{description: "the Op's output when ok"},
              error: @problem
            }
          }
        }
      }
    }

    [
      {:post, "/api/v1/batch",
       %Operation{
         operationId: "api.batch",
         summary: "Run up to 50 Ops in one request",
         description:
           "Each call is authorized, audited and rate-limited (one token per call) on its own; not atomic, " <>
             "results in order. Streaming Ops (`events.tail`) are refused per item.",
         tags: ["api"],
         requestBody: %RequestBody{
           required: true,
           content: %{"application/json" => %MediaType{schema: batch_in}}
         },
         responses: %{
           200 => %Response{
             description: "the results",
             content: %{"application/json" => %MediaType{schema: batch_out}}
           },
           :default => error_response()
         }
       }},
      {:get, "/api/v1/ops",
       %Operation{
         operationId: "api.ops",
         summary: "The Op catalog",
         description:
           "Public, cacheable: `{items: [{name, summary, permission, scope, risk, confirm, dry_run, sensitive, " <>
             "toolset, method, path, deprecated}]}` for UI gating and command palettes.",
         tags: ["api"],
         security: [],
         responses: %{
           200 => %Response{
             description: "the catalog",
             content: %{"application/json" => %MediaType{schema: %Schema{type: :object}}}
           }
         }
       }}
    ] ++
      session_operations() ++
      [
        {:get, "/api/v1/openapi.json",
         %Operation{
           operationId: "api.openapi",
           summary: "This OpenAPI document",
           description: "Public, cacheable, `ETag` / `If-None-Match`.",
           tags: ["api"],
           security: [],
           responses: %{
             200 => %Response{
               description: "the document",
               content: %{"application/json" => %MediaType{schema: %Schema{type: :object}}}
             }
           }
         }}
      ]
  end

  # `KetWeb.Session` (08 §2.6, §2.8): {method, path, id, summary, auth, body?, description}
  @session [
    {:get, "/api/v1/instance", "api.instance", "Instance facts", :public, false,
     "`{version, auth_methods, setup_required, source_url, docs_url}` (AGPL §13 source link; the docs site when one is set)."},
    {:post, "/api/v1/session", "api.session.create", "Sign in", :public, true,
     "`{email, password}` → sets the `ket_session` cookie, answers the `/me` document."},
    {:delete, "/api/v1/session", "api.session.delete", "Sign out", :cookie, false,
     "Ends the session and clears the cookie (204)."},
    {:post, "/api/v1/session/reauth", "api.session.reauth", "Enter sudo mode", :cookie, true,
     "`{password}` → sensitive Ops (`x-ket-sensitive`) work for 10 minutes; answers `/me`."},
    {:get, "/api/v1/me", "api.me", "The calling member", :member, false,
     "Member, orgs → projects → environments with roles and permissions, `socket_token`; with the cookie also " <>
       "`csrf_token` and `session`, with a member token `credential: {key_id, kind}`."},
    {:patch, "/api/v1/me", "api.me.update", "Update the profile", :cookie, true,
     "`{name}`; answers `/me`."},
    {:post, "/api/v1/me/password", "api.me.password", "Change the password", :cookie, true,
     "`{current_password, new_password}`; ends the member's other sessions (204)."},
    {:get, "/api/v1/me/sessions", "api.me.sessions", "The member's sessions", :cookie, false,
     "`{items: [{id, ip, user_agent, inserted_at, last_seen_at, expires_at, current}]}`."},
    {:delete, "/api/v1/me/sessions/{id}", "api.me.sessions.delete", "Revoke a session", :cookie,
     false, "204."}
  ]

  defp session_operations do
    for {method, path, id, summary, auth, body?, desc} <- @session do
      params =
        if String.contains?(path, "{id}"),
          do: [param(:id, :path, %Schema{type: :string, description: "`mss_` id"}, true)],
          else: []

      {method, path,
       %Operation{
         operationId: id,
         summary: summary,
         description: desc,
         tags: ["api"],
         security: session_security(auth),
         parameters: params,
         requestBody:
           if body? do
             %RequestBody{
               required: true,
               content: %{"application/json" => %MediaType{schema: %Schema{type: :object}}}
             }
           end,
         responses: %{
           200 => %Response{
             description: summary,
             content: %{"application/json" => %MediaType{schema: %Schema{type: :object}}}
           },
           :default => error_response()
         }
       }}
    end
  end

  defp session_security(:public), do: []
  defp session_security(:cookie), do: [%{"cookie" => []}]
  defp session_security(:member), do: [%{"cookie" => []}, %{"bearer" => []}]

  # {method, path, summary, request media types (nil: no body), response media, description}
  @json ["application/json"]
  @ingest ["application/json", "application/vnd.ket.kpk", "text/plain"]
  @form_types ["application/json", "multipart/form-data", "application/x-www-form-urlencoded"]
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
     "`{context, keys?, client_only?, exposures?, include?: [\"surveys\"]}` → `{version, flags: {key: result}, surveys?}` (05 §6.2, 06 §3.5)."},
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
    {:post, "/otlp/v1/traces", "OTLP/HTTP traces", ["application/x-protobuf", "application/json"],
     "application/x-protobuf",
     "OpenTelemetry ExportTraceServiceRequest; gzip, deflate or zstd; public or secret key (12 §6.2)."},
    {:post, "/otlp/v1/logs", "OTLP/HTTP logs", ["application/x-protobuf", "application/json"],
     "application/x-protobuf", "OpenTelemetry ExportLogsServiceRequest; public or secret key."},
    {:post, "/otlp/v1/metrics", "OTLP/HTTP metrics",
     ["application/x-protobuf", "application/json"], "application/x-protobuf",
     "OpenTelemetry ExportMetricsServiceRequest; secret key only."},
    {:post, "/logpush/v1/{dataset}", "Cloudflare Logpush delivery", ["application/x-ndjson"],
     "application/json",
     "NDJSON rows of one Logpush dataset, gzipped or plain; the secret key of a `cloudflare_logpush` job in `Authorization` only (28 §10)."},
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
     "The token from an export download link is the only credential; 404 when invalid, 410 when expired."},
    {:get, "/api/v1/script-ctx/{token}", "Read the whole ctx of an external script delivery", nil,
     "application/json",
     "`data.ctx_url` of a delivery whose ctx was cut (`ctx_truncated`): the token is the only credential, works once and expires after 15 minutes; 404 after that."},
    {:put, "/api/v1/uploads/{token}", "Upload an object (presigned link)",
     ["application/octet-stream"], "application/json",
     "The token from an upload link (artifacts.create_upload) is the only credential; the body replaces the object. 404 when invalid, 410 when expired, 413 over the link's byte cap."},
    {:post, "/api/v1/messaging/callbacks/{provider}/{chn_id}", "Email provider callback",
     ["application/json", "text/plain"], "application/json",
     "Delivery events from `ses` (SNS), `postmark`, `resend`, `sendgrid` or `mailgun` for a channel connection; the provider's signature with the connection's callback credentials is the only credential (401 otherwise). `{events, applied}`."},
    {:get, "/r/{code}", "Referral share link", nil, "application/json",
     "302 to the referral program's destination with `ket_ref=<code>` and a `$referral_click` event; 404 for an unknown code or a paused program (05 §14.1)."},
    {:get, "/l/{slug}", "Tracked short link", nil, "application/json",
     "302 to the link's destination with its UTMs and a `$link_click` event; 404 when unknown, archived or expired (05 §14.2)."},
    {:get, "/l/v1/c/{token}", "Message link click", nil, "text/plain",
     "A tracked link in a sent message: the signed token (delivery, link index, URL) is the only credential; 302 to the URL and the delivery becomes `clicked`; 404 for a bad token."},
    {:get, "/p/v1/prefs/{token}", "Preference center", nil, "text/html",
     "The Ket-hosted preference center of `{{ ket.preferences_url }}` (no JavaScript): the project's subscription topics per channel with the user's status and \"unsubscribe from all\". The signed token (env, user, 90 days) is the only credential; 404 for a bad or expired token."},
    {:post, "/p/v1/prefs/{token}", "Save preferences", ["application/x-www-form-urlencoded"],
     "text/html",
     "The preference center form: `s[<topic>][<channel>]=1` for each opted-in topic and channel (the others are opted out), `action=all` to unsubscribe from all. Saved before the answer."},
    {:get, "/p/v1/u/{token}", "Unsubscribe page", nil, "text/html",
     "The page of `{{ ket.unsubscribe_url }}`: asks to confirm (a GET never unsubscribes)."},
    {:post, "/p/v1/u/{token}", "Unsubscribe (RFC 8058 one-click)",
     ["application/x-www-form-urlencoded", "multipart/form-data"], "text/html",
     "Unsubscribes synchronously: from the message's topic when the token names one, else from all marketing messages. A `List-Unsubscribe=One-Click` body (a mail client) gets an empty 200."},
    {:get, "/p/v1/dsr/{org}/{project}/{form}", "Data request form page", nil, "text/html",
     "The hosted page of a published form (no JavaScript needed) in the wanted language (`?lang=`, `Accept-Language`); `?type=` preselects a request type. 404 for an unknown form, 410 with its closing text for a closed one."},
    {:post, "/p/v1/dsr/{org}/{project}/{form}", "Send the data request form page",
     ["application/x-www-form-urlencoded", "multipart/form-data"], "text/html",
     "What the page posts: the fields of `submit` and `step` (`submit`, `verify`, `resend`). 303 to the next page; the form again with an error at every wrong field."},
    {:get, "/p/v1/dsr/widget.js", "Data request form widget", nil, "text/javascript",
     "The script of the `script` snippet (`dsr_forms.embed_code`): `data-form` is the form's address, `data-trigger` a selector that opens it as a dialog. Cached for a year with `?v=<hash>`, else an hour."},
    {:get, "/p/v1/dsr/verify/{token}", "Confirm a data request", nil, "text/html",
     "The page of the emailed link: asks to confirm (a GET never confirms). 404 for a wrong or expired token."},
    {:get, "/p/v1/dsr/status/{token}", "Data request status page", nil, "text/html",
     "The state of one request, and the reply form when something was asked."},
    {:get, "/p/v1/dsr/download/{token}", "Data export page", nil, "text/html",
     "Asks for the code of the other email; its POST answers a page with the 15-minute link."},
    {:get, "/p/v1/dsr/{org}/{project}/{form}.json", "Data request form", nil, "application/json",
     "The published form in the wanted language (`?lang=`, `Accept-Language`) with an `ETag`: request types, fields, jurisdictions, strings, theme, captcha; with `?html=1` also `html`, the form as the widget shows it. The header `ket-form-token` goes back as `form_token`; `ket-form-jurisdiction` is the one to preselect. 404 for an unknown form, 410 for a closed one. Browsers need an origin of `protection.allowed_origins`."},
    {:post, "/p/v1/dsr/{org}/{project}/{form}/submit", "Submit a data request form", @form_types,
     "application/json",
     "`{type, jurisdiction, identity: {email, app_user_id}, answers: {<key>: …}, locale, form_token, user_token, captcha_token}`; documents as multipart `files[<key>]`. 202 `{status: check_email | received, submission, verify: link | code | null, status_url, message}`, the same whether the person is known or not; 400 with `details.fields` `{<key>: <error code>}`, or `details.reason: form_token` when the form was open for over a day or published again (send again with `details.form_token`); 403 for the captcha; 429 over a limit."},
    {:post, "/p/v1/dsr/{org}/{project}/{form}/verify", "Confirm a data request by code",
     @form_types, "application/json",
     "`{submission, code}` with the 6-digit code of the email: `{status, status_url}`. Every failure answers the same 400."},
    {:post, "/p/v1/dsr/{org}/{project}/{form}/resend", "Send the confirmation again", @form_types,
     "application/json", "`{submission}`: always 202, sent within the form's email limits."},
    {:post, "/p/v1/dsr/verify/{token}", "Confirm a data request by link", nil, "application/json",
     "The token of the emailed link: `{status, status_url}`; 404 for a wrong or expired one. Only a POST confirms."},
    {:get, "/p/v1/dsr/status/{token}.json", "Data request status", nil, "application/json",
     "What the requester may know: type, state, dates, the rejection reason or the open question, whether an export can be downloaded."},
    {:post, "/p/v1/dsr/status/{token}/reply", "Answer a question about a data request",
     @form_types, "application/json",
     "`{text}`, documents as multipart `files[<key>]`; 409 when nothing was asked."},
    {:post, "/p/v1/dsr/download/{token}", "Download a data export", @form_types,
     "application/json",
     "The token of the emailed link and `{code}` of the other email: `{url, expires_at}`, a 15-minute link to the zip."},
    {:get, "/p/v1/legal/{org}/{project}/{slug}", "Published legal document", nil, "text/html",
     "The published version of a document (`legal_documents.publish`) as a page without JavaScript, with its earlier versions and changes; `ETag` / If-None-Match. 404 when it is not published."},
    {:get, "/p/v1/legal/{org}/{project}/{slug}.md", "Published legal document as Markdown", nil,
     "text/markdown", "The published text."},
    {:get, "/p/v1/legal/{org}/{project}/{slug}.json", "Published legal document as JSON", nil,
     "application/json",
     "`{title, type, locale, version, published_at, markdown, html, versions}`; readable from any origin."},
    {:get, "/p/v1/legal/{org}/{project}/{slug}.pdf", "Published legal document as PDF", nil,
     "application/pdf", "The published version's file."},
    {:get, "/p/v1/legal/{org}/{project}/{slug}/v/{version}",
     "Earlier version of a legal document", nil, "text/html",
     "Any version that was published, also as `.md`, `.json` and `.pdf`. 404 for a version that never was."},
    {:post, "/p/v1/legal/{org}/{project}/{slug}/subscribe", "Subscribe to sub-processor changes",
     ["application/x-www-form-urlencoded"], "text/html",
     "`{email}` from the form of a sub-processor list: mails a link to confirm. The answer is the same whether the address is known or not; 429 over the limit."},
    {:get, "/p/v1/legal/subscription/{token}", "Confirm a subscription", nil, "text/html",
     "The page of the emailed link; only its POST confirms."},
    {:post, "/p/v1/legal/subscription/{token}", "Confirm a subscription",
     ["application/x-www-form-urlencoded"], "text/html", "Confirms the address."},
    {:get, "/p/v1/legal/unsubscribe/{token}", "Stop sub-processor notices", nil, "text/html",
     "The page of the link in every notice; only its POST unsubscribes."},
    {:post, "/p/v1/legal/unsubscribe/{token}", "Stop sub-processor notices",
     ["application/x-www-form-urlencoded"], "text/html",
     "Unsubscribes; also the RFC 8058 one-click target."},
    {:get, "/p/v1/legal/objection/{token}", "Object to a sub-processor change", nil, "text/html",
     "The page of the objection link in a notice: what changes and the form."},
    {:post, "/p/v1/legal/objection/{token}", "Object to a sub-processor change",
     ["application/x-www-form-urlencoded"], "text/html",
     "`{text, name}`: files a legal request (`legal_requests.list`) for a member to decide."},
    {:get, "/p/v1/legal/{org}/{project}/request/{slug}", "Request an agreement", nil, "text/html",
     "The page where a customer asks for a document (`legal_request_pages.publish`), without JavaScript: `?document=` (a template key), `?lang=`. 404 when it was never published, 410 when closed."},
    {:post, "/p/v1/legal/{org}/{project}/request/{slug}", "Send a request for an agreement",
     ["application/x-www-form-urlencoded"], "text/html",
     "The fields of the form with its `form_token`: mails a link or a code and redirects (303). The answer is the same whoever is known; 422 with the form and its errors, 429 over a limit."},
    {:get, "/p/v1/legal/request/{token}", "Confirm a request for an agreement", nil, "text/html",
     "The page after sending, or the page of the mailed link; only its POST confirms."},
    {:post, "/p/v1/legal/request/{token}", "Confirm a request for an agreement",
     ["application/x-www-form-urlencoded"], "text/html",
     "`{step: code, code}`, `{step: resend}`, or the confirmation of the mailed link: redirects to the status page."},
    {:get, "/p/v1/legal/status/{token}", "Status of a request for an agreement", nil, "text/html",
     "The filled document to check, then how the request stands, with the reason of a rejection and the links to sign and to download. `/edit` changes the answers, `/preview.pdf` is the draft, `/signed.pdf` the file signed at an e-signature service."},
    {:post, "/p/v1/legal/status/{token}", "Send a checked request for an agreement",
     ["application/x-www-form-urlencoded"], "text/html",
     "Issues the document at once and redirects to its signature page, or leaves it to a member."}
  ]

  @doc "The edge routes in the document, as `{method, path}`."
  def edge_routes, do: for({m, p, _, _, _, _} <- @edge, do: {m, p})

  # path params of the static @edge route table
  # sobelow_skip ["DOS.StringToAtom"]
  defp edge_operations do
    for {method, path, summary, req, resp, desc} <- @edge do
      params =
        for [_, name] <- Regex.scan(~r/\{(\w+)\}/, path),
            do: param(String.to_atom(name), :path, nil, true)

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
