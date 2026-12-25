defmodule Ket.Ops.ForwardRules.Schemas do
  @moduledoc false
  # what the forward_rules.* Ops share (21 §5.2)
  alias Ket.Authz
  alias Ket.Otel.Forward
  alias Ket.Otel.Forward.Rule
  alias OpenApiSpex.Schema

  @env "env_01h455vb4pex5vsknk084sn02q"
  @fwr "fwr_01h455vb4pex5vsknk084sn02q"
  @int "int_01h455vb4pex5vsknk084sn02q"
  @ts "2026-12-01T10:00:00Z"

  def ids, do: %{env_id: @env, id: @fwr, destination: @int}

  def env, do: %Schema{type: :string, description: "Environment id (`env_...`)"}
  def id, do: %Schema{type: :string, description: "Forward rule id (`fwr_...`)"}

  def destination,
    do: %Schema{
      type: :string,
      description: "`int_` id or name of an integration that receives telemetry"
    }

  @signals %Schema{
    type: :array,
    items: %Schema{type: :string, enum: Rule.signals()},
    minItems: 1,
    maxItems: 5,
    description:
      "default: traces, logs and metrics, as far as the destination receives them; events and alerts (incidents) go to a Ket peer whose share takes them"
  }

  defp batch do
    bound = fn key ->
      {default, lo, hi} = Rule.batch_bounds()[key]
      %Schema{type: :integer, minimum: lo, maximum: hi, description: "default #{default}"}
    end

    %Schema{
      type: :object,
      additionalProperties: false,
      description: "when a batch goes out: at the first bound it reaches",
      properties: %{
        max_items: bound.("max_items"),
        max_bytes: bound.("max_bytes"),
        max_delay_ms: bound.("max_delay_ms"),
        compression: %Schema{
          type: :string,
          enum: ["gzip", "none"],
          nullable: true,
          description: "null: the integration's own setting"
        }
      }
    }
  end

  @doc "The fields of a definition, all optional."
  def fields,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200, description: "what it is for"},
      enabled: %Schema{type: :boolean, description: "default true"},
      signals: @signals,
      filter: %Schema{
        type: :string,
        nullable: true,
        maxLength: 4096,
        description:
          "KEX, true sends the item (empty: all): #{Rule.vars() |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"
      },
      sample_pct: %Schema{
        type: :number,
        minimum: 0,
        maximum: 100,
        description: "share of traces kept whole, with their logs (default 100; metrics need 100)"
      },
      keep_errors: %Schema{
        type: :boolean,
        description:
          "keep error spans and logs from ERROR on whatever sample_pct says (default true)"
      },
      include_pulled: %Schema{
        type: :boolean,
        description: "also what other integrations pulled in (default false)"
      },
      pii: %Schema{
        type: :object,
        additionalProperties: false,
        description:
          "env_policy (default): as stored; raw: as received (needs pii:read); env_policy_plus: also mask, hash or drop keys",
        properties: %{
          mode: %Schema{
            type: :string,
            enum: ~w(env_policy raw env_policy_plus),
            description: "default env_policy"
          },
          keys: %Schema{
            type: :array,
            maxItems: 50,
            description: "env_policy_plus: what else to protect",
            items: %Schema{
              type: :object,
              additionalProperties: false,
              required: [:key, :action],
              properties: %{
                key: %Schema{type: :string, maxLength: 256, description: "key, * matches any run"},
                action: %Schema{
                  type: :string,
                  enum: ~w(mask hash drop),
                  description: "hash: with the environment's salt"
                }
              }
            }
          }
        }
      },
      attributes: %Schema{
        type: :array,
        maxItems: 50,
        description: "applied in order; metric points that become one series are combined",
        items: %Schema{
          type: :object,
          additionalProperties: false,
          required: [:op],
          properties: %{
            op: %Schema{
              type: :string,
              enum: ~w(drop keep_only rename set),
              description: "the operation"
            },
            on: %Schema{
              type: :string,
              enum: ~w(attributes resource),
              description: "default attributes"
            },
            keys: %Schema{
              type: :array,
              maxItems: 50,
              items: %Schema{type: :string, maxLength: 256},
              description: "drop, keep_only: keys, * matches any run"
            },
            from: %Schema{type: :string, maxLength: 256, description: "rename: the key now"},
            to: %Schema{type: :string, maxLength: 256, description: "rename: the new key"},
            key: %Schema{type: :string, maxLength: 256, description: "set: the key"},
            value: %Schema{
              oneOf: [
                %Schema{type: :string, maxLength: 4096},
                %Schema{type: :number},
                %Schema{type: :boolean}
              ],
              description: "set: a string, number or boolean"
            }
          }
        }
      },
      batch: batch()
    }

  @doc "The given definition fields of an input with string keys at every depth."
  def params(input, drop), do: input |> Ket.Op.params() |> Map.drop(drop) |> stringify()

  @doc false
  def stringify(%_{} = s), do: s |> Map.from_struct() |> stringify()

  def stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)
  def stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  def stringify(v), do: v

  @doc "A rule in its API shape; `destinations`: `Ket.Otel.Forward.destination_views/1`."
  def view(r, destinations) do
    dest = destinations[r.destination_id]

    Map.merge(Map.take(r, Rule.fields()), %{
      id: r.id,
      env_id: r.env_id,
      destination: %{
        id: r.destination_id,
        name: dest && dest.name,
        kind: dest && dest.kind,
        status: if(dest, do: dest.status, else: "missing")
      },
      position: r.position,
      last_error: r.last_error,
      last_error_at: r.last_error_at,
      created_by: r.created_by,
      inserted_at: r.inserted_at,
      updated_at: r.updated_at
    })
  end

  @doc "`view/2` of one rule of the Op's target."
  def view_in(r, target), do: view(r, Forward.destination_views(target))

  @doc "`raw` sends what the PII policy would hide, so it takes the right to read it."
  def raw_ok(actor, target, pii) do
    if pii["mode"] != "raw" or raw?(actor, target),
      do: :ok,
      else: {:error, Forward.raw_forbidden()}
  end

  @doc "Whether the actor may send telemetry as received (the `raw` option of `Ket.Otel.Forward`)."
  def raw?(actor, target), do: Authz.can?(actor, "pii:read", target)

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @fwr,
          env_id: @env,
          destination: %{id: @int, name: "tempo", kind: "tempo", status: "on"},
          position: 0,
          name: "checkout traces",
          enabled: true,
          signals: ["traces"],
          filter: ~s(service == "checkout"),
          sample_pct: 10.0,
          keep_errors: true,
          include_pulled: false,
          pii: %{
            "mode" => "env_policy_plus",
            "keys" => [%{"key" => "user.*", "action" => "hash"}]
          },
          attributes: [
            %{"op" => "drop", "on" => "attributes", "keys" => ["http.request.header.*"]}
          ],
          batch: %{
            "max_items" => 512,
            "max_bytes" => 1_048_576,
            "max_delay_ms" => 1000,
            "compression" => nil
          },
          last_error: nil,
          last_error_at: nil,
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          inserted_at: @ts,
          updated_at: @ts
        },
        extra
      )

  def last_error,
    do: %Schema{type: :string, nullable: true, description: "the last failed delivery"}

  def last_error_at,
    do: %Schema{
      type: :string,
      format: :"date-time",
      nullable: true,
      description: "when it failed"
    }

  @doc "The input of an Op on one rule."
  def one_input, do: %{env_id: env(), id: id()}
