defmodule Ket.Ops.PiiRules.Schemas do
  @moduledoc false
  # schema parts shared by the `pii_rules.*` inputs and output
  alias OpenApiSpex.Schema

  @actions ~w(redact hash drop_property drop_event flag_only keep)
  @contexts ~w(event_props crash breadcrumbs feedback ai_outbound)

  @doc false
  def action, do: %Schema{type: :string, enum: @actions}

  @doc "The class → context → action map schema."
  def actions(description) do
    %Schema{
      type: :object,
      description: description,
      additionalProperties: %Schema{
        type: :object,
        description: "context (#{Enum.join(@contexts, ", ")}) → action",
        additionalProperties: action()
      }
    }
  end

  @doc "The `$flag`/`$variant` scan switch."
  def skip_flag_props,
    do: %Schema{
      type: :boolean,
      description:
        "skip the PII scan of the top-level $flag and $variant event properties (default true; false scans them)"
    }

  @doc "A custom detector."
  def custom,
    do: %Schema{
      type: :object,
      properties: %{
        name: %Schema{type: :string, pattern: "^[a-z][a-z0-9_]{0,31}$"},
        class: %Schema{type: :string, enum: ["secret", "contact", "identifier"]},
        pattern: %Schema{type: :string, maxLength: 512, description: "a PCRE regular expression"}
      },
      required: [:name, :class, :pattern],
      additionalProperties: false
    }
end

defmodule Ket.Ops.PiiRules.Rules do
  @moduledoc "Output of the `pii_rules.list/update` Ops: an env's PII policy (06 §5.4.2)."
  require OpenApiSpex
  alias Ket.Compliance.PII.Policy
  alias Ket.Ops.Page
  alias Ket.Ops.PiiRules.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "PiiRules",
    type: :object,
    properties: %{
      env_id: %Schema{type: :string},
      production: %Schema{
        type: :boolean,
        description:
          "a production env: secret detectors stay on and secrets are always redacted or dropped"
      },
      detectors: %Schema{
        type: :array,
        items: %Schema{
          type: :object,
          properties: %{
            name: %Schema{type: :string},
            class: %Schema{type: :string, enum: ["secret", "contact", "identifier"]},
            builtin: %Schema{type: :boolean},
            enabled: %Schema{type: :boolean},
            locked: %Schema{type: :boolean, description: "cannot be disabled in this env"},
            pattern: %Schema{type: :string, nullable: true, description: "custom detectors only"}
          }
        }
      },
      actions:
        Schemas.actions(
          "the effective action per class and context (defaults with the env's rules applied)"
        ),
      skip_flag_props: Schemas.skip_flag_props(),
      next: Page.next()
    }
  })

  @doc "The page of the detectors (built-ins in run order, then custom ones) and the action matrix."
  def view(env, page \\ []) do
    policy = Policy.for_env(env)
    rules = Policy.rules(env.settings)

    builtin =
      for {name, class} <- Policy.builtins() do
        %{
          name: Atom.to_string(name),
          class: Atom.to_string(class),
          builtin: true,
          enabled: name in policy.detectors,
          locked: policy.production? and class == :secret,
          pattern: nil
        }
      end

    custom =
      for %{"name" => n, "class" => c, "pattern" => p} <- List.wrap(rules["custom"]) do
        %{name: n, class: c, builtin: false, enabled: true, locked: false, pattern: p}
      end

    rows = Enum.with_index(builtin ++ custom)

    with {:ok, {rows, next}} <-
           Ket.Repo.Page.list(rows, &elem(&1, 1), page[:limit] || 200, page[:after]) do
      {:ok,
       %{
         env_id: env.id,
         production: policy.production?,
         detectors: Enum.map(rows, &elem(&1, 0)),
         actions: matrix(policy),
         skip_flag_props: policy.skip_flag_props,
         next: next
       }}
    end
  end

  @doc "The effective action matrix, string keyed."
  def matrix(policy) do
    for c <- Policy.classes(), into: %{} do
      {Atom.to_string(c),
       for(
         x <- Policy.contexts(),
         into: %{},
         do: {Atom.to_string(x), Atom.to_string(Policy.action(policy, c, x))}
       )}
    end
  end

  @doc "A JSON-shaped copy (string keys) of a cast input value."
  def json(nil), do: nil
  def json(v), do: v |> Jason.encode!() |> Jason.decode!()

  @doc "The stored rules with `input`'s `actions` merged in and its `disabled` / `custom` replacing."
  def merge(rules, input) do
    rules =
      case json(Map.get(input, :actions)) do
        nil ->
          rules

        given ->
          Map.put(rules, "actions", Map.merge(rules["actions"] || %{}, given, &merge_class/3))
      end

    Enum.reduce([:disabled, :custom, :skip_flag_props], rules, fn k, acc ->
      case json(Map.get(input, k)) do
        nil -> acc
        v -> Map.put(acc, Atom.to_string(k), v)
      end
    end)
  end

  defp merge_class(_class, %{} = old, new), do: Map.merge(old, new)
  defp merge_class(_class, _old, new), do: new

  @doc "`Policy.validate/2` as an `invalid_input` error."
  def validate(rules, kind) do
    case Policy.validate(rules, kind) do
      :ok ->
        :ok

      {:error, errors} ->
        {:error, Ket.Error.new(:invalid_input, "invalid PII rules", %{errors: errors})}
    end
  end
