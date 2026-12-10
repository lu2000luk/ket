defmodule Ket.Ops.Audit.Schemas do
  @moduledoc false
  alias Ket.Error
  alias OpenApiSpex.Schema

  @org "org_01h455vb4pex5vsknk084sn02q"
  @env "env_01h455vb4pex5vsknk084sn02q"
  @aud "aud_01h455vb4pex5vsknk084sn02q"
  @mem "mem_01h455vb4pex5vsknk084sn02q"

  def ids, do: %{org: @org, env: @env, aud: @aud, mem: @mem}

  def org_id, do: %Schema{type: :string, description: "Org id (`org_...`)"}

  @nstr %Schema{type: :string, nullable: true}

  def entry,
    do: %Schema{
      type: :object,
      properties: %{
        id: %Schema{type: :string},
        op: %Schema{type: :string, description: "Op name (`read:<name>` for an audited read)"},
        actor_kind: %Schema{
          type: :string,
          description: "member, service_account, agent, mcp, system, link…"
        },
        actor_id: %Schema{type: :string},
        on_behalf_of: @nstr,
        key_id: @nstr,
        via: %Schema{
          type: :string,
          nullable: true,
          description: "surface: rest, mcp, git, sdk, obs"
        },
        resource_type: %Schema{type: :string},
        resource_id: @nstr,
        project_id: @nstr,
        env_id: @nstr,
        changes: %Schema{type: :object, description: "field: [old, new], secrets redacted"},
        request_id: @nstr,
        ip: @nstr,
        user_agent: @nstr,
        at: %Schema{type: :string, format: :"date-time"}
      }
    }

  def example_entry,
    do: %{
      id: @aud,
      op: "flags.update",
      actor_kind: "member",
      actor_id: @mem,
      on_behalf_of: nil,
      key_id: nil,
      via: "rest",
      resource_type: "flags",
      resource_id: "flg_01h455vb4pex5vsknk084sn02q",
      project_id: "prj_01h455vb4pex5vsknk084sn02q",
      env_id: @env,
      changes: %{"enabled" => [false, true]},
      request_id: "req_1",
      ip: "203.0.113.7",
      user_agent: "Mozilla/5.0",
      at: "2026-03-01T10:00:00.000Z"
    }

  @doc false
  # the `audit.list` / `audit.export` filters
  def filters,
    do: %{
      actor_id: %Schema{type: :string, description: "`mem_…`, `key_…`, `agr_…` or `system`"},
      actor_kind: %Schema{type: :string},
      op: %Schema{
        type: :string,
        description:
          "an Op name, or a prefix ending in `*` (`flags.*`, `read:*` for every audited read)"
      },
      resource_type: %Schema{
        type: :string,
        description: "the Op name's first segment, e.g. `flags`"
      },
      resource_id: %Schema{type: :string},
      project: %Schema{type: :string, description: "only entries of this `prj_…` project"},
      env: %Schema{type: :string, description: "only entries of this `env_…` environment"},
      key_id: %Schema{type: :string, description: "entries made with this API key"},
      request_id: %Schema{type: :string},
      from: %Schema{type: :string, format: :"date-time", description: "inclusive"},
      to: %Schema{type: :string, format: :"date-time", description: "exclusive"}
    }

  def filter_opts(input) do
    with {:ok, from} <- time(input.from),
         {:ok, to} <- time(input.to),
         {:ok, project} <- id(input.project, "prj"),
         {:ok, env} <- id(input.env, "env"),
         {:ok, key} <- id(input.key_id, "key") do
      {:ok,
       [
         actor_id: input.actor_id,
         actor_kind: input.actor_kind,
         op: input.op,
         resource_type: input.resource_type,
         resource_id: input.resource_id,
         project_id: project,
         env_id: env,
         key_id: key,
         request_id: input.request_id,
         from: from,
         to: to
       ]}
    end
  end

  defp id(nil, _prefix), do: {:ok, nil}

  defp id(v, prefix) do
    if Ket.ID.decode(v, prefix) == :error,
      do: {:error, Error.new(:invalid_input, "#{v} is not a #{prefix}_ id")},
      else: {:ok, v}
  end

  @doc false
  # an ISO 8601 date input (or the default when absent)
  def date(nil, default), do: {:ok, default}
  def date(%Date{} = d, _default), do: {:ok, d}

  def date(s, _default) when is_binary(s) do
    case Date.from_iso8601(s) do
      {:ok, d} -> {:ok, d}
      _ -> {:error, Error.new(:invalid_input, "from/to must be ISO 8601 dates")}
    end
  end

  @doc false
  def range(from, to) do
    cond do
      Date.compare(from, to) == :gt -> {:error, Error.new(:invalid_input, "from is after to")}
      Date.diff(to, from) > 365 -> {:error, Error.new(:invalid_input, "at most 366 days at once")}
      true -> :ok
    end
  end

  defp time(nil), do: {:ok, nil}
  defp time(%DateTime{} = t), do: {:ok, t}

  defp time(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> {:ok, t}
      _ -> {:error, Error.new(:invalid_input, "from/to must be ISO 8601 date-times")}
    end
  end

  @fields [:id, :op, :actor_kind, :actor_id, :on_behalf_of, :key_id, :via, :resource_type] ++
            [:resource_id, :project_id, :env_id, :changes, :request_id, :ip, :user_agent]

  def fields, do: @fields ++ [:at]

  def render(e), do: e |> Map.take(@fields) |> Map.put(:at, e.inserted_at)
end

defmodule Ket.Ops.Audit.List do
  @moduledoc "Op `audit.list` (06 §5.9): the org's audit log, filtered and paged."
  alias Ket.Ops.Audit.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditListInput",
      type: :object,
      properties:
        %{org_id: Schemas.org_id()} |> Map.merge(Schemas.filters()) |> Map.merge(Page.input()),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditListOutput",
      type: :object,
      properties: %{entries: %Schema{type: :array, items: Schemas.entry()}, next: Page.next()}
    })
  end

  use Ket.Op,
    name: "audit.list",
    summary: "List the audit log",
    description: """
    The org's audit log, newest first, `limit` per page (pass `next` as `after`): every Op that changed something
    (who, which surface and key, IP, request id, the changed fields as [old, new] with secrets redacted) and every
    audited sensitive read (op `read:<name>`: raw SQL runs, data and DSR exports, secret reveals, presigned object
    downloads, agent reads of PII). Filters: actor_id, actor_kind, op (exact, or a prefix ending in `*`),
    resource_type, resource_id, project, env, key_id, request_id, from/to.
    """,
    permission: "audit:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/audit"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, op: "flags.*"},
        output: %{entries: [Schemas.example_entry()], next: nil},
        note: "flag changes"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, filters} <- Schemas.filter_opts(input),
         {:ok, {entries, next}} <-
           Ket.Audit.list(opts[:target].org_id, filters, input.limit, input.after) do
      {:ok, %{entries: Enum.map(entries, &Schemas.render/1), next: next}}
    end
  end