end

defmodule Ket.Ops.ForwardRules.View do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.ForwardRules.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "ForwardRule",
    type: :object,
    description: "what one destination receives of the environment's OTLP telemetry (21 §5.2)",
    properties:
      Map.merge(S.fields(), %{
        id: %Schema{type: :string, description: "`fwr_` id"},
        env_id: %Schema{type: :string, description: "the environment"},
        destination: %Schema{
          type: :object,
          description: "the integration that receives it",
          properties: %{
            id: %Schema{type: :string, description: "`int_` id"},
            name: %Schema{type: :string, nullable: true, description: "the integration's name"},
            kind: %Schema{type: :string, nullable: true, description: "otlp, tempo, datadog ..."},
            status: %Schema{
              type: :string,
              enum: ~w(on off missing),
              description: "off: disabled here or without a credential, nothing is sent"
            }
          }
        },
        position: %Schema{type: :integer, description: "the first matching rule decides, 0 first"},
        last_error: S.last_error(),
        last_error_at: S.last_error_at(),
        created_by: %Schema{type: :string, nullable: true, description: "who made it"},
        inserted_at: %Schema{type: :string, format: :"date-time", description: "when it was made"},
        updated_at: %Schema{type: :string, format: :"date-time", description: "its last change"}
      })
  })
