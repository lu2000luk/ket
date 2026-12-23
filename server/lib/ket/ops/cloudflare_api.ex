defmodule Ket.Ops.CloudflareDestinations.Adopt do
  @moduledoc "Op `cloudflare_destinations.adopt` (28 §8.4)."
  alias Ket.Cloudflare.{Destinations, Remote}
  alias Ket.Ops.Cloudflare.Destination
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.Keys.Schemas, as: KeySchemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias OpenApiSpex.Schema

    OpenApiSpex.schema(%{
      title: "CloudflareDestinationsAdoptInput",
      type: :object,
      properties: %{
        env_id: S.env_id(),
        integration: S.str("the Cloudflare connection (id or name) that will manage it"),
        name: %Schema{
          type: :string,
          minLength: 1,
          maxLength: 64,
          description: "the destination's name at Cloudflare"
        },
        account_id: S.account_id(),
        sample_ratio: S.sample_ratio(),
        items_per_min: S.items_per_min("absent:"),
        service_map: S.service_map(),
        silence_after_s: S.silence_after_s("absent:")
      },
      required: [:env_id, :integration, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_destinations.adopt",
    summary: "Adopt a Cloudflare destination",
    description: """
    Takes over a destination that exists at Cloudflare already: one entered by hand, or one Ket lost, e.g. after a
    restore; cloudflare_destinations.list with integration shows them (unmanaged). Ket replaces its headers with a
    new key of its own and sets its URL, so the Workers that name it need no change. A pasted destination of this
    environment with the same name keeps its row, counters and settings, and its old key works until data arrives
    with the new one; the settings given here are for one Ket did not know. Refused (reason elsewhere) for a
    destination that sends to another service, and for one Ket manages already. Needs keys:write too.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Destination,
    http: {:post, "/api/v1/environments/:env_id/cloudflare/destinations/adopt"},
    risk: :write,
    toolset: :integrations,
    confirm: :always,
    examples: [
      %{
        input: %{
          env_id: S.ids().env_id,
          integration: "cloudflare",
          name: "ket-production-traces"
        },
        output: S.managed_example(),
        note: "manage a pasted destination from now on"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    t = opts[:target]

    attrs =
      input
      |> Map.take([
        :name,
        :account_id,
        :sample_ratio,
        :items_per_min,
        :service_map,
        :silence_after_s
      ])
      |> Map.put(:created_by, KeySchemas.creator_member(actor))

    with :ok <- S.may_mint(actor, t),
         {:ok, install} <- S.link(actor, t, input.integration),
         {:ok, d, req} <- Remote.adopt(t, install, attrs),
         do: {:ok, Keyword.put(opts, :cloudflare_adopted, {d, req})}
  end

  @impl true
  def run(_actor, _input, opts) do
    case opts[:cloudflare_adopted] do
      nil ->
        S.alone()

      {d, req} ->
        {:ok, Destinations.view(d),
         %{adopted: [nil, "#{d.id} #{d.name}"], cloudflare_request_id: [nil, req]}}
    end
  end
end

defmodule Ket.Ops.Cloudflare.Remove do
  @moduledoc "Op `cloudflare.remove` (28 §8.4): \"Remove from Cloudflare\"."
  alias Ket.Cloudflare.{Destinations, LogpushJobs, Remote, WorkerExports, ZoneTracing}
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.Integrations.Schemas, as: I
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareRemoveInput",
      type: :object,
      properties:
        Map.put(I.scope_properties(), :id, S.str("the Cloudflare connection (`int_...` or name)")),
      required: [:org_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @item %{
      type: %Schema{
        type: :string,
        enum: ["worker", "destination", "tail_worker", "logpush_job", "zone"],
        description:
          "worker: its export was turned off; destination, tail_worker, logpush_job: deleted; zone: its trace " <>
            "settings are those of before"
      },
      name: S.str("its name at Cloudflare"),
      account_id: S.nstr("its Cloudflare account; null for a zone and a zone's Logpush job")
    }

    OpenApiSpex.schema(%{
      title: "CloudflareRemoveOutput",
      type: :object,
      properties: %{
        removed: %Schema{
          type: :array,
          items: %Schema{type: :object, properties: @item},
          description: "what is gone at Cloudflare now"
        },
        failed: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: Map.put(@item, :error, S.str("why, and what to do"))
          },
          description: "what is still there: correct the cause and call this again"
        }
      }
    })
  end

  use Ket.Op,
    name: "cloudflare.remove",
    summary: "Remove from Cloudflare what Ket made there",
    description: """
    Takes back everything Ket created at Cloudflare with one connection: the Workers whose export it turned on get
    the observability settings they had before (destinations of other services stay), zones their trace settings, then
    the destinations, Tail Workers and Logpush jobs it made or adopted are deleted, in Ket too, and their keys
    revoked. Traces and logs already stored stay, and so does the connection. What fails is listed with the reason and stays as it is, so the call can be repeated. Take the
    destination names out of each Worker's Wrangler config too, or its next deploy fails or brings them back. Call
    this before you delete the connection: without its token Ket cannot clean up.
    """,
    permission: "integrations:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/cloudflare/connections/:id/remove"},
    risk: :destructive,
    toolset: :integrations,
    confirm: :always,
    undo: :irreversible,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare"},
        output: %{
          removed: [
            %{type: "worker", name: "shop-api", account_id: S.ids().account},
            %{type: "destination", name: "ket-production-traces", account_id: S.ids().account}
          ],
          failed: []
        },
        note: "one Worker and one destination"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, install} <- S.link(actor, opts[:target], input.id),
         {:ok, workers} <- WorkerExports.disable_all(install) do
      destinations =
        for d <- Destinations.of_install(install.id), Remote.install(d) != nil do
          done = Remote.delete(d, install, %{org_id: install.org_id})
          destination(d, done)
        end

      zones =
        for {name, done} <- ZoneTracing.restore(install), do: item("zone", name, nil, done)

      items = Enum.map(workers, &worker/1) ++ zones ++ destinations ++ jobs(install)
      {:ok, Keyword.put(opts, :cloudflare_removed, items)}
    end
  end

  defp jobs(install) do
    for %{mode: :api, cloudflare_job_id: id} = j when id != nil <-
          LogpushJobs.of_install(install.id) do
      done =
        with {:ok, req} <- LogpushJobs.delete_remote(j, install),
             :ok <- LogpushJobs.delete(j, %{org_id: install.org_id}),
             do: {:ok, req}

      item("logpush_job", j.name, if(j.scope == :account, do: j.scope_id), done)
    end
  end

  defp destination(d, done) do
    type = if d.mode == :tail, do: "tail_worker", else: "destination"
    item(type, d.name, d.account_id, done)
  end

  defp item(type, name, account, {:ok, requests}),
    do: %{type: type, name: name, account_id: account, requests: List.wrap(requests)}

  defp item(type, name, account, {:error, e}),
    do: %{type: type, name: name, account_id: account, error: message(e)}

  defp worker(%{ok: true} = w),
    do: %{type: "worker", name: w.script, account_id: w.account_id, requests: [w.request_id]}

  defp worker(w), do: %{type: "worker", name: w.script, account_id: w.account_id, error: w.error}

  defp message(%Ket.Error{message: m}), do: m
  defp message(_), do: "Ket could not delete its row. Try again."

  @impl true
  def run(_actor, _input, opts) do
    case opts[:cloudflare_removed] do
      nil ->
        S.alone()

      items ->
        {failed, removed} = Enum.split_with(items, & &1[:error])
        requests = removed |> Enum.flat_map(& &1.requests) |> Enum.filter(& &1)

        {:ok, %{removed: Enum.map(removed, &Map.delete(&1, :requests)), failed: failed},
         %{
           removed: [nil, Enum.map(removed, &"#{&1.type} #{&1.name}")],
           failed: [nil, Enum.map(failed, &"#{&1.type} #{&1.name}")],
           cloudflare_request_id: [nil, requests]
         }}
    end
  end
end

defmodule Ket.Ops.CloudflareWorkers.Schemas do
  @moduledoc false
  # shared schemas and examples of `cloudflare_workers.list | enable | disable` (28 §8.4)
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.Integrations.Schemas, as: I
  alias OpenApiSpex.Schema

  def input(title, props, required \\ []),
    do: %{
      title: title,
      type: :object,
      properties:
        I.scope_properties()
        |> Map.merge(%{
          id: S.str("the Cloudflare connection (`int_...` or name)"),
          account_id: S.account_id()
        })
        |> Map.merge(props),
      required: [:org_id, :id | required],
      additionalProperties: false
    }

  def dry_run,
    do: %Schema{
      type: :boolean,
      default: false,
      description: "only show what would change (diff_toml, diff_jsonc), write nothing"
    }

  def states, do: ["exporting", "removed", "off", "gone"]

  @doc "What `enable` and `disable` answer."
  def results(title),
    do: %{
      title: title,
      type: :object,
      properties: %{
        workers: %Schema{
          type: :array,
          description: "one result per Worker, in the order asked for",
          items: %Schema{
            type: :object,
            properties: %{
              script: S.str("the Worker's name"),
              account_id: S.str("its Cloudflare account"),
              ok: S.bool("false: see error; this Worker was not changed"),
              changed:
                S.bool(
                  "its settings differ from before (with dry_run: they would); false = already so"
                ),
              error: S.nstr("what went wrong and what to do"),
              reason: S.nstr("the error's reason, e.g. not_authorized or rate_limited"),
              request_id: S.nstr("Cloudflare's request id (`cf-ray`) of the change"),
              wrangler_toml:
                S.nstr(
                  "the `[observability]` part its wrangler.toml needs; empty when there is nothing to say"
                ),
              wrangler_jsonc: S.nstr("the same for wrangler.jsonc"),
              diff_toml:
                S.nstr(
                  "from its settings before to those, as lines with `+` and `-`; empty = equal"
                ),
              diff_jsonc: S.nstr("the same for wrangler.jsonc")
            }
          }
        }
      }
    }

  @toml """
  [observability]
  enabled = true

  [observability.traces]
  enabled = true
  destinations = ["ket-production-traces"]
  head_sampling_rate = 1
  persist = false
  """

  @jsonc """
  {
    "observability": {
      "enabled": true,
      "traces": {
        "enabled": true,
        "destinations": ["ket-production-traces"],
        "head_sampling_rate": 1,
        "persist": false
      }
    }
  }
  """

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
          request_id: "8f3a1c2d4e5f6071-AMS",
          wrangler_toml: @toml,
          wrangler_jsonc: @jsonc,
          diff_toml: diff("+ ", @toml),
          diff_jsonc: diff("+ ", @jsonc)
        },
        extra
      )

  def off_example,
    do:
      result_example(%{
        wrangler_toml: "",
        wrangler_jsonc: "{}\n",
        diff_toml: diff("- ", @toml),
        diff_jsonc: diff("- ", @jsonc)
      })

  defp diff(sign, text),
    do: text |> String.split("\n", trim: true) |> Enum.map_join(&(sign <> &1 <> "\n"))

  @doc "The connection of a write, which needs integrations:admin where it lives."
  def install(actor, input, opts), do: S.link(actor, opts[:target], input.id)

  @doc "The audit entry of `results`: which Workers changed and Cloudflare's request ids."
  def changes(results) do
    case Enum.filter(results, & &1.request_id) do
      [] ->
        :unchanged

      done ->
        %{
          workers: [nil, Enum.map(done, & &1.script)],
          cloudflare_request_id: [nil, Enum.map(done, & &1.request_id)]
        }
    end
  end

  @doc "`run/3` of a write whose `prepare/3` left its results in `opts`."
  def done(opts) do
    case opts[:cloudflare_workers] do
      nil -> S.alone()
      results -> {:ok, %{workers: results}, changes(results)}
    end
  end
end

defmodule Ket.Ops.CloudflareWorkers.List do
  @moduledoc "Op `cloudflare_workers.list` (28 §8.4)."
  alias Ket.Cloudflare.WorkerExports
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareWorkers.Schemas, as: W
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      W.input(
        "CloudflareWorkersListInput",
        Map.merge(Page.search_input("Worker name"), %{
          state: %Schema{
            type: :string,
            enum: W.states(),
            description: "only Workers in this state"
          }
        })
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @signal %{
      enabled: S.bool("Cloudflare collects this signal"),
      destinations: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "the destinations of this connection it is sent to"
      },
      other_destinations: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "the others it is sent to; Ket never changes these"
      },
      head_sampling_rate: %Schema{
        type: :number,
        nullable: true,
        description: "the share of requests Cloudflare records"
      },
      persist: %Schema{
        type: :boolean,
        nullable: true,
        description: "Cloudflare stores it too (counts toward its observability allowance)"
      }
    }

    OpenApiSpex.schema(%{
      title: "CloudflareWorkersListOutput",
      type: :object,
      properties: %{
        workers: %Schema{
          type: :array,
          description: "the Workers by name",
          items: %Schema{
            type: :object,
            properties: %{
              script: S.str("the Worker's name"),
              account_id: S.str("its Cloudflare account"),
              state: %Schema{
                type: :string,
                enum: W.states(),
                description:
                  "exporting: sends to a destination of this connection; removed: Ket had turned it on and a deploy " <>
                    "dropped it; off: sends nothing here; gone: Ket had turned it on and the Worker was deleted"
              },
              managed: S.bool("Ket turned its export on, and watches it after each deploy"),
              removed_at: S.nts("when Ket saw that a deploy dropped the export"),
              deployed_at: S.nstr("the last change of the Worker, as Cloudflare says"),
              deployed_from: S.nstr("what deployed it, e.g. wrangler or dash"),
              traces: %Schema{
                type: :object,
                properties: @signal,
                description: "its traces at Cloudflare"
              },
              logs: %Schema{
                type: :object,
                properties: @signal,
                description: "its logs at Cloudflare"
              },
              diff_toml:
                S.nstr("removed: the lines to put back into its wrangler.toml, with `+` and `-`"),
              diff_jsonc: S.nstr("removed: the same for wrangler.jsonc")
            }
          }
        },
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_workers.list",
    summary: "List Cloudflare Workers and their export",
    description: """
    The Workers of a Cloudflare connection's accounts, read from Cloudflare now, with where their traces and logs go:
    to destinations of this connection, to other services, or nowhere. state removed means a deploy dropped the
    export Ket had turned on, because the Worker's Wrangler config does not have it: diff_toml and diff_jsonc are the
    lines to commit, and cloudflare_workers.enable turns it on again until then. Workers Ket turned on are checked
    every five minutes. Needs the token permission Workers Scripts Read.
    """,
    permission: "integrations:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/workers"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare"},
        output: %{
          workers: [
            %{
              script: "shop-api",
              account_id: S.ids().account,
              state: "exporting",
              managed: true,
              removed_at: nil,
              deployed_at: "2027-02-01T09:58:12.412Z",
              deployed_from: "wrangler",
              traces: %{
                enabled: true,
                destinations: ["ket-production-traces"],
                other_destinations: ["honeycomb"],
                head_sampling_rate: 1,
                persist: false
              },
              logs: %{
                enabled: false,
                destinations: [],
                other_destinations: [],
                head_sampling_rate: nil,
                persist: nil
              },
              diff_toml: nil,
              diff_jsonc: nil
            }
          ],
          next: nil
        },
        note: "a Worker that sends its traces to Ket and to another service"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, install} <- Ket.Cloudflare.install(opts[:target], input.id),
         {:ok, {rows, next}} <-
           WorkerExports.list(
             install,
             [account_id: input.account_id, state: input.state] ++ Page.opts(input)
           ),
         do: {:ok, %{workers: rows, next: next}}
  end
end

defmodule Ket.Ops.CloudflareWorkers.Enable do
  @moduledoc "Op `cloudflare_workers.enable` (28 §8.4)."
  alias Ket.Cloudflare.WorkerExports
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareWorkers.Schemas, as: W
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      W.input(
        "CloudflareWorkersEnableInput",
        %{
          scripts: S.scripts("the Workers to turn on, by name"),
          env_id:
            S.str(
              "the environment whose destinations they get (default the connection's, or the only one that has some)"
            ),
          destinations: %Schema{
            type: :array,
            minItems: 1,
            maxItems: 10,
            items: S.dest_id(),
            description: "these destinations instead of all of the environment's"
          },
          head_sampling_rate: %Schema{
            type: :number,
            minimum: 0,
            maximum: 1,
            description:
              "the share of requests Cloudflare records (default: as it is, 1 for a signal that was off)"
          },
          persist: %Schema{
            type: :boolean,
            description:
              "Cloudflare stores the data too, which counts toward its observability allowance (default: as it is, " <>
                "false for a signal that was off)"
          },
          invocation_logs: %Schema{
            type: :boolean,
            description: "Cloudflare adds one log record per request (default: as it is)"
          },
          propagation_policy: %Schema{
            type: :string,
            enum: ["authenticated", "accept"],
            description:
              "whether the Worker continues the trace of an incoming `traceparent`: authenticated = only from callers " <>
                "Cloudflare trusts, accept = from anyone (default: as it is). Not every account has this setting"
          },
          dry_run: W.dry_run()
        },
        [:scripts]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(W.results("CloudflareWorkersEnableOutput"))
  end

  use Ket.Op,
    name: "cloudflare_workers.enable",
    summary: "Turn on the export of Cloudflare Workers to Ket",
    description: """
    Adds this connection's destinations to the observability settings of Workers, without a deploy: traces and logs
    arrive within minutes. Destinations of other services and every other setting stay, and what was there before
    comes back with cloudflare_workers.disable. dry_run shows the change first. The next `wrangler deploy` writes the
    Worker's own config over these settings, so commit wrangler_toml (or wrangler_jsonc) to its repository; Ket
    checks every five minutes whether a deploy dropped the export. Each Worker is changed on its own: look at ok and
    error of each; the call fails only when none worked. Needs destinations made with this connection
    (cloudflare_destinations.create with integration) and the token permission Workers Scripts Edit.
    """,
    permission: "integrations:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/workers/enable"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    dry_run: true,
    undo: {:inverse, "cloudflare_workers.disable"},
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare", scripts: ["shop-api"]},
        output: %{workers: [W.result_example()]},
        note: "a Worker that had no observability"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, install} <- W.install(actor, input, opts),
         {:ok, results} <- WorkerExports.enable(install, Map.from_struct(input)),
         do: {:ok, Keyword.put(opts, :cloudflare_workers, results)}
  end

  @impl true
  def run(_actor, _input, opts), do: W.done(opts)
end

defmodule Ket.Ops.CloudflareWorkers.Disable do
  @moduledoc "Op `cloudflare_workers.disable` (28 §8.4)."
  alias Ket.Cloudflare.WorkerExports
  alias Ket.Ops.Cloudflare.Schemas, as: S
  alias Ket.Ops.CloudflareWorkers.Schemas, as: W

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      W.input(
        "CloudflareWorkersDisableInput",
        %{scripts: S.scripts("the Workers to turn off, by name"), dry_run: W.dry_run()},
        [:scripts]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    OpenApiSpex.schema(W.results("CloudflareWorkersDisableOutput"))
  end

  use Ket.Op,
    name: "cloudflare_workers.disable",
    summary: "Turn off the export of Cloudflare Workers to Ket",
    description: """
    Takes this connection's destinations out of the observability settings of Workers, without a deploy, and restores
    what Ket found there when it turned them on; settings changed since then and destinations of other services stay.
    A signal that would then be neither stored nor sent anywhere is turned off. Remove the names from the Worker's
    Wrangler config too (diff_toml), or its next deploy turns the export on again. The destinations stay: delete them
    with cloudflare_destinations.delete, or everything with cloudflare.remove. Each Worker is changed on its own.
    """,
    permission: "integrations:admin",
    scope: :org,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/orgs/:org_id/integrations/:id/cloudflare/workers/disable"},
    risk: :destructive,
    toolset: :integrations,
    confirm: :production,
    dry_run: true,
    undo: {:inverse, "cloudflare_workers.enable"},
    examples: [
      %{
        input: %{org_id: S.ids().org_id, id: "cloudflare", scripts: ["shop-api"]},
        output: %{workers: [W.off_example()]},
        note: "the Worker had no observability before Ket"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    with {:ok, install} <- W.install(actor, input, opts),
         {:ok, results} <- WorkerExports.disable(install, Map.from_struct(input)),
         do: {:ok, Keyword.put(opts, :cloudflare_workers, results)}
  end

  @impl true
  def run(_actor, _input, opts), do: W.done(opts)
end
