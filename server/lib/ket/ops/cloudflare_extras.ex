defmodule Ket.Ops.CloudflareTail.Schemas do
  @moduledoc false
  # shared schemas and examples of the `cloudflare_tail.*` Ops (28 §19 idea 1)
  alias Ket.Cloudflare.{Destinations, Remote}
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias OpenApiSpex.Schema

  def workers(d),
    do: %Schema{
      type: :array,
      minItems: 1,
      maxItems: 50,
      items: %Schema{type: :string, minLength: 1, maxLength: 255},
      description: d
    }

  def change_input(title),
    do: %{
      title: title,
      type: :object,
      properties: %{
        env_id: S.env_id(),
        id: S.str("the Tail Worker's destination id (`cfd_...`)"),
        workers: workers("the Workers, by name")
      },
      required: [:env_id, :id, :workers],
      additionalProperties: false
    }

  def results,
    do: %Schema{
      type: :array,
      description: "one result per Worker, in the order asked for",
      items: %Schema{
        type: :object,
        properties: %{
          script: S.str("the Worker's name"),
          account_id: S.str("its Cloudflare account"),
          ok: S.bool("false: see error; this Worker was not changed"),
          changed: S.bool("its settings differ from before; false = already so"),
          error: S.nstr("what went wrong and what to do"),
          reason: S.nstr("the error's reason, e.g. not_authorized or rate_limited"),
          request_id: S.nstr("Cloudflare's request id (`cf-ray`) of the change")
        }
      }
    }

  def guide,
    do: %Schema{
      type: :object,
      description: "the files and commands to deploy it by hand, without the key",
      properties: %{
        worker_js: S.str("the Worker's code (packages/cloudflare-tail), for index.js"),
        wrangler_toml: S.str("its wrangler.toml"),
        commands: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "what to run next to both files; the last one asks for the key"
        },
        consumer_toml: S.str("the lines each Worker to listen to needs in its wrangler.toml"),
        consumer_jsonc: S.str("the same for wrangler.jsonc"),
        docs_url: S.str("Cloudflare's guide to Tail Workers"),
        notes: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "what is wrong or still to do"
        }
      }
    }

  def result_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          script: "shop-api",
          account_id: S.ids().account,
          ok: true,
          changed: true,
          error: nil,
          reason: nil,
          request_id: "8f3a1c2d4e5f6071-AMS"
        },
        extra
      )

  def guide_example,
    do: %{
      worker_js: "export default { async tail(events, env, ctx) { ... } }",
      wrangler_toml: """
      name = "ket-tail"
      main = "index.js"
      compatibility_date = "2026-12-01"

      [vars]
      KET_URL = "https://ket.example.com/otlp/v1/logs"
      """,
      commands: ["npx wrangler deploy", "npx wrangler secret put KET_KEY"],
      consumer_toml: "[[tail_consumers]]\nservice = \"ket-tail\"\n",
      consumer_jsonc:
        "{\n  \"tail_consumers\": [\n    {\n      \"service\": \"ket-tail\"\n    }\n  ]\n}\n",
      docs_url: "https://developers.cloudflare.com/workers/observability/logs/tail-workers/",
      notes: []
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          name: "ket-tail",
          signal: "logs",
          mode: "tail",
          endpoint: "https://ket.example.com/otlp/v1/logs",
          integration_id: S.ids().install,
          cloudflare_ref: "ket-tail",
          account_id: S.ids().account,
          cloudflare: %{
            last_complete: nil,
            last_error: nil,
            error: nil,
            problem: nil,
            workers: ["shop-api"],
            checked_at: "2027-02-01T10:00:00Z"
          }
        },
        extra
      )

  @doc "`run/3` of attach and detach."
  def done(nil), do: S.alone()

  def done({d, results}) do
    changed = for r <- results, r.changed, do: r

    changes =
      if changed == [],
        do: :unchanged,
        else: %{
          workers: [nil, Enum.map(changed, & &1.script)],
          cloudflare_request_id: [nil, Enum.map(changed, & &1.request_id)]
        }

    {:ok, %{destination: Destinations.view(d), workers: results}, changes}
  end

  @doc "Destination `id`, when it is a Tail Worker Ket uploaded, with its connection."
  def managed(actor, target, id) do
    with {:ok, d} <- Destinations.get(target.env_id, id),
         :ok <- S.may_change(actor, target, d) do
      install = Remote.install(d)

      if d.mode == :tail and install != nil,
        do: {:ok, d, install},
        else:
          {:error,
           Ket.Error.new(
             :invalid_input,
             "#{d.name} is not a Tail Worker Ket uploaded, so Ket cannot attach it. Create one with " <>
               "cloudflare_tail.create and integration, or add tail_consumers to the Worker's Wrangler config " <>
               "(cloudflare_tail.guide).",
             %{reason: "not_managed"}
           )}
    end
  end