end

defmodule Ket.Ops.ForwardRules.List do
  @moduledoc "Op `forward_rules.list` (21 §5.2)."
  alias Ket.Ops.ForwardRules.{Schemas, View}
  alias Ket.Ops.Page
  alias Ket.Otel.Forward
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForwardRulesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: Schemas.env(),
          destination: %Schema{type: :string, description: "only the rules of this `int_` id"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForwardRulesListOutput",
      type: :object,
      properties: %{
        rules: %Schema{type: :array, items: View, description: "by destination and position"},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "forward_rules.list",
    summary: "List telemetry forward rules",
    description: """
    Lists the environment's forward rules by destination and position, paged with limit/after. A forward rule sends
    received OTLP traces, logs and metrics on to an integration (otlp, tempo, loki, datadog ...): each destination
    takes an item through its first enabled rule that matches; a destination without rules receives nothing.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/forward_rules"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id},
        output: %{rules: [Schemas.example()], next: nil},
        note: "one rule"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    page = [{:destination, input.destination} | Page.opts(input)]

    with {:ok, {rows, next}} <- Forward.list(opts[:target].env_id, page) do
      destinations = Forward.destination_views(opts[:target])
      {:ok, %{rules: Enum.map(rows, &Schemas.view(&1, destinations)), next: next}}
    end
  end
end

defmodule Ket.Ops.ForwardRules.Get do
  @moduledoc "Op `forward_rules.get` (21 §5.2)."
  alias Ket.Ops.ForwardRules.{Schemas, View}
  alias Ket.Otel.Forward

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForwardRulesGetInput",
      type: :object,
      properties: Schemas.one_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "forward_rules.get",
    summary: "Read a telemetry forward rule",
    description:
      "Reads one forward rule with its destination's status and its last delivery error.",
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: View,
    http: {:get, "/api/v1/environments/:env_id/forward_rules/:id"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: Map.take(Schemas.ids(), [:env_id, :id]),
        output: Schemas.example(),
        note: "by id"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, r} <- Forward.get(opts[:target].env_id, input.id),
         do: {:ok, Schemas.view_in(r, opts[:target])}
  end
end

defmodule Ket.Ops.ForwardRules.Create do
  @moduledoc "Op `forward_rules.create` (21 §5.2)."
  alias Ket.Ops.ForwardRules.{Schemas, View}
  alias Ket.Otel.Forward
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForwardRulesCreateInput",
      type: :object,
      properties:
        Map.merge(Schemas.fields(), %{
          env_id: Schemas.env(),
          destination: Schemas.destination(),
          position: %Schema{type: :integer, minimum: 0, description: "0 first (default last)"}
        }),
      required: [:env_id, :destination, :name],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "forward_rules.create",
    summary: "Forward telemetry to a destination",
    description: """
    Adds a forward rule: received OTLP telemetry goes on to `destination`, an integration that receives telemetry
    (integrations.create of kind otlp, tempo, loki, datadog ...). An item takes the destination's first enabled
    rule whose signals and `filter` (KEX) match: put a rule with sample_pct 0 and keep_errors false first to exclude
    something. Then `sample_pct` (whole traces, the same on every node), the PII mode, `attributes` operations and
    batching apply. The destination may be away for 15 minutes or 512 MiB per node (KET_FORWARD_MAX_LAG_S,
    KET_FORWARD_MAX_LAG_BYTES); older items are then dropped and counted. Try the rule first with
    forward_rules.preview. Limits per environment: otel_settings max_forward_rules and max_forward_destinations.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: View,
    http: {:post, "/api/v1/environments/:env_id/forward_rules"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    undo: {:inverse, "forward_rules.delete"},
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          destination: "tempo",
          name: "checkout traces",
          signals: ["traces"],
          filter: ~s(service == "checkout"),
          sample_pct: 10,
          pii: %{mode: "env_policy_plus", keys: [%{key: "user.*", action: "hash"}]},
          attributes: [%{op: "drop", keys: ["http.request.header.*"]}]
        },
        output: Schemas.example(),
        note: "a tenth of one service's traces, errors always"
      }
    ]

  @impl true
  def run(%Ket.Actor{} = actor, input, opts) do
    target = opts[:target]
    attrs = Schemas.params(input, [:env_id])

    with :ok <- Schemas.raw_ok(actor, target, attrs["pii"]),
         {:ok, r} <- Forward.create(target, attrs, "#{actor.kind}:#{actor.id}") do
      {:ok, Schemas.view_in(r, target), %{rule: [nil, r.id], pii: [nil, r.pii]}}
    end
  end
