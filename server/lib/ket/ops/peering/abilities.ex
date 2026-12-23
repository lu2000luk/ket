defmodule Ket.Ops.Peering.Abilities do
  @moduledoc false
  # what the share-key Ops of 21 §9 have in common
  alias Ket.Compliance.PII.Policy
  alias Ket.Error

  @doc false
  # one of `kinds` must be shared
  def shared(share, kinds) do
    if Enum.any?(kinds, &(&1 in share.data_kinds)),
      do: :ok,
      else:
        {:error,
         Error.new(
           :forbidden,
           "the share \"#{share.name}\" does not give #{Enum.join(kinds, ", ")}: an admin of the sharing instance adds it to data_kinds with ket_shares.update",
           %{reason: "data_kinds", kinds: kinds}
         )}
  end

  @doc false
  # `Ket.Peering.Export`'s mask: the PII-tagged keys and the environment's policy, nil with `pii: raw`
  def mask(opts) do
    if keys = opts[:mask_pii],
      do: %{keys: keys, policy: Policy.for_env(opts[:target].env)}
  end

  @doc false
  def ms(desc), do: %OpenApiSpex.Schema{type: :integer, minimum: 0, description: desc}
end

defmodule Ket.Ops.Peering.Query do
  @moduledoc "Op `peering.query` (21 §9.1): an insight or SQL over what a share gives, as its own database user."
  alias Ket.{Error, Insights, Tenancy}
  alias Ket.Insights.SQL
  alias Ket.Integrations.Imports
  alias Ket.Ops.Peering.Schemas
  alias Ket.Ops.SQL.Common, as: SQLCommon
  alias Ket.Peering.{Export, Scopes}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringQueryInput",
        Map.merge(Schemas.env(), %{
          insight: %Schema{
            type: :object,
            additionalProperties: true,
            description: "an insights.query input without env_id"
          },
          sql: %Schema{
            type: :object,
            properties: %{
              query: %Schema{type: :string, minLength: 1, maxLength: 65_536},
              dialect: %Schema{type: :string, enum: ~w(ketql clickhouse duckdb doris)},
              params: %Schema{type: :object, additionalProperties: true}
            },
            required: [:query],
            additionalProperties: false,
            description: "one SELECT; dialect ketql (default) or the one of analytics_backend"
          }
        }),
        [:env_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringQueryOutput", %{
        result: %Schema{
          type: :object,
          additionalProperties: true,
          description: "as insights.query answers, or for sql {columns, rows, sql, meta}"
        }
      })
    )
  end

  use Ket.Op,
    name: "peering.query",
    summary: "Run an insight or SQL over shared data (share key)",
    description: """
    Called by the other Ket instance with its share key: runs one insight (insight) or one read-only SELECT (sql) in
    an environment of the share, as a database user of the share alone. That user reads only the tables of the shared
    data kinds and, of a kind with a row filter, only the rows that pass, whatever the query says. sql needs the
    share's sql setting and pii raw, because raw SQL cannot be masked; with pii masked an insight that names a
    PII-tagged property is refused. Results are not cached.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/peering/query"},
    risk: :read,
    toolset: :peering,
    exposure: [:rest],
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          insight: %{
            kind: "trends",
            date_range: %{from: "-7d"},
            interval: "day",
            series: [%{event: "purchase"}]
          }
        },
        output: %{
          result: %{
            "kind" => "trends",
            "timezone" => "UTC",
            "series" => [%{"label" => "purchase", "data" => [12, 9]}],
            "meta" => %{"query_ms" => 18}
          }
        },
        note: "purchases per day in the partner's shop"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, kind, result} <- answer(actor, input, opts),
         # never the text: it may hold values of the data
         do: {:ok, %{result: result}, %{query: [nil, kind]}}
  end

  defp answer(actor, %{insight: %{} = ast, sql: nil}, opts) do
    with :ok <- unmasked(ast, opts[:mask_pii]),
         {:ok, r} <- insight(actor, ast, opts),
         do: {:ok, "insight", r}
  end

  defp answer(actor, %{insight: nil, sql: %{} = sql}, opts) do
    with :ok <- sql_allowed(actor.share),
         {:ok, r} <- sql(actor, sql, opts),
         do: {:ok, "sql", r}
  end

  defp answer(_actor, _input, _opts),
    do: {:error, Error.new(:invalid_input, "give either insight or sql")}

  defp insight(actor, ast, opts) do
    t = opts[:target]

    base = [
      env_id: t.env_id,
      timezone: Tenancy.get_project(t.project_id).timezone,
      primary_source: Imports.primary_source(t),
      group_types: Ket.Groups.type_indexes(t.project_id),
      request_id: actor.request_id,
      op: "peering.query",
      # the caches are keyed by environment, not by what a share may see
      cache: false,
      auto_sample: false,
      # an aggregate cannot be filtered after the fact
      prefer: if(is_map_key(actor.share.row_filters, "events"), do: :raw)
    ]

    Scopes.run(actor.share, t.env_id, fn creds ->
      exec = &Ket.Query.execute(&1, Keyword.merge([ch_message: true] ++ &2, creds.query))
      Insights.run(ast, base ++ [database: creds.database, executor: exec])
    end)
  end

  defp sql(actor, sql, opts) do
    t = opts[:target]

    base =
      SQLCommon.opts(actor, opts) ++
        [
          op: "peering.query",
          timezone: Tenancy.get_project(t.project_id).timezone,
          group_types: Ket.Groups.type_indexes(t.project_id),
          cohorts:
            if("cohorts" in actor.share.data_kinds,
              do: Enum.map(Ket.Cohorts.list(t.project_id), &%{id: &1.id, name: &1.name}),
              else: []
            )
        ]

    q = Map.take(sql, [:query, :dialect, :params])
    Scopes.run(actor.share, t.env_id, fn creds -> SQL.run(q, base ++ [creds: creds.sql]) end)
  end

  defp sql_allowed(%{sql: true, pii: "raw"}), do: :ok

  defp sql_allowed(share) do
    need =
      [{share.sql, "sql: true"}, {share.pii == "raw", "pii: \"raw\""}]
      |> Enum.reject(&elem(&1, 0))
      |> Enum.map_join(" and ", &elem(&1, 1))

    {:error,
     Error.new(
       :forbidden,
       "the share \"#{share.name}\" allows no SQL (its results cannot be masked): an admin of the sharing instance sets #{need} with ket_shares.update",
       %{reason: "sql"}
     )}
  end

  # a breakdown or a filter by a tagged property shows its values, whichever of its names it uses
  defp unmasked(_ast, nil), do: :ok

  defp unmasked(ast, keys) do
    covered = Export.covered(keys)

    named =
      Enum.filter(
        props(ast) ++ nodes(ast),
        &(Export.covered?(&1, covered) or hd(String.split(&1, ".")) in keys)
      )

    cond do
      named != [] -> {:error, masked(Enum.uniq(named))}
      every_property?(ast) and Enum.any?(keys) -> {:error, masked(["user_properties"])}
      true -> :ok
    end
  end

  defp props(%_{} = s), do: s |> Map.from_struct() |> props()

  defp props(%{} = m) do
    Enum.flat_map(m, fn {k, v} ->
      if to_string(k) == "prop" and is_binary(v), do: [v], else: props(v)
    end)
  end

  defp props(l) when is_list(l), do: Enum.flat_map(l, &props/1)
  defp props(_), do: []

  # the nodes of a path are page paths and screen names (`Ket.Query.Ast.Paths`)
  defp nodes(ast) do
    if (ast["kind"] || ast[:kind]) == "paths" do
      paths = ast["paths"] || ast[:paths] || %{}
      types = paths["types"] || paths[:types] || ~w(page screen)
      for {t, prop} <- [{"page", "$pathname"}, {"screen", "$screen_name"}], t in types, do: prop
    else
      []
    end
  end

  defp every_property?(ast) do
    case ast["correlation"] || ast[:correlation] do
      %{} = c -> (c["type"] || c[:type]) == "user_properties"
      _ -> false
    end
  end

  defp masked(names),
    do:
      Error.new(
        :forbidden,
        "the share masks personal data, and the insight reads #{Enum.join(names, ", ")}: leave it out, or an admin of the sharing instance sets pii: \"raw\" with ket_shares.update",
        %{reason: "pii", properties: names}
      )
end

defmodule Ket.Ops.Peering.ObsQuery do
  @moduledoc "Op `peering.obs_query` (21 §9.1): a normalized observability query over a share's telemetry."
  alias Ket.Obs.{Federation, Query}
  alias Ket.Ops.Obs.Common
  alias Ket.Ops.Peering.{Abilities, Schemas}
  alias Ket.Peering.Scopes
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringObsQueryInput",
        Map.merge(Schemas.env(), %{
          shape: %Schema{type: :string, enum: Query.shapes()},
          query: %Schema{
            type: :object,
            additionalProperties: true,
            description: "the shape's fields, as obs.query takes them"
          }
        }),
        [:env_id, :shape]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringObsQueryOutput", %{
        shape: %Schema{type: :string},
        result: %Schema{
          type: :object,
          additionalProperties: true,
          description: "spans, traces, logs, series, names or values by shape"
        }
      })
    )
  end

  use Ket.Op,
    name: "peering.obs_query",
    summary: "Query shared traces, logs and metrics (share key)",
    description: """
    Called by the other Ket instance with its share key when its obs.query asks this one: answers one normalized query
    (trace_get, trace_search, log_search, metric_range, labels) from this instance's own traces, logs and metrics of an
    environment of the share. The signal's data kind must be shared; its row filter is applied by the database, and
    with pii masked names, attributes and bodies are masked. Other sources of this instance are never asked.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/peering/obs_query"},
    risk: :read,
    toolset: :peering,
    exposure: [:rest],
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          shape: "trace_search",
          query: %{service: "checkout", status: "error"}
        },
        output: %{
          shape: "trace_search",
          result: %{
            "traces" => [
              %{
                "trace_id" => "5b8efff798038103d269b633813fc60c",
                "root_service" => "checkout",
                "root_name" => "POST /cart/checkout",
                "start_ms" => 1_795_000_000_000,
                "duration_ms" => 250,
                "span_count" => 4,
                "error_count" => 1
              }
            ],
            "partial" => false
          }
        },
        note: "failed checkouts of the last hour"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, q} <- Query.new(input.shape, input.query || %{}),
         signal = Query.signal(q),
         :ok <- Abilities.shared(actor.share, [signal]),
         {:ok, result} <- read(actor, q, signal, t, opts),
         do: {:ok, %{shape: input.shape, result: result}, %{shape: [nil, input.shape]}}
  end

  defp read(actor, q, signal, t, opts) do
    Scopes.run(actor.share, t.env_id, fn creds ->
      read_opts =
        actor
        |> Common.read_opts(opts)
        |> Keyword.merge(
          creds: creds.query,
          database: creds.database,
          # the rollup of traces knows no filter
          from_spans: signal == "traces" and is_map_key(actor.share.row_filters, "traces")
        )

      Federation.local(t.env_id, q, mask: Common.mask(actor, t), read_opts: read_opts)
    end)
  end