end

defmodule Ket.Ops.Audit.Export do
  @moduledoc "Op `audit.export` (06 §5.9): the filtered audit log as CSV or JSONL."
  alias Ket.{Authz, Error}
  alias Ket.Ops.Audit.Schemas
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditExportInput",
      type: :object,
      properties:
        %{
          org_id: Schemas.org_id(),
          format: %Schema{type: :string, enum: ["jsonl", "csv"], description: "default jsonl"},
          limit: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 10_000,
            description: "rows per call (default 1000)"
          },
          after: %Schema{type: :string, description: "`next` of the previous call"}
        }
        |> Map.merge(Schemas.filters()),
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditExportOutput",
      type: :object,
      properties: %{
        format: %Schema{type: :string},
        content: %Schema{
          type: :string,
          description: "jsonl: one entry per line; csv: header row then one row per entry"
        },
        rows: %Schema{type: :integer},
        next: Page.next()
      }
    })
  end

  use Ket.Op,
    name: "audit.export",
    summary: "Export the audit log",
    description: """
    The org's audit log (same filters and order as audit.list) as JSONL or CSV text, up to 10,000 entries per call;
    pass `next` as `after` for the rest. CSV cells that a spreadsheet would run as a formula are prefixed with '.
    Needs audit:read and data:export; the export itself is audited (read:audit.export).
    """,
    permission: "audit:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/audit/export"},
    risk: :read,
    audit_read: true,
    toolset: :compliance,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, format: "jsonl", op: "read:*"},
        output: %{
          format: "jsonl",
          content:
            ~s({"actor_id":"mem_01h455vb4pex5vsknk084sn02q","op":"read:sql.query","resource_type":"sql"}\n),
          rows: 1,
          next: nil
        },
        note: "every sensitive read"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with :ok <- export_allowed(actor, t),
         {:ok, filters} <- Schemas.filter_opts(input),
         {:ok, {entries, next}} <- fetch(t.org_id, filters, input.limit || 1000, input.after, []) do
      format = input.format || "jsonl"
      rows = Enum.map(entries, &Schemas.render/1)

      {:ok, %{format: format, content: encode(format, rows), rows: length(rows), next: next},
       %{format: [nil, format], rows: [nil, length(rows)], params: [nil, Ket.Op.params(input)]}}
    end
  end

  # Ket.Repo.Page serves at most 200 rows a page: an export of up to 10,000 reads several
  defp fetch(org_id, filters, want, cursor, acc) do
    with {:ok, {rows, next}} <- Ket.Audit.list(org_id, filters, min(want, 200), cursor) do
      acc = [rows | acc]
      left = want - length(rows)

      if next && left > 0,
        do: fetch(org_id, filters, left, next, acc),
        else: {:ok, {acc |> Enum.reverse() |> Enum.concat(), next}}
    end
  end

  defp export_allowed(actor, t) do
    if Authz.can?(actor, "data:export", t),
      do: :ok,
      else: {:error, Error.new(:forbidden, "exporting the audit log needs data:export")}
  end

  defp encode("jsonl", rows), do: Enum.map_join(rows, "", &(Jason.encode!(&1) <> "\n"))

  defp encode("csv", rows) do
    fields = Schemas.fields()

    lines =
      for r <- rows do
        Enum.map_join(fields, ",", fn f -> r |> Map.get(f) |> cell() |> csv() end)
      end

    Enum.join([Enum.map_join(fields, ",", &Atom.to_string/1) | lines], "\r\n") <> "\r\n"
  end

  defp cell(nil), do: ""
  defp cell(%DateTime{} = t), do: DateTime.to_iso8601(t)
  defp cell(v) when is_map(v) or is_list(v), do: Jason.encode!(v)
  defp cell(v), do: to_string(v)

  defp csv(s) do
    s = if String.starts_with?(s, ["=", "+", "-", "@", "\t", "\r"]), do: "'" <> s, else: s

    if String.contains?(s, [",", "\"", "\r", "\n"]),
      do: "\"" <> String.replace(s, "\"", "\"\"") <> "\"",
      else: s
  end