end

defmodule Ket.Ops.CloudflareTail.Create do
  @moduledoc "Op `cloudflare_tail.create` (28 §19 idea 1)."
  alias Ket.Cloudflare.{Destinations, TailWorker}
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareTail.Schemas, as: T
  alias Ket.Ops.Keys.Schemas, as: KeySchemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "CloudflareTailCreateInput",
      type: :object,
      properties: %{
        env_id: S.env_id(),
        name: %Schema{
          type: :string,
          minLength: 2,
          maxLength: 63,
          pattern: "^[a-z0-9][a-z0-9-]*[a-z0-9]$",
          description: "the Worker's name at Cloudflare (default ket-tail)"
        },
        integration:
          S.str(
            "a Cloudflare connection (id or name) that uploads it; needs integrations:admin where it lives. Without " <>
              "it you deploy it from the answer"
          ),
        account_id: S.account_id(),
        workers: T.workers("with integration: the Workers it listens to, by name"),
        sample_ratio: S.sample_ratio(),
        items_per_min: S.items_per_min("absent:"),
        service_map: S.service_map(),
        silence_after_s: S.silence_after_s("absent:")
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareTailCreateOutput",
      type: :object,
      properties: %{destination: Destination, workers: T.results(), guide: T.guide()}
    })
  end

  use Ket.Op,
    name: "cloudflare_tail.create",
    summary: "Create a Cloudflare Tail Worker",
    description: """
    A Tail Worker sends the outcome, logs and uncaught exceptions of other Workers to this environment as logs: for
    accounts without Logpush or the OTLP export, and for the Workers of a dispatch namespace. With integration Ket
    uploads it with a key of its own and adds it to workers, without a deploy; add tail_consumers to their Wrangler
    config too (guide), or their next deploy detaches it. Without integration the answer has the code, its
    wrangler.toml, the commands and the key, shown once. It is a destination of mode tail: change it with
    cloudflare_destinations.update, rotate_key and delete. Cloudflare needs the Workers Paid plan for Tail Workers.
    Needs keys:write too.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/cloudflare/tail"},
    risk: :write,
    toolset: :integrations,
    # the key must never reach a model's context
    exposure: [:rest],
    secret_output: true,
    undo: {:inverse, "cloudflare_destinations.delete"},
    examples: [
      %{
        input: %{env_id: S.ids().env_id, integration: "cloudflare", workers: ["shop-api"]},
        output: %{
          destination:
            S.created_example() |> Map.drop([:token, :header]) |> Map.merge(T.example()),
          workers: [T.result_example()],
          guide: T.guide_example()
        },
        note: "uploaded by Ket, listening to one Worker"
      }
    ]

  # Cloudflare is called before (outside) the Op's transaction
  @impl true
  def prepare(_actor, %{integration: nil}, opts), do: {:ok, opts}

  def prepare(actor, input, opts) do
    t = opts[:target]

    with :ok <- S.may_mint(actor, t),
         {:ok, install} <- S.link(actor, t, input.integration),
         {:ok, d, workers, req} <- TailWorker.create(t, install, attrs(actor, input)),
         do: {:ok, Keyword.put(opts, :cloudflare_tail, {d, workers, req})}
  end

  @impl true
  def run(actor, %{integration: nil} = input, opts) do
    t = opts[:target]
    name = input.name || TailWorker.default_name()

    with :ok <- S.may_mint(actor, t),
         :ok <- by_hand(input),
         attrs = actor |> attrs(input) |> Map.put(:mode, :tail),
         {:ok, {d, token}} <- Destinations.create_named(t, :logs, name, attrs) do
      {:ok, out(d |> Destinations.view() |> S.with_token(token), [], name), created(d)}
    end
  end

  def run(_actor, _input, opts) do
    case opts[:cloudflare_tail] do
      nil ->
        S.alone()

      {d, workers, req} ->
        requests = [req | Enum.map(workers, & &1.request_id)] |> Enum.filter(& &1)

        {:ok, out(Destinations.view(d), workers, d.name),
         Map.put(created(d), :cloudflare_request_id, [nil, requests])}
    end
  end

  defp out(view, workers, name),
    do: %{destination: view, workers: workers, guide: TailWorker.guide(name)}

  defp created(d), do: %{created: [nil, "#{d.id} #{d.name}"]}

  defp by_hand(%{account_id: nil, workers: nil}), do: :ok

  defp by_hand(_input),
    do:
      {:error,
       Ket.Error.new(
         :invalid_input,
         "account_id and workers only mean something with integration, the Cloudflare connection to use."
       )}

  defp attrs(actor, input) do
    input
    |> Map.take(
      ~w(name account_id workers sample_ratio items_per_min service_map silence_after_s)a
    )
    |> Map.put(:created_by, KeySchemas.creator_member(actor))
  end
end

defmodule Ket.Ops.CloudflareTail.Attach do
  @moduledoc "Op `cloudflare_tail.attach` (28 §19 idea 1)."
  alias Ket.Cloudflare.TailWorker
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareTail.Schemas, as: T

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(T.change_input("CloudflareTailAttachInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareTailAttachOutput",
      type: :object,
      properties: %{destination: Destination, workers: T.results()}
    })
  end

  use Ket.Op,
    name: "cloudflare_tail.attach",
    summary: "Attach a Tail Worker to Workers",
    description: """
    Adds a Tail Worker Ket uploaded to the tail_consumers of Workers, without a deploy: their next run is sent to
    Ket. Other Tail Workers stay. The next `wrangler deploy` of a Worker writes its own config over this, so commit
    the lines of cloudflare_tail.guide to its repository; Ket checks every five minutes and reports a Worker that was
    detached. Each Worker is changed on its own: look at ok and error of each.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/cloudflare/tail/:id/attach"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    undo: {:inverse, "cloudflare_tail.detach"},
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id, workers: ["shop-api"]},
        output: %{
          destination: S.destination_example(T.example()),
          workers: [T.result_example()]
        },
        note: "one Worker"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, d, install} <- T.managed(actor, opts[:target], input.id),
         {:ok, d, results} <- TailWorker.attach(d, install, input.workers),
         do: {:ok, Keyword.put(opts, :cloudflare_tail, {d, results})}
  end

  @impl true
  def run(_actor, _input, opts), do: T.done(opts[:cloudflare_tail])