end

defmodule Ket.Ops.Peering.Export do
  @moduledoc "Op `peering.export` (21 §9.2): pages of a share's rows for a copy."
  alias Ket.Error
  alias Ket.Ops.Peering.{Abilities, Schemas}
  alias Ket.Peering.Export
  alias OpenApiSpex.Schema

  @default_limit 1000
  @max_limit 10_000
  @default_bytes 8 * 1024 * 1024
  @max_bytes 64 * 1024 * 1024

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringExportInput",
        Map.merge(Schemas.env(), %{
          kind: %Schema{type: :string, enum: Export.kinds()},
          from: Abilities.ms("start of the range, unix ms (users: when they were last seen)"),
          to: Abilities.ms("end of the range, exclusive"),
          cursor: %Schema{
            type: :string,
            maxLength: 300,
            pattern: "^\\d{1,16}:",
            description: "next of the previous page"
          },
          limit: %Schema{
            type: :integer,
            minimum: 1,
            maximum: 10_000,
            description: "rows, default 1000"
          },
          max_bytes: %Schema{
            type: :integer,
            minimum: 1024,
            maximum: 64 * 1024 * 1024,
            description: "ends the page early (at least one row comes); default 8 MiB"
          },
          counts: %Schema{type: :boolean, description: "only the row count of every hour"}
        }),
        [:env_id, :kind, :from, :to]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringExportOutput", %{
        rows: %Schema{
          type: :array,
          items: %Schema{type: :object, additionalProperties: true},
          description: "rows with their schema_version (row_schemas of peering.hello)"
        },
        next: Schemas.nstr("cursor of the next page; null at the end"),
        hours: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            properties: %{
              hour: %Schema{type: :integer, description: "start, unix ms"},
              rows: %Schema{type: :integer}
            }
          },
          description: "with counts: the hours that have rows"
        }
      })
    )
  end

  use Ket.Op,
    name: "peering.export",
    summary: "Read shared rows page by page (share key)",
    description: """
    Called by the other Ket instance with its share key while it copies data: the rows of one data kind (events, users,
    traces, logs, metrics) of an environment in [from, to), ordered by time and key, with the share's row filter and,
    with pii masked, without personal data. Rows that came from another instance and erased people are left out. next
    continues; counts: true gives the rows per hour instead, to compare with a copy. At most export_rows_per_min rows a
    minute (429 with retry-after).
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/peering/export"},
    risk: :read,
    toolset: :peering,
    exposure: [:rest],
    pii_output: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          kind: "events",
          from: 1_795_000_000_000,
          to: 1_795_000_060_000,
          limit: 1
        },
        output: %{
          rows: [
            %{
              "schema_version" => "1.1",
              "uuid" => "0190b0a0-0000-7000-8000-000000000001",
              "event" => "purchase",
              "ts" => 1_795_000_001_000
            }
          ],
          next: "1795000001000:0190b0a0-0000-7000-8000-000000000001"
        },
        note: "the first event of a minute"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    q = %{
      kind: input.kind,
      from: input.from,
      to: input.to,
      cursor: cursor(input.cursor),
      limit: min(input.limit || @default_limit, @max_limit),
      max_bytes: min(input.max_bytes || @default_bytes, @max_bytes)
    }

    with :ok <- range(q),
         :ok <- Abilities.shared(actor.share, [q.kind]),
         {:ok, out} <- read(actor.share, input.counts, q, opts) do
      rows = out[:rows] && length(out.rows)
      {:ok, out, %{kind: [nil, q.kind], from: [nil, q.from], to: [nil, q.to], rows: [nil, rows]}}
    end
  end

  defp range(%{from: from, to: to}) when from < to, do: :ok
  defp range(_), do: {:error, Error.new(:invalid_input, "from must be before to")}

  defp read(_share, true, %{kind: "users"}, _opts),
    do:
      {:error,
       Error.new(:invalid_input, "users have no hourly counts: they move as they come back")}

  defp read(share, true, q, opts) do
    with {:ok, hours} <- Export.hours(share, opts[:target].env_id, q),
         do: {:ok, %{hours: for({h, n} <- Enum.sort(hours), do: %{hour: h, rows: n})}}
  end

  defp read(share, _counts, q, opts) do
    t = opts[:target]
    ctx = %{mask: Abilities.mask(opts), groups: Ket.Groups.type_indexes(t.project_id)}

    with {:ok, page} <- Export.page(share, t.env_id, q, ctx),
         do: {:ok, %{rows: page.rows, next: next(page.next)}}
  end

  defp next(nil), do: nil
  defp next({ms, tie}), do: "#{ms}:#{tie}"

  # the schema's pattern made sure of the number
  defp cursor(nil), do: nil

  defp cursor(s) do
    [ms, tie] = String.split(s, ":", parts: 2)
    {String.to_integer(ms), tie}
  end
end

defmodule Ket.Ops.Peering.DsrLog do
  @moduledoc "Op `peering.dsr_log` (21 §9.2): who was erased, as salted hashes."
  alias Ket.Compliance.Tombstones
  alias Ket.Ops.Peering.{Abilities, Schemas}
  alias Ket.Peering.Erasures
  alias OpenApiSpex.Schema

  @people ~w(events users traces logs)

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringDsrLogInput",
        Map.merge(Schemas.env(), %{
          after_ms: Abilities.ms("erased_ms of the last entry read; 0 from the start"),
          after_hash: %Schema{type: :string, maxLength: 64, description: "its hash"},
          limit: %Schema{type: :integer, minimum: 1, maximum: elem(Erasures.limits(), 1)}
        }),
        [:env_id]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringDsrLogOutput", %{
        salt: %Schema{type: :string, description: "the environment's; hash = sha256(salt:id)"},
        entries: %Schema{
          type: :array,
          description: "in order of time; fewer than limit: the end",
          items: %Schema{
            type: :object,
            properties: %{
              hash: %Schema{type: :string},
              erased_ms: %Schema{type: :integer}
            }
          }
        }
      })
    )
  end

  use Ket.Op,
    name: "peering.dsr_log",
    summary: "Read the erased people of a shared environment (share key)",
    description: """
    Called by the other Ket instance with its share key on every copy run: the people erased in an environment of the
    share, each distinct id only as sha256(salt:id), so the caller finds the ones it copied and learns nothing about
    the others. It removes them from its copy. Kept for KET_PEERING_DSR_LOG_DAYS.
    """,
    permission: "analytics:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/peering/dsr_log"},
    risk: :read,
    toolset: :peering,
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, after_ms: 0},
        output: %{
          salt: String.duplicate("a1", 32),
          entries: [%{hash: String.duplicate("b2", 32), erased_ms: 1_795_000_000_000}]
        },
        note: "one person erased so far"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id
    limit = input.limit || elem(Erasures.limits(), 0)

    with :ok <- Abilities.shared(actor.share, @people) do
      rows = Tombstones.list(env_id, {input.after_ms || 0, input.after_hash || ""}, limit)

      {:ok,
       %{
         salt: Tombstones.salt(env_id),
         entries: Enum.map(rows, &%{hash: &1.subject_hash, erased_ms: &1.erased_ms})
       }, %{entries: [nil, length(rows)]}}
    end
  end
end

defmodule Ket.Ops.Peering.DsrForward do
  @moduledoc "Op `peering.dsr_forward` (21 §9.2): erasures of a peer that copied from here, as `manual` requests."
  alias Ket.Ops.Peering.{Abilities, Schemas}
  alias Ket.Peering.{Erasures, Push, Scopes}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringDsrForwardInput",
        Map.merge(Schemas.env(), %{
          salt: %Schema{type: :string, minLength: 16, maxLength: 128},
          hashes: %Schema{
            type: :array,
            minItems: 1,
            maxItems: elem(Erasures.limits(), 1),
            items: %Schema{type: :string, pattern: "^[0-9a-f]{64}$"},
            description: "sha256(salt:id) of every distinct id erased there"
          }
        }),
        [:env_id, :salt, :hashes]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringDsrForwardOutput", %{
        filed: %Schema{type: :integer, description: "requests filed for people known here"}
      })
    )
  end

  use Ket.Op,
    name: "peering.dsr_forward",
    summary: "Report people erased at the other instance (share key)",
    description: """
    Called by the other Ket instance with its share key when it copies data from here and its dsr_forward setting is
    on: salted hashes of the people it erased. For each one with events in what the share gives, a manual data subject
    request is filed for this instance's admins, who decide (compliance.dsr). Nothing is erased by itself.
    """,
    # filing a request changes no data; `dsr:write` itself is never shared
    permission: "analytics:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/peering/dsr_forward"},
    risk: :write,
    toolset: :peering,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          salt: String.duplicate("a1", 32),
          hashes: [String.duplicate("b2", 32)]
        },
        output: %{filed: 1},
        note: "one person who also has data here"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    share = actor.share

    with :ok <- Abilities.shared(share, ["events"]),
         {:ok, n} <-
           Scopes.run(share, t.env_id, fn creds ->
             Erasures.receive(
               t.env,
               Push.name(share),
               {input.salt, input.hashes},
               {creds.query, creds.database}
             )
           end),
         do: {:ok, %{filed: n}, %{hashes: [nil, length(input.hashes)], filed: [nil, n]}}
  end
end

defmodule Ket.Ops.Peering.AlertsPush do
  @moduledoc "Op `peering.alerts_push` (21 §9.4): an incident of a peer."
  alias Ket.AlertRules.Rule
  alias Ket.Ops.Peering.Schemas
  alias Ket.Peering.Push
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringAlertsPushInput",
        %{
          id: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 100,
            description: "incident id there"
          },
          title: %Schema{type: :string, minLength: 1, maxLength: 500},
          status: %Schema{type: :string, enum: ~w(firing resolved)},
          severity: %Schema{type: :string, enum: Rule.severities()},
          summary: %Schema{type: :string, maxLength: 10_000, nullable: true},
          labels: %Schema{type: :object, additionalProperties: true},
          source: %Schema{type: :string, maxLength: 100, description: "what raised it there"}
        },
        [:id, :title, :status]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringAlertsPushOutput", %{
        status: %Schema{
          type: :string,
          enum: ~w(firing resolved filtered),
          description: "filtered: the share's push filter left it out"
        }
      })
    )
  end

  use Ket.Op,
    name: "peering.alerts_push",
    summary: "Send an incident here (share key)",
    description: """
    Called by the other Ket instance with its share key when an alert of its fires or resolves and a forward rule sends
    alerts here: opens or resolves an incident in the environment named by the share's push.alerts and notifies
    through its default alert routes. The incident's source is ket_peer. Sending the same alert again counts one more
    occurrence and notifies nobody.
    """,
    permission: "alerts:write",
    # the share names the environment, not the caller
    scope: :instance,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/peering/alerts_push"},
    risk: :write,
    toolset: :peering,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          id: "inc_01h455vb4pex5vsknk084sn02q",
          title: "Checkout errors above 5 %",
          status: "firing",
          severity: "critical",
          labels: %{"service" => "checkout"}
        },
        output: %{status: "firing"},
        note: "an edge instance reports to the central one"
      }
    ]

  @impl true
  def self_service?(actor, _input, _target), do: actor.kind == :peer

  @impl true
  def run(actor, input, _opts) do
    share = Map.put(actor.share, :org_id, actor.org_id)

    with {:ok, status, env_id} <- Push.alert(share, Ket.Op.params(input)) do
      {:ok, %{status: to_string(status)},
       %{alert: [nil, input.id], status: [nil, to_string(status)], env_id: [nil, env_id]}}
    end
  end
end

defmodule Ket.Ops.Peering.Call do
  @moduledoc """
  Op `peering.call` (21 §9.3): runs an Op of this instance for a peer. The Op runs through `Ket.Ops.run/4` with the
  same share actor, so the gate, the share's scope, masking and limits are the Op's own, and so is the audit entry.
  """
  alias Ket.Ops.Catalog
  alias Ket.Ops.Peering.Schemas
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.input(
        "PeeringCallInput",
        %{
          op: %Schema{
            type: :string,
            minLength: 1,
            maxLength: 128,
            description: "a name of peering.ops"
          },
          input: %Schema{
            type: :object,
            additionalProperties: true,
            description: "the Op's input, by its input_schema"
          }
        },
        [:op]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(
      Schemas.output("PeeringCallOutput", %{
        result: %Schema{description: "the Op's output, by its output_schema"}
      })
    )
  end

  use Ket.Op,
    name: "peering.call",
    summary: "Run an Op the share allows (share key)",
    description: """
    Called by the other Ket instance with its share key: runs one Op of peering.ops with input and answers its output
    as result. The share decides: its ops patterns, mode, allow_destructive, data kinds, row filters, projects and
    environments, masking and limits. The audit log has the Op with the share as actor. ket-op-schema names the schema
    the caller knows; when the input does not fit the current one the answer is invalid_input with reason
    peer_schema_mismatch. An Op that starts a long run answers its handle; read it with the Op that polls it.
    """,
    permission: "shares:read",
    scope: :instance,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/peering/ops/:op"},
    # the Op it runs has its own risk, transaction and audit
    risk: :read,
    toolset: :peering,
    exposure: [:rest],
    examples: [
      %{
        input: %{op: "flags.list", input: %{env_id: Schemas.ids().env_id}},
        output: %{result: %{"flags" => []}},
        note: "the partner's flags"
      }
    ]

  @impl true
  def self_service?(actor, _input, _target), do: actor.kind == :peer

  @impl true
  def run(actor, input, opts) do
    opts = Keyword.take(opts, [:ip, :user_agent, :peer])

    with {:ok, result} <- Ket.Ops.run(input.op, actor, args(actor, input), opts),
         do: {:ok, %{result: result}}
  end

  # the caller cannot know the id of this org: nothing the peer reads names it
  defp args(actor, input) do
    args = input.input || %{}

    case Ket.Ops.fetch(input.op) do
      {:ok, op} -> Catalog.defaults(op, actor, args)
      :error -> args
    end
  end
end
