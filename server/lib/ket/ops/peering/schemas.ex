defmodule Ket.Ops.Peering.Schemas do
  @moduledoc false
  # shared fields, views and examples of the Ket-to-Ket Ops (21 §8, §12, #411)
  alias Ket.{Error, Keys}
  alias Ket.Ops.PeerGate
  alias Ket.Peering.Share
  alias OpenApiSpex.Schema

  @ids %{
    org_id: "org_01h455vb4pex5vsknk084sn02q",
    project_id: "prj_01h455vb4pex5vsknk084sn02q",
    env_id: "env_01h455vb4pex5vsknk084sn02q",
    share_id: "ksh_01h455vb4pex5vsknk084sn02q",
    request_id: "kpr_01h455vb4pex5vsknk084sn02q",
    integration_id: "int_01h455vb4pex5vsknk084sn02q",
    member_id: "mem_01h455vb4pex5vsknk084sn02q",
    key_id: "key_01h455vb4pex5vsknk084sn02q",
    local_instance: "0b7b3f6e-6a3c-4f0e-9b0e-6d5f0a3c2b11",
    remote_instance: "5f0c1d2e-8f7a-4d61-a3f1-2b9c4e7d8a90"
  }
  @ts "2026-12-01T10:00:00.000000Z"

  def ids, do: @ids
  def ts_example, do: @ts

  def org, do: %{org_id: %Schema{type: :string, description: "Org id (`org_...`)"}}
  def env, do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}

  def share_ref, do: %Schema{type: :string, description: "`ksh_` id"}
  def request_ref, do: %Schema{type: :string, description: "`kpr_` id"}

  def integration_ref,
    do: %Schema{type: :string, description: "the `ket` integration: `int_` id or name"}

  def input(title, props, required),
    do: %{
      title: title,
      type: :object,
      properties: props,
      required: required,
      additionalProperties: false
    }

  def output(title, props), do: %{title: title, type: :object, properties: props}

  def nstr(desc \\ nil), do: %Schema{type: :string, nullable: true, description: desc}

  def ts(desc \\ nil),
    do: %Schema{type: :string, format: :"date-time", nullable: true, description: desc}

  def strings(desc), do: %Schema{type: :array, items: %Schema{type: :string}, description: desc}

  def all_or(what),
    do: %Schema{
      oneOf: [
        %Schema{type: :string, enum: ["*"]},
        %Schema{type: :array, items: %Schema{type: :string}, minItems: 1}
      ],
      description: "#{what}, or \"*\" for every current and future one"
    }

  def data_kinds,
    do: %Schema{
      type: :array,
      items: %Schema{type: :string, enum: Share.kinds()},
      description: "the data the peer reads"
    }

  def mode, do: %Schema{type: :string, enum: ~w(read read_write)}

  def ops,
    do: %Schema{
      type: :array,
      nullable: true,
      items: %Schema{type: :string},
      description:
        "Op names or patterns (`flags.*`) the peer may call; null: the read Ops of the data kinds"
    }

  @limits ~w(requests_per_min concurrent_queries export_rows_per_min push_events_per_s)a

  def limits,
    do: %Schema{
      type: :object,
      properties:
        Map.new(@limits, fn k ->
          {default, min, max} = Share.limits()[Atom.to_string(k)]

          {k,
           %Schema{
             type: :integer,
             minimum: min,
             maximum: max,
             description: "default #{default}"
           }}
        end),
      additionalProperties: false
    }

  @doc false
  # the share fields an admin sets, as input properties
  def share_input,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200},
      description: %Schema{type: :string, maxLength: 2000, nullable: true},
      projects: all_or("project ids"),
      envs: all_or("environment ids of those projects"),
      data_kinds: data_kinds(),
      row_filters: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :string},
        description:
          "per data kind a KEX expression over its row, e.g. {\"events\": \"event.name == 'purchase'\"}; replaces all filters"
      },
      mode: mode(),
      ops: ops(),
      allow_destructive: %Schema{
        type: :boolean,
        description: "also Ops that need a confirmation; the peer calls them without one"
      },
      push: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :object, additionalProperties: true},
        description:
          "what the peer may send here: events, traces, logs, metrics or alerts → {env_id, filter?} (filter: KEX)"
      },
      pii: %Schema{
        type: :string,
        enum: ~w(masked raw),
        description: "masked: PII-tagged properties come masked, as without pii:read"
      },
      sql: %Schema{
        type: :boolean,
        description:
          "read-only SQL allowed; it needs every data kind that has rows (default: on with events or traces)"
      },
      limits: limits(),
      ip_allow: strings("CIDRs the peer calls from; empty: any address"),
      expires_at: ts("when the share ends; null: never")
    }

  @doc false
  # `"*"` is null in the row; explicit nulls clear
  def attrs(input, opts, nullable) do
    input
    |> Ket.Op.params()
    |> Map.take([:reset_peer | Share.fields()])
    |> Map.merge(Ket.Op.nulls(opts, nullable))
    |> Map.new(fn
      {k, "*"} when k in [:projects, :envs] -> {k, nil}
      {:limits, limits} -> {:limits, strings_keys(limits)}
      kv -> kv
    end)
  end

  defp strings_keys(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  # --- views --------------------------------------------------------------------------------------------------------

  def status(%{revoked_at: %DateTime{}}), do: "revoked"

  def status(%{expires_at: %DateTime{} = at}),
    do: if(DateTime.after?(at, DateTime.utc_now()), do: "active", else: "expired")

  def status(_share), do: "active"

  @doc false
  def shares(rows) do
    keys = rows |> Enum.map(& &1.id) |> Keys.share_keys() |> Enum.group_by(& &1.share_id)
    Enum.map(rows, &share(&1, Map.get(keys, &1.id, [])))
  end

  def share(s), do: s |> List.wrap() |> shares() |> hd()

  defp share(s, keys) do
    key = List.first(keys)

    s
    |> Map.take(
      ~w(id org_id name description data_kinds row_filters allow_destructive push sql ip_allow
      expires_at revoked_at revoked_by created_by updated_by updated_at)a
    )
    |> Map.merge(%{
      projects: s.projects || "*",
      envs: s.envs || "*",
      mode: to_string(s.mode),
      ops: s.ops,
      pii: to_string(s.pii),
      limits: Share.effective_limits(s),
      status: status(s),
      peer:
        s.peer_instance_id &&
          %{
            instance_id: s.peer_instance_id,
            name: s.peer["name"],
            ket_version: s.peer["ket_version"],
            pinned_at: s.peer_pinned_at,
            last_hello_at: s.peer["last_hello_at"]
          },
      key:
        key &&
          %{
            id: key.id,
            display_prefix: key.display_prefix,
            created_at: key.inserted_at,
            rotating: length(keys) > 1
          },
      last_used_at:
        keys
        |> Enum.map(& &1.last_used_at)
        |> Enum.reject(&is_nil/1)
        |> Enum.max(DateTime, fn -> nil end),
      created_at: s.inserted_at
    })
  end

  def share_example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.share_id,
          org_id: @ids.org_id,
          name: "partner reporting",
          description: nil,
          status: "active",
          projects: [@ids.project_id],
          envs: "*",
          data_kinds: ["events", "flags"],
          row_filters: %{},
          mode: "read",
          ops: nil,
          allow_destructive: false,
          push: %{},
          pii: "masked",
          sql: false,
          limits: %{
            requests_per_min: 600,
            concurrent_queries: 4,
            export_rows_per_min: 1_000_000,
            push_events_per_s: 5000
          },
          ip_allow: [],
          expires_at: nil,
          peer: nil,
          key: %{
            id: @ids.key_id,
            display_prefix: "ket_shr_4fQ2",
            created_at: @ts,
            rotating: false
          },
          last_used_at: nil,
          revoked_at: nil,
          revoked_by: nil,
          created_by: @ids.member_id,
          created_at: @ts,
          updated_by: nil,
          updated_at: @ts
        },
        over
      )

  @doc false
  # a pattern that allows nothing is a mistake the admin should see now, not in the peer's 403s
  def check_patterns(share) do
    case PeerGate.idle_patterns(share) do
      [] ->
        :ok

      idle ->
        {:error,
         Error.new(
           :invalid_input,
           "ops: " <> Enum.map_join(idle, "; ", &"#{&1} allows nothing (#{why(share, &1)})"),
           %{reason: "idle_patterns", patterns: idle}
         )}
    end
  end

  defp why(share, pattern) do
    case PeerGate.why_idle(share, pattern) do
      nil -> "no Op has this name"
      {op, fix} -> "#{op}: #{fix}"
    end
  end

  @doc false
  def by(%Ket.Actor{kind: :member, id: id}), do: id
  def by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"

  # --- pairing requests -----------------------------------------------------------------------------------------------

  def scope_props,
    do: %{
      projects: all_or("project ids or slugs"),
      envs: all_or("environment ids or slugs"),
      data_kinds: data_kinds(),
      mode: mode(),
      ops: ops(),
      push: %Schema{
        type: :array,
        items: %Schema{type: :string, enum: Share.push_kinds()},
        description: "what the requester wants to send"
      },
      duration_s: %Schema{
        type: :integer,
        minimum: 60,
        nullable: true,
        description: "how long the share should last; null: no end"
      }
    }

  def scope_input,
    do: %Schema{
      type: :object,
      properties: scope_props(),
      additionalProperties: false,
      description: "what to ask for; projects and envs default to \"*\", mode to read"
    }

  @doc false
  # an input scope with the string keys the wire and the row have
  def scope_map(%{} = scope),
    do: for({k, v} <- scope, k != :__struct__, v != nil, into: %{}, do: {to_string(k), v})

  def scope_example,
    do: %{
      projects: ["shop"],
      envs: ["production"],
      data_kinds: ["events", "flags"],
      mode: "read",
      ops: nil,
      push: [],
      duration_s: nil
    }

  def requested(scope),
    do: Map.new(scope_props(), fn {k, _} -> {k, scope[to_string(k)]} end)