end

defmodule Ket.Ops.CloudflareTail.Detach do
  @moduledoc "Op `cloudflare_tail.detach` (28 §19 idea 1)."
  alias Ket.Cloudflare.TailWorker
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareTail.Schemas, as: T

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(T.change_input("CloudflareTailDetachInput"))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareTailDetachOutput",
      type: :object,
      properties: %{destination: Destination, workers: T.results()}
    })
  end

  use Ket.Op,
    name: "cloudflare_tail.detach",
    summary: "Detach a Tail Worker from Workers",
    description: """
    Takes a Tail Worker Ket uploaded out of the tail_consumers of Workers, without a deploy. Other Tail Workers stay.
    Remove it from the Worker's Wrangler config too, or its next deploy attaches it again.
    cloudflare_destinations.delete detaches it everywhere and deletes it. Each Worker is changed on its own: look at
    ok and error of each.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/cloudflare/tail/:id/detach"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    undo: {:inverse, "cloudflare_tail.attach"},
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id, workers: ["shop-api"]},
        output: %{
          destination: S.destination_example(T.example(%{cloudflare: nil})),
          workers: [T.result_example()]
        },
        note: "one Worker"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, d, install} <- T.managed(actor, opts[:target], input.id),
         {:ok, d, results} <- TailWorker.detach(d, install, input.workers),
         do: {:ok, Keyword.put(opts, :cloudflare_tail, {d, results})}
  end

  @impl true
  def run(_actor, _input, opts), do: T.done(opts[:cloudflare_tail])
end

defmodule Ket.Ops.CloudflareTail.Guide do
  @moduledoc "Op `cloudflare_tail.guide` (28 §19 idea 1)."
  alias Ket.Cloudflare.{Destinations, TailWorker}
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareTail.Schemas, as: T

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareTailGuideInput",
      type: :object,
      properties: %{
        env_id: S.env_id(),
        id: S.str("a Tail Worker's destination id (default: the values for a new one)")
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareTailGuideOutput",
      type: :object,
      properties: %{guide: T.guide()}
    })
  end

  use Ket.Op,
    name: "cloudflare_tail.guide",
    summary: "Get the Tail Worker setup guide",
    description: """
    The code, wrangler.toml and commands to deploy Ket's Tail Worker by hand, and the tail_consumers lines each Worker
    to listen to needs in its Wrangler config, also when Ket uploaded the Tail Worker itself. Never contains a key:
    cloudflare_tail.create and cloudflare_destinations.rotate_key show it once.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cloudflare/tail/guide"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: S.ids().env_id},
        output: %{guide: T.guide_example()},
        note: "for a new Tail Worker"
      }
    ]

  @impl true
  def run(_actor, %{id: nil}, _opts),
    do: {:ok, %{guide: TailWorker.guide(TailWorker.default_name())}}

  def run(_actor, input, opts) do
    with {:ok, d} <- Destinations.get(opts[:target].env_id, input.id),
         do: {:ok, %{guide: TailWorker.guide(d.cloudflare_ref || d.name)}}
  end