end

defmodule Ket.Ops.PiiRules.List do
  @moduledoc "Op `pii_rules.list` (06 §5.4.2, §7)."

  alias Ket.Ops.Page
  alias Ket.Ops.PiiRules.Rules
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PiiRulesListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "pii_rules.list",
    summary: "List an environment's PII detectors and redaction rules",
    description: """
    Lists the PII detectors that scan ingested data in an environment (built-ins: url_credentials, sensitive_param,
    auth_header, api_key, jwt, credit_card, iban, us_ssn, email, phone, ip_address; then the environment's custom
    regex detectors) with their class (secret, contact, identifier) and whether they run, plus the effective action
    per class and context (event_props, crash, breadcrumbs, feedback, ai_outbound): redact, hash, drop_property,
    drop_event, flag_only or keep. In production environments secret detectors cannot be disabled and secrets are
    always redacted or dropped. Paged over the detectors.
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Rules,
    http: {:get, "/api/v1/environments/:env_id/pii-rules"},
    risk: :read,
    toolset: :compliance,
    page_items: :detectors,
    examples: [
      %{
        input: %{env_id: "env_01h455vb4pex5vsknk084sn02q", limit: 1},
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          production: true,
          detectors: [
            %{
              name: "url_credentials",
              class: "secret",
              builtin: true,
              enabled: true,
              locked: true,
              pattern: nil
            }
          ],
          actions: %{
            "secret" => %{"event_props" => "redact", "crash" => "redact"},
            "contact" => %{"event_props" => "redact", "feedback" => "flag_only"}
          },
          skip_flag_props: true,
          next: "WzBd"
        },
        note: "the first detector and (part of) the matrix"
      }
    ]

  @impl true
  def run(_actor, input, opts), do: Rules.view(opts[:target].env, Page.opts(input))
end

defmodule Ket.Ops.PiiRules.Update do
  @moduledoc "Op `pii_rules.update` (06 §5.4.2, §7)."

  alias Ket.Compliance.PII.Policy
  alias Ket.Ingest.EnvConfig
  alias Ket.Ops.PiiRules.Rules
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.PiiRules.Schemas

    OpenApiSpex.schema(%{
      title: "PiiRulesUpdateInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        actions:
          Schemas.actions(
            "class (secret, contact, identifier) → context → action, merged over the stored rules"
          ),
        disabled: %Schema{
          type: :array,
          maxItems: 11,
          items: %Schema{type: :string},
          description: "built-in detectors that do not run (replaces the list)"
        },
        custom: %Schema{
          type: :array,
          maxItems: 50,
          items: Schemas.custom(),
          description: "custom regex detectors (replaces the list)"
        },
        skip_flag_props: Schemas.skip_flag_props()
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "pii_rules.update",
    summary: "Change an environment's PII redaction rules",
    description: """
    Changes how ingest handles PII found in an environment: `actions` (class → context → action, merged over the
    stored rules; contexts event_props, crash, breadcrumbs, feedback, ai_outbound; actions redact, hash = a keyed
    pseudonym so funnels still work, drop_property, drop_event, flag_only = keep and add $pii_detected, keep),
    `disabled` (built-in detectors that do not run), `custom` (up to 50 regex detectors with a name and a class) and
    `skip_flag_props` (false also scans the $flag and $variant properties; skipped by default).
    Production environments refuse disabling secret detectors or weakening secrets. Applies to data ingested after
    the change; try rules first with pii_rules.test.
    """,
    permission: "compliance:admin",
    scope: :environment,
    input: Input,
    output: Rules,
    http: {:patch, "/api/v1/environments/:env_id/pii-rules"},
    risk: :write,
    confirm: :production,
    toolset: :compliance,
    idempotent: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          actions: %{"contact" => %{"event_props" => "hash"}},
          custom: [%{name: "order_ref", class: "contact", pattern: "ORD-\\d{6}"}]
        },
        output: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          production: true,
          detectors: [
            %{
              name: "order_ref",
              class: "contact",
              builtin: false,
              enabled: true,
              locked: false,
              pattern: "ORD-\\d{6}"
            }
          ],
          actions: %{"contact" => %{"event_props" => "hash", "feedback" => "flag_only"}},
          skip_flag_props: true,
          next: nil
        },
        note: "pseudonymize contact values in event properties, detect order references"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    # re-read under lock: `settings` is rewritten whole
    env = Ket.Tenancy.lock_environment(opts[:target].env)
    old = Policy.rules(env.settings)
    new = Rules.merge(old, input)

    with :ok <- Rules.validate(new, Policy.lock_kind(env)),
         {:ok, env} <-
           Ket.Tenancy.update_environment(env, %{
             settings: Map.put(env.settings || %{}, "pii", new)
           }),
         {:ok, view} <- Rules.view(env) do
      EnvConfig.changed(env.id)
      {:ok, view, %{pii: [old, new]}}
    end
  end
end

defmodule Ket.Ops.PiiRules.Test do
  @moduledoc "Op `pii_rules.test` (06 §7): the scrubber on a sample, nothing stored."

  alias Ket.Compliance.PII
  alias Ket.Compliance.PII.Policy
  alias Ket.Ops.PiiRules.Rules
  alias OpenApiSpex.Schema

  @contexts %{
    "event_props" => :event_props,
    "crash" => :crash,
    "breadcrumbs" => :breadcrumbs,
    "feedback" => :feedback,
    "ai_outbound" => :ai_outbound
  }

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.PiiRules.Schemas

    OpenApiSpex.schema(%{
      title: "PiiRulesTestInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        text: %Schema{type: :string, maxLength: 65_536, description: "sample text"},
        value: %Schema{description: "a sample JSON value instead of text (e.g. event properties)"},
        context: %Schema{
          type: :string,
          enum: ["event_props", "crash", "breadcrumbs", "feedback", "ai_outbound"],
          description: "default event_props"
        },
        rules: %Schema{
          type: :object,
          description:
            "draft rules (the pii_rules.update shape) merged over the stored ones for this test only",
          properties: %{
            actions: Schemas.actions("class → context → action"),
            disabled: %Schema{type: :array, maxItems: 11, items: %Schema{type: :string}},
            custom: %Schema{type: :array, maxItems: 50, items: Schemas.custom()},
            skip_flag_props: Schemas.skip_flag_props()
          },
          additionalProperties: false
        }
      },
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "PiiRulesTestResult",
      type: :object,
      properties: %{
        result: %Schema{
          description: "the sample as ingest would store it (null: the whole value dropped)"
        },
        findings: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              detector: %Schema{type: :string},
              class: %Schema{type: :string},
              action: %Schema{type: :string},
              path: %Schema{
                type: :string,
                description: "JSON pointer of the value (\"\" for text)"
              }
            }
          }
        },
        dropped: %Schema{
          type: :boolean,
          description: "a drop_event rule matched: the item would not be stored"
        },
        flagged: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "flag_only detectors ($pii_detected)"
        }
      }
    })
  end

  use Ket.Op,
    name: "pii_rules.test",
    summary: "Run the PII scrubber on a sample",
    description: """
    Runs an environment's PII scrubber on sample text or a sample JSON value, as ingest would for a context
    (event_props by default; crash, breadcrumbs, feedback, ai_outbound) and returns the scrubbed result with the
    findings (detector, class, action, JSON-pointer path), whether a drop_event rule matched and the flag_only
    detectors. `rules` tries draft rules (the pii_rules.update shape, e.g. a new custom regex) without saving them.
    Nothing is stored or counted.
    """,
    permission: "compliance:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/pii-rules/test"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          text: "mail ada@example.com, card 4111 1111 1111 1111"
        },
        output: %{
          result: "mail [redacted:email], card [redacted:credit_card]",
          findings: [
            %{detector: "credit_card", class: "secret", action: "redact", path: ""},
            %{detector: "email", class: "contact", action: "redact", path: ""}
          ],
          dropped: false,
          flagged: []
        },
        note: "default rules on event properties"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    env = opts[:target].env
    rules = Rules.merge(Policy.rules(env.settings), input.rules || %{})

    with :ok <- Rules.validate(rules, Policy.lock_kind(env)) do
      policy =
        Policy.compile(Map.put(env.settings || %{}, "pii", rules), env.id, Policy.lock_kind(env))

      # a throwaway pepper: the env's real hash tokens would make this Op an HMAC oracle for compliance:read
      policy = %{policy | pepper: :crypto.strong_rand_bytes(32)}
      sample = if is_binary(input.text), do: input.text, else: Rules.json(input.value)

      {result, findings} =
        PII.scrub(sample, Map.get(@contexts, input.context, :event_props), policy)

      {:ok,
       %{
         result: result,
         findings:
           for(
             f <- findings,
             do: %{
               detector: to_string(f.detector),
               class: Atom.to_string(f.class),
               action: Atom.to_string(f.action),
               path: Enum.map_join(f.path, &("/" <> &1))
             }
           ),
         dropped: PII.drop_event?(findings),
         flagged: PII.flagged(findings)
       }}
    end
  end
end