end

defmodule Ket.Ops.ForwardRules.Update do
  @moduledoc "Op `forward_rules.update` (21 §5.2)."
  alias Ket.Ops.ForwardRules.{Schemas, View}
  alias Ket.Otel.Forward

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForwardRulesUpdateInput",
      type: :object,
      properties: Map.merge(Schemas.fields(), Schemas.one_input()),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "forward_rules.update",
    summary: "Change a telemetry forward rule",
    description: """
    Changes the given fields of a forward rule; `pii`, `attributes` and `batch` are replaced whole, filter: null
    removes the filter. Applies within seconds; items still waiting for the destination go through the new rules.
    The destination is fixed: create a rule there instead. Handing more items to a later `raw` rule needs pii:read.
    The last enabled rule cannot be turned off while the environment stores nothing (otel_settings store:
    forward_only).
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: View,
    http: {:patch, "/api/v1/environments/:env_id/forward_rules/:id"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    idempotent: true,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: Schemas.ids().id, sample_pct: 50},
        output: Schemas.example(%{sample_pct: 50.0}),
        note: "keep half of the traces"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    attrs =
      input
      |> Schemas.params([:env_id, :id])
      |> Map.merge(Schemas.stringify(Ket.Op.nulls(opts, [:filter])))

    with {:ok, rule} <- Forward.get(target.env_id, input.id),
         # a change of a rule that is raw already (its filter) sends other raw data; turning it off does not
         :ok <-
           if(attrs == %{"enabled" => false},
             do: :ok,
             else: Schemas.raw_ok(actor, target, attrs["pii"] || rule.pii)
           ),
         {:ok, r, changes} <-
           Forward.update(target, input.id, attrs, raw: Schemas.raw?(actor, target)),
         do: {:ok, Schemas.view_in(r, target), changes}
  end
end

defmodule Ket.Ops.ForwardRules.Delete do
  @moduledoc "Op `forward_rules.delete` (21 §5.2)."
  alias Ket.Ops.ForwardRules.{Schemas, View}
  alias Ket.Otel.Forward

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForwardRulesDeleteInput",
      type: :object,
      properties: Schemas.one_input(),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "forward_rules.delete",
    summary: "Delete a telemetry forward rule",
    description: """
    Deletes a forward rule and its counts; the later rules of its destination move up. A destination without rules
    receives nothing. The last enabled rule cannot be deleted while the environment stores nothing (otel_settings
    store: forward_only). Deleting a rule in front of an enabled `raw` one needs pii:read.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: View,
    http: {:delete, "/api/v1/environments/:env_id/forward_rules/:id"},
    risk: :destructive,
    toolset: :integrations,
    confirm: :production,
    undo: :irreversible,
    examples: [
      %{
        input: Map.take(Schemas.ids(), [:env_id, :id]),
        output: Schemas.example(),
        note: "stop forwarding"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]

    with {:ok, r} <- Forward.delete(target, input.id, raw: Schemas.raw?(actor, target)),
         do: {:ok, Schemas.view_in(r, target), %{rule: [r.name, nil]}}
  end
end

defmodule Ket.Ops.ForwardRules.Reorder do
  @moduledoc "Op `forward_rules.reorder` (21 §5.2)."
  alias Ket.Ops.ForwardRules.{Schemas, View}
  alias Ket.Otel.Forward
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForwardRulesReorderInput",
      type: :object,
      properties: %{
        env_id: Schemas.env(),
        destination: Schemas.destination(),
        ids: %Schema{
          type: :array,
          items: %Schema{type: :string},
          maxItems: 200,
          description: "every rule id of the destination, first evaluated first"
        }
      },
      required: [:env_id, :destination, :ids],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "ForwardRulesReorderOutput",
      type: :object,
      properties: %{rules: %Schema{type: :array, items: View, description: "in the new order"}}
    })
  end

  use Ket.Op,
    name: "forward_rules.reorder",
    summary: "Reorder a destination's forward rules",
    description: """
    Sets the order of one destination's forward rules: `ids` lists each of them exactly once. The first enabled rule
    that matches an item decides what the destination gets. Moving a rule behind an enabled `raw` one needs pii:read.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:put, "/api/v1/environments/:env_id/forward_rules/order"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    undo: :none,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          destination: Schemas.ids().destination,
          ids: [Schemas.ids().id]
        },
        output: %{rules: [Schemas.example()]},
        note: "one rule"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    raw? = Schemas.raw?(actor, target)

    with {:ok, rules} <- Forward.reorder(target, input.destination, input.ids, raw: raw?) do
      destinations = Forward.destination_views(target)

      {:ok, %{rules: Enum.map(rules, &Schemas.view(&1, destinations))},
       %{order: [nil, input.ids]}}
    end
  end
end

defmodule Ket.Ops.ForwardRules.Preview do
  @moduledoc "Op `forward_rules.preview` (21 §5.2)."
  alias Ket.{Authz, Error}
  alias Ket.Compliance.PII.Policy
  alias Ket.Obs.TraceQL
  alias Ket.Ops.ForwardRules.Schemas
  alias Ket.Ops.Obs.Common
  alias Ket.Otel.Forward
  alias Ket.Otel.Forward.{Preview, Rule}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Otel.Forward.Preview

    OpenApiSpex.schema(%{
      title: "ForwardRulesPreviewInput",
      type: :object,
      properties: %{
        env_id: Schemas.env(),
        destination: Schemas.destination(),
        rule: %Schema{
          type: :object,
          properties: Schemas.fields(),
          additionalProperties: false,
          description: "one draft, alone (runs even with enabled: false)"
        },
        rules: %Schema{
          type: :array,
          maxItems: 200,
          items: %Schema{
            type: :object,
            properties: Schemas.fields(),
            additionalProperties: false
          },
          description:
            "drafts in order; without rule and rules the destination's stored rules run"
        },
        sample: %Schema{
          type: :object,
          additionalProperties: false,
          description: "default: the newest 200 stored items of the last 15 minutes",
          properties: %{
            minutes: %Schema{
              type: :integer,
              minimum: 1,
              maximum: 1440,
              description: "how far back stored items go (default 15)"
            },
            limit: %Schema{
              type: :integer,
              minimum: 1,
              maximum: Preview.max_items(),
              description: "stored items, shared by the rules' signals"
            },
            otlp: %Schema{
              type: :object,
              additionalProperties: true,
              description:
                "an OTLP/JSON export request (resourceSpans, resourceLogs, resourceMetrics) in place of stored items"
            }
          }
        }
      },
      required: [:env_id, :destination],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @content %Schema{type: :object, additionalProperties: true}

    OpenApiSpex.schema(%{
      title: "ForwardRulesPreviewOutput",
      type: :object,
      properties: %{
        items: %Schema{
          type: :array,
          description: "the sample, one entry per span, log record or metric point",
          items: %Schema{
            type: :object,
            properties: %{
              signal: %Schema{
                type: :string,
                enum: ~w(traces logs metrics events),
                description: "what it is"
              },
              service: %Schema{type: :string, description: "its service.name"},
              name: %Schema{type: :string, description: "span, event or metric name"},
              time: %Schema{type: :string, format: :"date-time", description: "its own time"},
              rule: %Schema{type: :string, nullable: true, description: "the rule that took it"},
              dropped_by: %Schema{
                type: :string,
                enum: ~w(signal filter sample),
                nullable: true,
                description: "the step that kept it back"
              },
              before:
                struct(@content, description: "attributes, resource and values as they came"),
              after:
                struct(@content,
                  nullable: true,
                  description: "null when not sent or merged into another point"
                ),
              merged_into: %Schema{
                type: :integer,
                nullable: true,
                description: "index of the metric point it was combined with"
              }
            }
          }
        },
        matched: %Schema{type: :integer, description: "items a rule took"},
        sampled_out: %Schema{type: :integer, description: "of those, kept back by sampling"},
        sent: %Schema{type: :integer, description: "after combining metric points"},
        unmatched: %Schema{type: :integer, description: "items no rule took"},
        rejected: %Schema{type: :integer, description: "pasted items the receiver refuses"},
        estimate: %Schema{
          type: :array,
          nullable: true,
          description: "per signal at the last hour's rate; null for a pasted sample",
          items: %Schema{
            type: :object,
            properties: %{
              signal: %Schema{type: :string, description: "traces, logs, metrics or events"},
              received_per_s: %Schema{type: :number, description: "stored by Ket"},
              items_per_s: %Schema{type: :number, description: "sent"},
              bytes_per_s: %Schema{type: :number, description: "sent, before compression"}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "forward_rules.preview",
    summary: "Preview what forward rules would send",
    description: """
    Runs forward rules on real items without sending or saving anything, through the pipeline that forwards them: a
    draft `rule`, ordered draft `rules`, or the destination's stored ones. The sample is the newest stored
    telemetry (needs analytics:read; at most 1000 items) or a pasted OTLP/JSON request. Answers each item before
    and after, the rule that took it, the step that dropped it (signal, filter, sample), metric points combined,
    and the expected items and bytes per second at the last hour's rate. Stored items were already scrubbed by the
    PII policy and hold metric attributes as text: paste a request to see a `raw` rule at work. Without pii:read
    the sample is masked before the rules run, so filters see [masked] too.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/forward_rules/preview"},
    risk: :read,
    toolset: :integrations,
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          destination: "tempo",
          rule: %{signals: ["traces"], attributes: [%{op: "drop", keys: ["user.*"]}]},
          sample: %{minutes: 60, limit: 1}
        },
        output: %{
          items: [
            %{
              signal: "traces",
              service: "checkout",
              name: "GET /cart",
              time: "2026-12-01T10:00:00Z",
              rule: "preview",
              dropped_by: nil,
              before: %{"attributes" => %{"user.plan" => "pro", "http.route" => "/cart"}},
              after: %{"attributes" => %{"http.route" => "/cart"}},
              merged_into: nil
            }
          ],
          matched: 1,
          sampled_out: 0,
          sent: 1,
          unmatched: 0,
          rejected: 0,
          estimate: [
            %{signal: "traces", received_per_s: 12.5, items_per_s: 12.5, bytes_per_s: 9_412.5}
          ]
        },
        note: "drop user attributes from spans"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    target = opts[:target]
    sample = Schemas.stringify(input.sample || %{})

    with {:ok, dest} <- Forward.destination(target, input.destination),
         :ok <- readable(actor, target, sample),
         {:ok, rules} <- rules(input, target, dest) do
      run_opts =
        Keyword.take(opts, [:conn, :database]) ++
          masking(actor, target, opts[:mask_pii])

      Preview.run(target.env_id, dest.id, rules, sample, run_opts)
    end
  end

  # `keys`: the project's PII properties, set for an agent too, whatever its member may read. An end user's
  # identifying attributes are hidden as in the trace and log reads
  defp masking(actor, target, keys) do
    case Common.mask(actor, target) || (keys && Policy.for_env(target.env)) do
      nil ->
        []

      policy ->
        opts = [mask_pii: true, masked_keys: keys || MapSet.new()]
        [mask: policy, masked_keys: TraceQL.masked(opts)]
    end
  end

  defp readable(_actor, _target, %{"otlp" => %{}}), do: :ok

  defp readable(actor, target, _stored) do
    if Authz.can?(actor, "analytics:read", target),
      do: :ok,
      else:
        {:error,
         Error.new(
           :forbidden,
           "a preview on stored telemetry needs the permission analytics:read; paste an OTLP request in sample.otlp instead",
           %{permission: "analytics:read"}
         )}
  end

  defp rules(%{rule: %{} = draft}, _target, dest) do
    with {:ok, r} <- draft(draft, 0, dest), do: {:ok, [%{r | name: draft[:name] || "preview"}]}
  end

  defp rules(%{rules: drafts}, _target, dest) when is_list(drafts) do
    drafts
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {d, i}, {:ok, acc} ->
      case draft(d, i, dest) do
        {:ok, r} -> {:cont, {:ok, [r | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, l} -> {:ok, l |> Enum.reverse() |> Enum.filter(& &1.enabled)}
      error -> error
    end
  end

  defp rules(_input, target, dest) do
    with {:ok, {rules, _}} <- Forward.list(target.env_id, destination: dest.id, limit: 200),
         do: {:ok, Enum.filter(rules, & &1.enabled)}
  end

  defp draft(draft, i, dest) do
    %{"name" => "rule #{i + 1}", "signals" => dest.signals}
    |> Map.merge(draft |> Schemas.stringify() |> Map.reject(fn {_, v} -> is_nil(v) end))
    |> Rule.parse()
  end
end

defmodule Ket.Ops.ForwardRules.Stats do
  @moduledoc "Op `forward_rules.stats` (21 §5.2)."
  alias Ket.Ops.ForwardRules.Schemas
  alias Ket.Otel.Forward
  alias Ket.Otel.Forward.Stats
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Otel.Forward.Stats

    OpenApiSpex.schema(%{
      title: "ForwardRulesStatsInput",
      type: :object,
      properties:
        Map.put(Schemas.one_input(), :window, %Schema{
          type: :string,
          enum: Stats.windows(),
          description: "default 24h"
        }),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    @n %Schema{type: :integer}

    OpenApiSpex.schema(%{
      title: "ForwardRulesStatsOutput",
      type: :object,
      properties: %{
        window: %Schema{type: :string, description: "the window counted"},
        matched: struct(@n, description: "sent, sampled out and dropped"),
        sampled_out: struct(@n, description: "kept back by sampling"),
        sent: struct(@n, description: "items the destination accepted, before combining points"),
        dropped: struct(@n, description: "taken but lost"),
        dropped_by: %Schema{
          type: :object,
          description: "dropped, by reason",
          properties: %{
            lag: struct(@n, description: "the destination was away longer than the allowed lag"),
            rejected: struct(@n, description: "the destination refused the batch"),
            error: struct(@n, description: "the batch could not be sent")
          }
        },
        points: %Schema{
          type: :array,
          description:
            "per 5 minutes (1h), hour (24h), 6 hours (7d) or day (30d), oldest first, empty ones left out",
          items: %Schema{
            type: :object,
            properties: %{
              at: %Schema{type: :string, format: :"date-time", description: "start of the point"},
              matched: struct(@n, description: "sent, sampled out and dropped"),
              sampled_out: struct(@n, description: "kept back by sampling"),
              sent: struct(@n, description: "accepted by the destination"),
              dropped: struct(@n, description: "taken but lost")
            }
          }
        },
        last_error: Schemas.last_error(),
        last_error_at: Schemas.last_error_at()
      }
    })
  end

  use Ket.Op,
    name: "forward_rules.stats",
    summary: "Read a forward rule's counters",
    description: """
    What a forward rule did over the last 1h, 24h, 7d or 30d: items matched, sampled out, sent and dropped by reason, in
    total and over time, with the last delivery error. Counts of every node, up to 15 seconds old; delivery is at
    least once, so an item can count twice after a restart. Kept 7 days (KET_FORWARD_STATS_DAYS).
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/forward_rules/:id/stats"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, id: Schemas.ids().id, window: "1h"},
        output: %{
          window: "1h",
          matched: 1200,
          sampled_out: 1000,
          sent: 200,
          dropped: 0,
          dropped_by: %{lag: 0, rejected: 0, error: 0},
          points: [
            %{
              at: "2026-12-01T10:00:00Z",
              matched: 1200,
              sampled_out: 1000,
              sent: 200,
              dropped: 0
            }
          ],
          last_error: nil,
          last_error_at: nil
        },
        note: "the last hour"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    window = input.window || "24h"

    with {:ok, r} <- Forward.get(opts[:target].env_id, input.id) do
      s = Stats.read(r.id, window)

      {:ok,
       Map.merge(s, %{
         window: window,
         dropped_by: %{
           lag: s.dropped_by["lag"],
           rejected: s.dropped_by["rejected"],
           error: s.dropped_by["error"]
         },
         last_error: r.last_error,
         last_error_at: r.last_error_at
       })}
    end
  end
end