end

defmodule Ket.Ops.CloudflareZones.Schemas do
  @moduledoc false
  # shared schemas of `cloudflare_zones.*` (28 §19 idea 7)
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias OpenApiSpex.Schema

  def zone,
    do: %Schema{
      type: :string,
      minLength: 1,
      maxLength: 255,
      description: "the zone's id or domain, in one of the connection's accounts"
    }

  def settings,
    do: %{
      enabled: S.bool("Cloudflare traces requests of the zone"),
      forward_context:
        S.bool(
          "Forward to origin: requests to the origin carry Cloudflare's `traceparent`, so Ket's traces continue it"
        ),
      propagation_policy: %Schema{
        type: :string,
        nullable: true,
        enum: ["accept", "authenticated", "reject"],
        description:
          "whether a caller's own `traceparent` is taken over at the edge: accept = from anyone, reject = never"
      },
      sampling_ratio: %Schema{
        type: :number,
        nullable: true,
        minimum: 0,
        maximum: 1,
        description: "the share of requests traced"
      },
      persist:
        S.bool("Cloudflare stores the traces too (counts toward its observability allowance)")
    }

  def output(title),
    do: %{
      title: title,
      type: :object,
      properties:
        Map.merge(settings(), %{
          zone_id: S.str("the zone's id"),
          zone: S.nstr("its domain"),
          changed_by_ket:
            S.bool("Ket changed these settings; cloudflare.remove puts the old ones back")
        })
    }

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          zone_id: "023e105f4ecef8ad9ca31a8372d0c353",
          zone: "example.com",
          enabled: true,
          forward_context: true,
          propagation_policy: "reject",
          sampling_ratio: 1,
          persist: false,
          changed_by_ket: true
        },
        extra
      )
end

defmodule Ket.Ops.CloudflareZones.List do
  @moduledoc "Op `cloudflare_zones.list` (28 §8.4, #588)."
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareWorkers.Schemas, as: W
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    schema = W.input("CloudflareZonesListInput", Page.search_input("domain"))
    OpenApiSpex.schema(%{schema | properties: Map.delete(schema.properties, :account_id)})
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareZonesListOutput",
      type: :object,
      properties: %{
        zones: %Schema{
          type: :array,
          description: "the zones by domain",
          items: %Schema{
            type: :object,
            properties: %{
              id: S.str("the zone's id"),
              name: S.str("its domain"),
              account_id: S.str("its Cloudflare account")
            }
          }
        },
        truncated:
          S.bool("the token reaches more zones than Ket reads (KET_CLOUDFLARE_API_MAX_PAGES)"),
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_zones.list",
    summary: "List the zones of a Cloudflare connection",
    description: """
    The zones (domains) in the accounts of a Cloudflare connection, read from Cloudflare now: the names and ids that
    cloudflare_logpush.create takes as scope_id, cloudflare_zones.set_tracing as zone and the connection's
    traffic_zones setting lists. Needs the token permission Zone Read.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/zones"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare"},
        output: %{
          zones: [
            %{
              id: "023e105f4ecef8ad9ca31a8372d0c353",
              name: "example.com",
              account_id: S.ids().account
            }
          ],
          truncated: false,
          next: nil
        },
        note: "one zone"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, install} <- Ket.Cloudflare.install(opts[:target], input.id),
         {:ok, {rows, next}, cut?} <- LogpushJobs.list_zones(install, Page.opts(input)),
         do: {:ok, %{zones: rows, truncated: cut?, next: next}}
  end
end

defmodule Ket.Ops.CloudflareZones.Tracing do
  @moduledoc "Op `cloudflare_zones.tracing` (28 §19 idea 7)."
  alias Ket.Cloudflare.ZoneTracing
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareWorkers.Schemas, as: W
  alias Ket.Ops.CloudflareZones.Schemas, as: Z

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    schema = W.input("CloudflareZonesTracingInput", %{zone: Z.zone()}, [:zone])
    OpenApiSpex.schema(%{schema | properties: Map.delete(schema.properties, :account_id)})
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Z.output("CloudflareZonesTracingOutput"))
  end

  use Ket.Op,
    name: "cloudflare_zones.tracing",
    summary: "Get a Cloudflare zone's trace settings",
    description: """
    Whether Cloudflare traces a zone's requests and sends its trace context on to the origin, read from Cloudflare
    now. With forward_context on, a request that passes the edge and then reaches Ket (or your own server) is one
    trace. Needs the token permission Zone Observability Read.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/zones/:zone/tracing"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare", zone: "example.com"},
        output: Z.example(%{enabled: false, forward_context: false, changed_by_ket: false}),
        note: "a zone without tracing"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, install} <- Ket.Cloudflare.install(opts[:target], input.id),
         do: ZoneTracing.get(install, input.zone)
  end