end

defmodule Ket.Ops.Peering.ShareView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Peering.Schemas
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KetShare",
    type: :object,
    properties:
      Map.merge(Schemas.share_input(), %{
        id: Schemas.share_ref(),
        org_id: %Schema{type: :string},
        status: %Schema{type: :string, enum: ~w(active expired revoked)},
        peer: %Schema{
          type: :object,
          nullable: true,
          description: "the Ket instance pinned by the first handshake; null before it",
          properties: %{
            instance_id: %Schema{type: :string},
            name: Schemas.nstr(),
            ket_version: Schemas.nstr(),
            pinned_at: Schemas.ts(),
            last_hello_at: Schemas.ts()
          }
        },
        key: %Schema{
          type: :object,
          nullable: true,
          description: "the active key (never the key itself); null once revoked",
          properties: %{
            id: %Schema{type: :string},
            display_prefix: %Schema{type: :string},
            created_at: Schemas.ts(),
            rotating: %Schema{
              type: :boolean,
              description: "the previous key still works (rotation grace)"
            }
          }
        },
        last_used_at: Schemas.ts("up to a minute late"),
        revoked_at: Schemas.ts(),
        revoked_by: Schemas.nstr(),
        created_by: Schemas.nstr(),
        created_at: Schemas.ts(),
        updated_by: Schemas.nstr(),
        updated_at: Schemas.ts()
      })
  })
end