end

defmodule Ket.Ops.Audit.Verify do
  @moduledoc "Op `audit.verify` (06 §5.9): recompute the daily hash-chain checkpoints."
  alias Ket.Audit.Checkpoint
  alias Ket.Ops.Audit.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditVerifyInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        from: %Schema{
          type: :string,
          format: :date,
          description: "first UTC day (default 30 days before `to`)"
        },
        to: %Schema{type: :string, format: :date, description: "last UTC day (default yesterday)"}
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditVerifyOutput",
      type: :object,
      properties: %{
        ok: %Schema{type: :boolean, description: "every day verified (or not checkpointed yet)"},
        from: %Schema{type: :string, format: :date},
        to: %Schema{type: :string, format: :date},
        days: %Schema{
          type: :array,
          description: "days with entries or a checkpoint",
          items: %Schema{
            type: :object,
            properties: %{
              day: %Schema{type: :string, format: :date},
              status: %Schema{
                type: :string,
                enum: ["ok", "mismatch", "chain_broken", "missing", "pending"]
              },
              entry_count: %Schema{type: :integer, description: "entries now"},
              checkpoint_count: %Schema{
                type: :integer,
                nullable: true,
                description: "entries at checkpoint time"
              },
              root_hash: %Schema{
                type: :string,
                nullable: true,
                description: "stored root (hex SHA-256)"
              },
              expected_root: %Schema{
                type: :string,
                nullable: true,
                description: "root recomputed now"
              }
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "audit.verify",
    summary: "Verify the audit log's integrity",
    description: """
    Recomputes the daily audit checkpoints of the org (a SHA-256 chain over each UTC day's entries in id order,
    seeded with the previous day's root) from `from` to `to` (at most 366 days) and compares them with the stored
    roots. Status per day: ok; mismatch (an entry was changed, added or deleted after the checkpoint); chain_broken
    (a checkpoint was altered or removed); missing (entries but no checkpoint for a past day); pending (not
    checkpointed yet). `ok` is false when any day is not ok or pending.
    """,
    permission: "audit:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/audit/verify"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, from: "2026-03-01", to: "2026-03-02"},
        output: %{
          ok: true,
          from: "2026-03-01",
          to: "2026-03-02",
          days: [
            %{
              day: "2026-03-01",
              status: "ok",
              entry_count: 42,
              checkpoint_count: 42,
              root_hash: String.duplicate("ab", 32),
              expected_root: String.duplicate("ab", 32)
            }
          ]
        },
        note: "two days, one with entries"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, to} <- Schemas.date(input.to, Date.add(Date.utc_today(), -1)),
         {:ok, from} <- Schemas.date(input.from, Date.add(to, -30)),
         :ok <- Schemas.range(from, to) do
      r = Checkpoint.verify(opts[:target].org_id, from, to)
      {:ok, Map.merge(r, %{from: Date.to_iso8601(from), to: Date.to_iso8601(to)})}
    end
  end
end

defmodule Ket.Ops.Audit.Checkpoints do
  @moduledoc "Op `audit.checkpoints` (06 §5.9): the stored daily checkpoint roots."
  alias Ket.Audit.Checkpoint
  alias Ket.Ops.Audit.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditCheckpointsInput",
      type: :object,
      properties: %{
        org_id: Schemas.org_id(),
        from: %Schema{type: :string, format: :date, description: "default 30 days before `to`"},
        to: %Schema{type: :string, format: :date, description: "default today"}
      },
      required: [:org_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "AuditCheckpointsOutput",
      type: :object,
      properties: %{
        checkpoints: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              day: %Schema{type: :string, format: :date},
              entry_count: %Schema{type: :integer},
              root_hash: %Schema{type: :string},
              prev_root_hash: %Schema{type: :string},
              created_at: %Schema{type: :string, format: :"date-time"}
            }
          }
        }
      }
    })
  end

  use Ket.Op,
    name: "audit.checkpoints",
    summary: "List audit checkpoints",
    description: """
    The org's daily audit checkpoints from `from` to `to` (at most 366 days), oldest first: entry count, root
    hash and the previous day's root (hex SHA-256). Publish or archive the roots elsewhere (or let an audit sink
    with publish_checkpoints do it) so a later audit.verify can prove the log was not rewritten.
    """,
    permission: "audit:read",
    scope: :org,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/orgs/:org_id/audit/checkpoints"},
    risk: :read,
    toolset: :compliance,
    examples: [
      %{
        input: %{org_id: Schemas.ids().org, from: "2026-03-01", to: "2026-03-01"},
        output: %{
          checkpoints: [
            %{
              day: "2026-03-01",
              entry_count: 42,
              root_hash: String.duplicate("ab", 32),
              prev_root_hash: String.duplicate("cd", 32),
              created_at: "2026-03-02T00:13:00.000Z"
            }
          ]
        },
        note: "one day"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, to} <- Schemas.date(input.to, Date.utc_today()),
         {:ok, from} <- Schemas.date(input.from, Date.add(to, -30)),
         :ok <- Schemas.range(from, to) do
      {:ok,
       %{
         checkpoints: opts[:target].org_id |> Checkpoint.list(from, to) |> Enum.map(&render/1)
       }}
    end
  end

  defp render(c),
    do: %{
      day: Date.to_iso8601(c.day),
      entry_count: c.entry_count,
      root_hash: c.root_hash,
      prev_root_hash: c.prev_root_hash,
      created_at: c.inserted_at
    }
end