end

defmodule Ket.Ops.CloudflareZones.SetTracing do
  @moduledoc "Op `cloudflare_zones.set_tracing` (28 §19 idea 7)."
  alias Ket.Cloudflare.ZoneTracing
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareWorkers.Schemas, as: W
  alias Ket.Ops.CloudflareZones.Schemas, as: Z

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    # Cloudflare's docs: authenticated is not supported yet
    settings =
      Map.new(Z.settings(), fn {k, s} -> {k, %{s | nullable: nil}} end)
      |> Map.update!(:propagation_policy, &%{&1 | enum: ["accept", "reject"]})

    schema =
      W.input(
        "CloudflareZonesSetTracingInput",
        Map.merge(settings, %{
          zone: Z.zone(),
          dry_run: S.bool("only show the settings it would have, write nothing")
        }),
        [:zone]
      )

    OpenApiSpex.schema(%{schema | properties: Map.delete(schema.properties, :account_id)})
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(Z.output("CloudflareZonesSetTracingOutput"))
  end

  use Ket.Op,
    name: "cloudflare_zones.set_tracing",
    summary: "Change a Cloudflare zone's trace settings",
    description: """
    Changes how Cloudflare traces a zone; settings left out stay. forward_context true ("Forward to origin") joins
    the edge's trace with Ket's request traces; it needs tracing, so it turns that on as well, and then keeps
    Cloudflare from storing the traces (persist false) unless you say otherwise. propagation_policy accept takes over
    the trace of any caller: leave it at reject for a public API. The settings of before are kept, and cloudflare.remove
    puts them back. Needs the token permission Zone Observability Edit.
    """,
    permission: "integrations:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:patch, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/zones/:zone/tracing"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    dry_run: true,
    examples: [
      %{
        input: %{
          org_id: S.ids().org_id,
          id: "cloudflare",
          zone: "example.com",
          forward_context: true
        },
        output: Z.example(),
        note: "one trace from the edge to the origin"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, install} <- W.install(actor, input, opts),
         {:ok, now, old, req} <- ZoneTracing.set(install, input.zone, Map.from_struct(input)),
         do: {:ok, Keyword.put(opts, :cloudflare_zone, {now, old, req})}
  end

  @impl true
  def run(_actor, _input, opts) do
    case opts[:cloudflare_zone] do
      nil -> S.alone()
      {now, _old, nil} -> {:ok, now, :unchanged}
      {now, old, req} -> {:ok, now, Map.put(diff(old, now), :cloudflare_request_id, [nil, req])}
    end
  end

  defp diff(old, now) do
    for k <- Map.keys(Z.settings()),
        old[to_string(k)] != now[k],
        into: %{zone: [nil, now.zone_id]} do
      {k, [old[to_string(k)], now[k]]}
    end
  end
end

defmodule Ket.Ops.CloudflareUsage.Get do
  @moduledoc "Op `cloudflare_usage.get` (28 §19 idea 8)."
  alias Ket.Cloudflare.Poller
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareWorkers.Schemas, as: W

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(W.input("CloudflareUsageGetInput", %{}))
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    @usd %Schema{type: :number}

    OpenApiSpex.schema(%{
      title: "CloudflareUsageGetOutput",
      type: :object,
      properties: %{
        accounts: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              account_id: S.str("the Cloudflare account"),
              month: S.str("the calendar month (UTC), e.g. 2027-02"),
              requests: S.int("Worker requests so far"),
              cpu_ms: S.int("CPU time so far"),
              observability_bytes:
                S.int(
                  "traces and logs its destinations sent to Ket this month, since Ket began to count"
                ),
              estimate: %Schema{
                type: :object,
                description: "about what that costs, in pricing.currency",
                properties: %{
                  total: @usd,
                  base: @usd,
                  requests: @usd,
                  cpu: @usd,
                  observability: @usd
                }
              },
              read_at: %Schema{type: :string, format: :"date-time", description: "when Ket asked"}
            }
          }
        },
        approximate:
          S.bool("always true: list prices, no contract, other product or discount included"),
        pricing: %Schema{
          type: :object,
          properties: %{
            plan: S.str("the plan the prices are of"),
            currency: S.str("e.g. USD"),
            read_on: S.str("the day Ket's price table was taken from Cloudflare's pages"),
            source: %Schema{
              type: :array,
              items: %Schema{type: :string},
              description: "those pages"
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_usage.get",
    summary: "Get the Cloudflare usage of the month",
    description: """
    The Worker requests and CPU time of each account of a connection in this calendar month, the volume of traces and
    logs its destinations sent, and about what that costs at Cloudflare's list prices for Workers Paid. Read from
    Cloudflare now, one GraphQL query per account. The same numbers over time are KRM metrics of the monitor
    cf.account.<id>: cloudflare.usage.requests, cpu_time, observability_bytes and cost_estimate (krm_metrics.query),
    which alert rules read too. Needs the token permission Account Analytics Read.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/usage"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare"},
        output: %{
          accounts: [
            %{
              account_id: S.ids().account,
              month: "2027-02",
              requests: 14_200_000,
              cpu_ms: 61_000_000,
              observability_bytes: 9_120_044_000,
              estimate: %{total: 6.88, base: 5.0, requests: 1.26, cpu: 0.62, observability: 0.0},
              read_at: "2027-02-14T10:00:00Z"
            }
          ],
          approximate: true,
          pricing: %{
            plan: "Workers Paid",
            currency: "USD",
            read_on: "2026-12-23",
            source: ["https://developers.cloudflare.com/workers/platform/pricing/"]
          }
        },
        note: "one account in the middle of the month"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, install} <- Ket.Cloudflare.install(opts[:target], input.id),
         do: Poller.usage(install, input.account_id)
  end
end

defmodule Ket.Ops.CloudflareCrons.List do
  @moduledoc "Op `cloudflare_crons.list` (28 §19 idea 9)."
  alias Ket.Cloudflare.Poller
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareMetrics.Schemas, as: S
  alias Ket.Ops.Page

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareCronsListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: C.env_id(),
          status: %OpenApiSpex.Schema{
            type: :string,
            enum: ["ok", "missed", "waiting", "sampled", "unsupported"],
            description: "only these"
          }
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "CloudflareCronsListOutput",
      type: :object,
      properties: %{
        crons: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties:
              Map.merge(S.cron(), %{
                script: C.str("the Worker's name"),
                account_id: C.str("its Cloudflare account"),
                monitor_id: C.str("the Worker's monitor")
              })
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_crons.list",
    summary: "List the Cron Triggers of tracked Workers",
    description: """
    The Cron Triggers of this environment's tracked Cloudflare Workers, with the last run Ket received and the runs of
    the last 24 hours that did not arrive. Ket reads the schedules from Cloudflare and compares them each minute with
    the runs in the stored traces and logs, so a trigger is only judged once one of its runs has reached Ket and only
    when its data is not sampled. The alert metric cloudflare.cron fires on a missed run.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cloudflare/crons"},
    risk: :read,
    toolset: :monitors,
    examples: [
      %{
        input: %{env_id: S.ids().env_id},
        output: %{
          crons: [
            Map.merge(S.cron_example(), %{
              script: "shop-api",
              account_id: S.ids().account,
              monitor_id: "krm_01h455vb4pex5vsknk084sn02q"
            })
          ],
          next: nil
        },
        note: "one trigger, on time"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, {rows, next}} <-
           opts[:target].env_id
           |> Poller.crons()
           |> Enum.filter(&(input.status in [nil, &1.status]))
           |> Ket.Repo.Page.list(
             &"#{&1.script}/#{&1.account_id}/#{&1.cron}",
             input.limit,
             input.after
           ),
         do: {:ok, %{crons: rows, next: next}}
  end
end
