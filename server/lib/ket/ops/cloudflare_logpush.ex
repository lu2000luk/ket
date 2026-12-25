defmodule Ket.Ops.CloudflareLogpush.Schemas do
  @moduledoc false
  # shared schemas, examples and steps of the `cloudflare_logpush.*` Ops (28 §10-§12)
  alias Ket.Cloudflare.Logpush.{Datasets, Mapper}
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Error
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias OpenApiSpex.Schema

  @ids Map.merge(C.ids(), %{
         id: "cfj_01h455vb4pex5vsknk084sn02q",
         zone: "023e105f4ecef8ad9ca31a8372d0c353"
       })
  @token "ket_sk_4fQ2xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"

  def ids, do: @ids
  def token, do: @token
  def job_id, do: C.str("job id (`cfj_...`)")

  def dataset(d), do: %Schema{type: :string, enum: Datasets.names(), description: d}
  def scope(d), do: %Schema{type: :string, enum: ["account", "zone"], description: d}

  def settings,
    do: %{
      name: %Schema{
        type: :string,
        minLength: 1,
        maxLength: 128,
        description: "the job's name at Cloudflare"
      },
      fields: %Schema{
        type: :array,
        minItems: 1,
        maxItems: 300,
        uniqueItems: true,
        items: %Schema{type: :string, maxLength: 128},
        description:
          "the fields Cloudflare sends (default: those Ket reads); cloudflare_logpush.guide lists them and the " <>
            "required ones"
      },
      filter: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          ~S(Cloudflare's filter, e.g. `{"where": {"key": "EdgeResponseStatus", "operator": "geq", "value": 500}}`, ) <>
            "at most 1,000 bytes as JSON; null = everything"
      },
      sample_rate: %Schema{
        type: :number,
        minimum: 0,
        exclusiveMinimum: true,
        maximum: 1,
        description: "the share of records Cloudflare sends (default 1)"
      },
      edge_mode: edge_mode("default errors"),
      annotate: annotate("default #{Enum.join(Mapper.default_groups(), ", ")}"),
      enabled: C.bool("false: Cloudflare keeps the job but sends nothing (default true)"),
      silence_after_s: %Schema{
        type: :integer,
        minimum: 0,
        maximum: 604_800,
        nullable: true,
        description:
          "seconds without a delivery after which the job counts as silent; 0 or null = never (default: many datasets " <>
            "are empty for days)"
      }
    }

  def edge_mode(default),
    do: %Schema{
      type: :string,
      enum: ["errors", "all"],
      description:
        "http_requests without a kept trace: errors stores server errors, blocked requests and worker failures; " <>
          "all stores every request (#{default})"
    }

  def annotate(default),
    do: %Schema{
      type: :array,
      uniqueItems: true,
      items: %Schema{type: :string, enum: Mapper.groups()},
      description:
        "audit logs: the changes that become chart annotations (#{default}); empty = none"
    }

  def job_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.id,
          env_id: @ids.env_id,
          name: "ket-production-workers_trace_events",
          dataset: "workers_trace_events",
          scope: "account",
          scope_id: @ids.account,
          scope_name: nil,
          mode: "paste",
          integration_id: nil,
          cloudflare_job_id: nil,
          endpoint: "https://ket.example.com/logpush/v1/workers_trace_events",
          key_id: @ids.key_id,
          key_prefix: "ket_sk_4fQ2x",
          key_live: true,
          fields: ["EventTimestampMs", "ScriptName", "Outcome", "Logs", "Exceptions"],
          filter: nil,
          sample_rate: 1.0,
          edge_mode: "errors",
          annotate: Mapper.default_groups(),
          enabled: true,
          verified_at: "2027-02-01T10:01:00Z",
          last_delivery_at: "2027-02-01T10:05:12Z",
          last_error: nil,
          last_error_at: nil,
          silence_after_s: nil,
          delivery: %{state: "ok", reason: nil},
          cloudflare: %{last_complete: nil, last_error: nil, error: nil, checked_at: nil},
          counters: %{
            requests: 42,
            items: 1830,
            bytes: 912_004,
            rejected: 0,
            deduped: 1,
            sampled: 0,
            limited: 0
          },
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2027-02-01T10:00:00Z",
          updated_at: "2027-02-01T10:00:00Z"
        },
        extra
      )

  def new_job_example(extra \\ %{}),
    do:
      job_example(
        Map.merge(
          %{
            verified_at: nil,
            last_delivery_at: nil,
            delivery: %{state: "waiting", reason: "No data has arrived yet."},
            counters: %{
              requests: 0,
              items: 0,
              bytes: 0,
              rejected: 0,
              deduped: 0,
              sampled: 0,
              limited: 0
            }
          },
          extra
        )
      )

  def api_example(extra \\ %{}),
    do:
      job_example(
        Map.merge(
          %{
            name: "ket-production-http_requests",
            dataset: "http_requests",
            scope: "zone",
            scope_id: @ids.zone,
            scope_name: "example.com",
            mode: "api",
            integration_id: @ids.install,
            cloudflare_job_id: "146",
            endpoint: "https://ket.example.com/logpush/v1/http_requests",
            fields: ["RayID", "EdgeStartTimestamp", "EdgeResponseStatus", "ClientRequestPath"],
            filter: %{
              "where" => %{"key" => "EdgeResponseStatus", "operator" => "geq", "value" => 400}
            },
            cloudflare: %{
              last_complete: "2027-02-01T10:05:00Z",
              last_error: nil,
              error: nil,
              checked_at: "2027-02-01T10:05:30Z"
            }
          },
          extra
        )
      )

  def conf_example(dataset),
    do: "https://ket.example.com/logpush/v1/#{dataset}?header_Authorization=Bearer%20#{@token}"

  def body_example(dataset, conf),
    do: %{
      "name" => "ket-production-" <> dataset,
      "destination_conf" => conf,
      "dataset" => dataset,
      "enabled" => true,
      "output_options" => %{
        "output_type" => "ndjson",
        "field_names" => ["EventTimestampMs", "ScriptName", "Outcome", "Logs", "Exceptions"],
        "timestamp_format" => "unixnano",
        "sample_rate" => 1.0
      },
      "max_upload_bytes" => 100_000_000,
      "max_upload_interval_seconds" => 30
    }

  def curl_example,
    do: """
    curl -X POST "https://api.cloudflare.com/client/v4/accounts/$ACCOUNT_ID/logpush/jobs" \\
      -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" -H "Content-Type: application/json" \\
      -d '{...}'
    """

  # what to enter at Cloudflare for a job made by hand
  def paste(job, token),
    do: %{
      destination_conf: LogpushJobs.destination_conf(job.dataset, token),
      request_body: LogpushJobs.body(job, token),
      curl: LogpushJobs.curl(job, token)
    }

  @doc "The settings of an input as `LogpushJobs` takes them; a null `filter` clears it."
  def attrs(input, opts) do
    input
    |> Ket.Op.params()
    |> Map.take(Map.keys(settings()))
    |> Map.replace_lazy(:filter, &Jason.encode!/1)
    |> Map.merge(Ket.Op.nulls(opts, [:filter, :silence_after_s]))
  end

  @doc """
  The install through which an API job is changed: `{:ok, nil}` for one made by hand, an error when its connection is
  gone.
  """
  def connection(_actor, _target, %{mode: :paste}), do: {:ok, nil}

  def connection(actor, target, %{integration_id: id} = job) do
    case id && C.link(actor, target, id) do
      {:ok, i} ->
        {:ok, i}

      gone when gone == nil or elem(gone, 1).code == :not_found ->
        {:error,
         Error.new(
           :invalid_input,
           "The Cloudflare connection that made the job #{job.name} is gone, so Ket cannot change the job at " <>
             "Cloudflare. Delete it with ket_only, connect again (cloudflare.connect) and use " <>
             "cloudflare_logpush.adopt.",
           %{reason: "no_connection"}
         )}

      error ->
        error
    end
  end

  # `prepare/3` is skipped inside another transaction, where a call to Cloudflare cannot be taken back
  def alone,
    do:
      {:error,
       Error.new(
         :invalid_input,
         "This call changes the job at Cloudflare, which a transaction could not take back. Call it on its own, not " <>
           "in an atomic batch.",
         %{reason: "not_in_transaction"}
       )}

  def view(job), do: [job] |> LogpushJobs.views() |> hd()
end

defmodule Ket.Ops.CloudflareLogpush.Job do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "CloudflareLogpushJob",
    type: :object,
    description: "a Cloudflare Logpush job that delivers to Ket",
    properties:
      Map.merge(S.settings(), %{
        id: C.str("`cfj_` id"),
        env_id: C.str("the environment its data goes to"),
        dataset: C.str("the Logpush dataset"),
        scope: S.scope("whether it reads an account or a zone (domain)"),
        scope_id: C.nstr("that account's or zone's id; null when unknown (a job made by hand)"),
        scope_name: C.nstr("the zone's domain"),
        mode: %Schema{
          type: :string,
          enum: ["paste", "api"],
          description:
            "paste: made at Cloudflare by hand, and fields, filter, sample_rate and enabled are what Ket proposed; " <>
              "api: made or adopted by Ket, which keeps both sides the same"
        },
        integration_id: C.nstr("the Cloudflare connection it uses; null for one made by hand"),
        cloudflare_job_id: C.nstr("its id at Cloudflare, when Ket made or adopted it"),
        endpoint: C.str("Ket's address for the job, without the key"),
        key_id: C.str("its secret key, which works for this job only"),
        key_prefix: C.nstr("the first 12 characters of the key's token"),
        key_live: C.bool("false: the key is revoked or expired, so Cloudflare gets 401"),
        verified_at:
          C.nts(
            "the first request that arrived, Cloudflare's test file included; null = none yet"
          ),
        last_delivery_at: C.nts("the last stored delivery, up to a minute late"),
        last_error: C.nstr("why Ket last refused a delivery or left out some of its records"),
        last_error_at: C.nts("when that was"),
        delivery: %Schema{
          type: :object,
          description: "whether data arrives",
          properties: %{
            state: %Schema{
              type: :string,
              enum: C.delivery_states() -- ["export_removed"],
              description:
                "waiting: nothing arrived yet; silent: nothing for silence_after_s; failing: Cloudflare reports an " <>
                  "error, or the job is gone there"
            },
            reason: C.nstr("why; null when ok")
          }
        },
        cloudflare: %Schema{
          type: :object,
          description: "what Cloudflare last said of an api job, read every 5 minutes",
          properties: %{
            last_complete: C.nts("up to when its logs were delivered"),
            last_error: C.nts("its last failed delivery"),
            error: C.nstr("why that failed"),
            checked_at: C.nts("when Ket asked")
          }
        },
        counters: %Schema{
          type: :object,
          description: "totals since it was created, up to a minute late",
          properties: %{
            requests: C.int("requests received"),
            items: C.int("logs and edge rows stored"),
            bytes: C.int("bytes received, as sent"),
            rejected: C.int("records Ket could not read or the PII policy dropped"),
            deduped: C.int("repeated uploads recognised and not stored again"),
            sampled: C.int("requests left out by edge_mode errors"),
            limited: C.int("requests left out over `KET_LOGPUSH_EDGE_ROWS_PER_S`")
          }
        },
        created_by: C.nstr("the member who created it (`mem_...`)"),
        created_at: %Schema{type: :string, format: :"date-time", description: "creation time"},
        updated_at: %Schema{type: :string, format: :"date-time", description: "last change"}
      })
  })
end

defmodule Ket.Ops.CloudflareLogpush.Issued do
  @moduledoc false
  # the job with its new key, shown once
  require OpenApiSpex
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Job
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "CloudflareLogpushIssued",
    type: :object,
    description: "a job and, for one made by hand, what to enter at Cloudflare",
    properties: %{
      job: Job,
      destination_conf:
        C.nstr(
          "the job's destination with its key, shown once; null when Ket set it at Cloudflare itself"
        ),
      request_body: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description:
          "the body for Cloudflare's jobs API, with the key; null when Ket sent it itself"
      },
      curl:
        C.nstr(
          "a command that creates the job with your own Cloudflare token; null when Ket did it"
        )
    }
  })
end

defmodule Ket.Ops.CloudflareLogpush.List do
  @moduledoc "Op `cloudflare_logpush.list` (28 §12)."
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Job
  alias Ket.Ops.CloudflareLogpush.Schemas, as: S
  alias Ket.Ops.Page
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareLogpushListInput",
      type: :object,
      properties:
        Map.merge(Page.input(), %{
          env_id: C.env_id(),
          dataset: S.dataset("only this dataset"),
          integration:
            C.str(
              "a Cloudflare connection (id or name): only its jobs, and with them (first page) the unmanaged ones"
            )
        }),
      required: [:env_id],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareLogpushListOutput",
      type: :object,
      properties: %{
        jobs: %Schema{type: :array, items: Job, description: "the jobs, oldest first"},
        next: Page.next(),
        unmanaged: %Schema{
          type: :array,
          nullable: true,
          description:
            "jobs at Cloudflare that deliver to this Ket but are not in it, for cloudflare_logpush.adopt; null " <>
              "without integration",
          items: %Schema{
            type: :object,
            properties: %{
              cloudflare_job_id: C.str("the job's id at Cloudflare"),
              name: C.nstr("its name"),
              dataset: C.nstr("its dataset"),
              scope: S.scope("what it reads"),
              scope_id: C.str("the account or zone id"),
              scope_name: C.nstr("the zone's domain"),
              enabled: C.bool("whether it runs"),
              destination: C.str("where it delivers, without parameters"),
              supported: C.bool("Ket takes its dataset"),
              error: C.nstr("Cloudflare's last error of it")
            }
          }
        },
        unmanaged_truncated:
          C.bool(
            "the connection reaches more zones than the 50 that were read for unmanaged jobs"
          )
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_logpush.list",
    summary: "List Cloudflare Logpush jobs",
    description: """
    The Cloudflare Logpush jobs that deliver to this environment, oldest first, `limit` per page (pass `next` as
    `after`): dataset, account or zone, fields and filter, key, when the first request arrived (verified_at), the
    last delivery and error, and the totals of stored, unreadable, repeated and left out records. With integration it
    lists only that connection's jobs and asks Cloudflare for jobs that already deliver to this Ket without being
    in it (unmanaged), which cloudflare_logpush.adopt takes over.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cloudflare/logpush"},
    page_items: :jobs,
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: S.ids().env_id},
        output: %{
          jobs: [S.job_example()],
          next: nil,
          unmanaged: nil,
          unmanaged_truncated: false
        },
        note: "one job for worker logs"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, install} <- install(t, input.integration),
         o = [
           dataset: input.dataset,
           integration_id: install && install.id,
           limit: input.limit,
           after: input.after
         ],
         {:ok, {rows, next}} <- LogpushJobs.list(t.env_id, o),
         {:ok, unmanaged, more?} <- unmanaged(install, input) do
      {:ok,
       %{
         jobs: LogpushJobs.views(rows),
         next: next,
         unmanaged: unmanaged,
         unmanaged_truncated: more?
       }}
    end
  end

  defp install(_target, nil), do: {:ok, nil}
  defp install(target, ref), do: Ket.Cloudflare.install(target, ref)

  defp unmanaged(install, %{after: a}) when install == nil or a != nil, do: {:ok, nil, false}

  defp unmanaged(install, input) do
    with {:ok, rows, more?} <- LogpushJobs.unmanaged(install),
         do: {:ok, Enum.filter(rows, &(input.dataset in [nil, &1.dataset])), more?}
  end
end

defmodule Ket.Ops.CloudflareLogpush.Get do
  @moduledoc "Op `cloudflare_logpush.get` (28 §12)."
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Job
  alias Ket.Ops.CloudflareLogpush.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareLogpushGetInput",
      type: :object,
      properties: %{env_id: C.env_id(), id: S.job_id()},
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_logpush.get",
    summary: "Get a Cloudflare Logpush job",
    description: """
    One Logpush job: its settings, whether a request has arrived yet (verified_at), the last delivery and error, its
    totals and, for a job Ket made at Cloudflare, what Cloudflare last said of it. Never its key's token.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Job,
    http: {:get, "/api/v1/environments/:env_id/cloudflare/logpush/:id"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id},
        output: S.api_example(),
        note: "a job for a zone's errors, made through a connection"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    with {:ok, job} <- LogpushJobs.get(opts[:target].env_id, input.id), do: {:ok, S.view(job)}
  end
end

defmodule Ket.Ops.CloudflareLogpush.Create do
  @moduledoc "Op `cloudflare_logpush.create` (28 §12)."
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Issued
  alias Ket.Ops.CloudflareLogpush.Schemas, as: S
  alias Ket.Ops.Keys.Schemas, as: KeySchemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareLogpushCreateInput",
      type: :object,
      properties:
        Map.merge(S.settings(), %{
          env_id: C.env_id(),
          dataset: S.dataset("what Cloudflare sends"),
          scope:
            S.scope(
              "read an account or a zone, for a dataset Cloudflare has for both (default: zone)"
            ),
          scope_id: %OpenApiSpex.Schema{
            type: :string,
            maxLength: 255,
            description:
              "the account id, or the zone's id (with integration also its domain); an account may be left out when " <>
                "the connection has one"
          },
          integration:
            C.str(
              "a Cloudflare connection (id or name) that creates the job at Cloudflare; needs integrations:admin " <>
                "where it lives. Without it you create the job from the answer"
            )
        }),
      required: [:env_id, :dataset],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_logpush.create",
    summary: "Create a Cloudflare Logpush job",
    description: """
    Prepares this environment to receive a Logpush dataset of Cloudflare (Workers, Enterprise zones): worker logs
    and exceptions, HTTP requests, firewall events, audit logs and others become logs, edge requests and chart
    annotations. The job gets a secret key that works for it only. With integration Ket creates the job at
    Cloudflare, which first uploads a test file to Ket, so KET_PUBLIC_URL must be reachable. Without it the answer
    has destination_conf, the request body and a curl command to create it yourself; the key in them is shown once.
    http_requests starts with a filter that leaves cache hits at Cloudflare; filter null sends everything. Needs
    keys:write too.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Issued,
    http: {:post, "/api/v1/environments/:env_id/cloudflare/logpush"},
    risk: :write,
    toolset: :integrations,
    # the key must never reach a model's context
    exposure: [:rest],
    secret_output: true,
    undo: {:inverse, "cloudflare_logpush.delete"},
    examples: [
      %{
        input: %{env_id: S.ids().env_id, dataset: "workers_trace_events"},
        output: %{
          job: S.new_job_example(%{scope_id: nil}),
          destination_conf: S.conf_example("workers_trace_events"),
          request_body:
            S.body_example("workers_trace_events", S.conf_example("workers_trace_events")),
          curl: S.curl_example()
        },
        note: "worker logs, with the job created by hand"
      },
      %{
        input: %{
          env_id: S.ids().env_id,
          dataset: "http_requests",
          integration: "cloudflare",
          scope_id: "example.com"
        },
        output: %{
          job:
            S.new_job_example()
            |> Map.merge(Map.take(S.api_example(), ~w(name dataset scope scope_id scope_name
            mode integration_id cloudflare_job_id endpoint fields filter)a)),
          destination_conf: nil,
          request_body: nil,
          curl: nil
        },
        note: "a zone's requests, with the job created by Ket"
      }
    ]

  # Cloudflare is called before (outside) the Op's transaction: it tests the destination with the new key
  @impl true
  def prepare(_actor, %{integration: nil}, opts), do: {:ok, opts}

  def prepare(actor, input, opts) do
    t = opts[:target]

    with :ok <- C.may_mint(actor, t),
         {:ok, install} <- C.link(actor, t, input.integration),
         {:ok, job, _token, req} <-
           LogpushJobs.create_remote(t, install, attrs(actor, input, opts)),
         do: {:ok, Keyword.put(opts, :logpush_made, {job, req})}
  end

  @impl true
  def run(actor, %{integration: nil} = input, opts) do
    t = opts[:target]

    with :ok <- C.may_mint(actor, t),
         {:ok, job, token} <- LogpushJobs.create(t, attrs(actor, input, opts)) do
      {:ok, Map.put(S.paste(job, token), :job, S.view(job)),
       %{created: [nil, "#{job.id} #{job.name}"]}}
    end
  end

  def run(_actor, _input, opts) do
    case opts[:logpush_made] do
      nil ->
        S.alone()

      {job, req} ->
        {:ok, %{job: S.view(job), destination_conf: nil, request_body: nil, curl: nil},
         %{
           created: [nil, "#{job.id} #{job.name}"],
           cloudflare_job_id: [nil, job.cloudflare_job_id],
           cloudflare_request_id: [nil, req]
         }}
    end
  end

  defp attrs(actor, input, opts) do
    input
    |> S.attrs(opts)
    |> Map.merge(%{
      dataset: input.dataset,
      scope: input.scope && String.to_existing_atom(input.scope),
      scope_id: input.scope_id,
      created_by: KeySchemas.creator_member(actor)
    })
  end
end

defmodule Ket.Ops.CloudflareLogpush.Update do
  @moduledoc "Op `cloudflare_logpush.update` (28 §12)."
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Job
  alias Ket.Ops.CloudflareLogpush.Schemas, as: S

  # what Cloudflare knows of a job; the rest is Ket's
  @remote [:name, :fields, :filter, :sample_rate, :enabled]

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareLogpushUpdateInput",
      type: :object,
      properties: Map.merge(S.settings(), %{env_id: C.env_id(), id: S.job_id()}),
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_logpush.update",
    summary: "Update a Cloudflare Logpush job",
    description: """
    Changes a Logpush job. edge_mode and annotate say what Ket does with its records and apply on every node within
    seconds. name, fields, filter, sample_rate and enabled belong to the job at Cloudflare: Ket changes them there
    first when it made or adopted the job, and nothing changes when Cloudflare refuses. For a job made by hand they
    are only noted in Ket: change them at Cloudflare too (cloudflare_logpush.guide shows the body). The dataset and
    the account or zone are fixed: create another job instead.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Job,
    http: {:patch, "/api/v1/environments/:env_id/cloudflare/logpush/:id"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id, edge_mode: "all", sample_rate: 0.1},
        output: S.api_example(%{edge_mode: "all", sample_rate: 0.1}),
        note: "a tenth of all requests instead of errors only"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    t = opts[:target]
    attrs = S.attrs(input, opts)

    with {:ok, job} <- LogpushJobs.get(t.env_id, input.id),
         true <- remote?(job, attrs) || {:ok, opts},
         {:ok, install} <- S.connection(actor, t, job),
         {:ok, req} <- LogpushJobs.update_remote(job, install, attrs),
         do: {:ok, Keyword.put(opts, :logpush_changed, {:ok, req})}
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    attrs = S.attrs(input, opts)

    with {:ok, job} <- LogpushJobs.get(t.env_id, input.id),
         :ok <- C.may_change(actor, t, job),
         {:ok, req} <-
           if(remote?(job, attrs), do: opts[:logpush_changed] || S.alone(), else: {:ok, nil}),
         {:ok, job, changes} <- LogpushJobs.update(job, attrs) do
      {:ok, S.view(job),
       if(req, do: Map.put(changes, :cloudflare_request_id, [nil, req]), else: changes)}
    end
  end

  defp remote?(job, attrs), do: job.mode == :api and Map.take(attrs, @remote) != %{}
end

defmodule Ket.Ops.CloudflareLogpush.Adopt do
  @moduledoc "Op `cloudflare_logpush.adopt` (28 §12)."
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Job
  alias Ket.Ops.CloudflareLogpush.Schemas, as: S
  alias Ket.Ops.Keys.Schemas, as: KeySchemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareLogpushAdoptInput",
      type: :object,
      properties: %{
        env_id: C.env_id(),
        integration:
          C.str(
            "the Cloudflare connection (id or name) that reaches the job; needs integrations:admin there"
          ),
        scope: S.scope("whether the job reads an account or a zone"),
        scope_id: %OpenApiSpex.Schema{
          type: :string,
          maxLength: 255,
          description: "the account id, or the zone's id or domain"
        },
        cloudflare_job_id: %OpenApiSpex.Schema{
          type: :string,
          pattern: "^[0-9]{1,20}$",
          description: "the job's id at Cloudflare"
        },
        edge_mode: S.edge_mode("default errors"),
        annotate: S.annotate("default workers, waf, dns, cache")
      },
      required: [:env_id, :integration, :scope, :scope_id, :cloudflare_job_id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_logpush.adopt",
    summary: "Adopt a Cloudflare Logpush job",
    description: """
    Takes over a Logpush job that already delivers to this Ket but is not in it, e.g. after a restore or one made by
    a script: cloudflare_logpush.list with integration shows them (unmanaged). Ket reads the job's dataset, fields,
    filter and state, then replaces the key in its destination with a new one of its own; the job goes on where it
    was. Refused for a job that delivers to another host, sends another format than ndjson, or is in Ket already.
    Needs keys:write too.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Job,
    http: {:post, "/api/v1/environments/:env_id/cloudflare/logpush/adopt"},
    risk: :write,
    toolset: :integrations,
    confirm: :production,
    examples: [
      %{
        input: %{
          env_id: S.ids().env_id,
          integration: "cloudflare",
          scope: "zone",
          scope_id: "example.com",
          cloudflare_job_id: "146"
        },
        output: S.api_example(),
        note: "a job a script had made for example.com"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    t = opts[:target]

    attrs = %{
      scope: String.to_existing_atom(input.scope),
      scope_id: input.scope_id,
      cloudflare_job_id: input.cloudflare_job_id,
      edge_mode: input.edge_mode,
      annotate: input.annotate,
      created_by: KeySchemas.creator_member(actor)
    }

    with :ok <- C.may_mint(actor, t),
         {:ok, install} <- C.link(actor, t, input.integration),
         {:ok, job, req} <- LogpushJobs.adopt(t, install, attrs),
         do: {:ok, Keyword.put(opts, :logpush_made, {job, req})}
  end

  @impl true
  def run(_actor, _input, opts) do
    case opts[:logpush_made] do
      nil ->
        S.alone()

      {job, req} ->
        {:ok, S.view(job),
         %{
           created: [nil, "#{job.id} #{job.name}"],
           cloudflare_job_id: [nil, job.cloudflare_job_id],
           cloudflare_request_id: [nil, req]
         }}
    end
  end
end

defmodule Ket.Ops.CloudflareLogpush.RotateKey do
  @moduledoc "Op `cloudflare_logpush.rotate_key` (28 §17)."
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Issued
  alias Ket.Ops.CloudflareLogpush.Schemas, as: S
  alias Ket.Ops.Keys.Schemas, as: KeySchemas

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareLogpushRotateKeyInput",
      type: :object,
      properties: %{
        env_id: C.env_id(),
        id: S.job_id(),
        grace_s: %OpenApiSpex.Schema{
          type: :integer,
          minimum: 0,
          maximum: 2_592_000,
          description:
            "how long the old key keeps working (default 86400 = 1 day, at most 30 days); 0 = it stops now"
        }
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_logpush.rotate_key",
    summary: "Rotate the key of a Cloudflare Logpush job",
    description: """
    Issues a new key for the job; the old one works for grace_s more seconds (default one day), so nothing is lost.
    For a job Ket made or adopted the new key is set at Cloudflare at once, and nothing changes when Cloudflare
    refuses. For a job made by hand the answer has the new destination_conf, shown once: set it on the job at
    Cloudflare before the grace ends. Needs keys:write too.
    """,
    permission: "integrations:write",
    scope: :environment,
    input: Input,
    output: Issued,
    http: {:post, "/api/v1/environments/:env_id/cloudflare/logpush/:id/rotate-key"},
    risk: :write,
    toolset: :integrations,
    exposure: [:rest],
    secret_output: true,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id},
        output: %{
          job: S.api_example(%{key_id: "key_01h455vb4pex5vsknk084sn02s"}),
          destination_conf: nil,
          request_body: nil,
          curl: nil
        },
        note: "Ket set the new key at Cloudflare"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    t = opts[:target]

    with :ok <- C.may_mint(actor, t),
         {:ok, job} <- LogpushJobs.get(t.env_id, input.id),
         {:ok, install} when install != nil <- S.connection(actor, t, job),
         {:ok, new, req} <-
           LogpushJobs.rotate_remote(
             job,
             install,
             t,
             grace(input),
             KeySchemas.creator_member(actor)
           ) do
      {:ok, Keyword.put(opts, :logpush_rotated, {job, new, req})}
    else
      {:ok, nil} -> {:ok, opts}
      error -> error
    end
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    case opts[:logpush_rotated] do
      {old, new, req} ->
        {:ok, %{job: S.view(new), destination_conf: nil, request_body: nil, curl: nil},
         %{key_id: [old.key_id, new.key_id], cloudflare_request_id: [nil, req]}}

      nil ->
        with :ok <- C.may_mint(actor, t),
             {:ok, job} <- LogpushJobs.get(t.env_id, input.id),
             true <- job.mode == :paste || S.alone(),
             {:ok, new, token} <-
               LogpushJobs.rotate_key(job, t, grace(input), KeySchemas.creator_member(actor)) do
          {:ok, new |> S.paste(token) |> Map.put(:job, S.view(new)),
           %{key_id: [job.key_id, new.key_id]}}
        end
    end
  end

  defp grace(input), do: input.grace_s || 86_400
end

defmodule Ket.Ops.CloudflareLogpush.Delete do
  @moduledoc "Op `cloudflare_logpush.delete` (28 §12)."
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Job
  alias Ket.Ops.CloudflareLogpush.Schemas, as: S

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareLogpushDeleteInput",
      type: :object,
      properties: %{
        env_id: C.env_id(),
        id: S.job_id(),
        ket_only:
          C.bool(
            "leave the job at Cloudflare, whose deliveries then fail with 401 (default false); for a connection " <>
              "that is gone"
          )
      },
      required: [:env_id, :id],
      additionalProperties: false
    })
  end

  use Ket.Op,
    name: "cloudflare_logpush.delete",
    summary: "Delete a Cloudflare Logpush job",
    description: """
    Deletes the job at Cloudflare when Ket made or adopted it, then in Ket, and revokes its key at once, an old key
    still in its grace included. When Cloudflare refuses, nothing is deleted; ket_only leaves Cloudflare out. A job
    made by hand stays at Cloudflare: delete it there too, or its deliveries fail with 401. The logs, edge requests
    and annotations already stored stay.
    """,
    permission: "integrations:delete",
    scope: :environment,
    input: Input,
    output: Job,
    http: {:delete, "/api/v1/environments/:env_id/cloudflare/logpush/:id"},
    risk: :destructive,
    toolset: :integrations,
    confirm: :destructive,
    undo: :irreversible,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, id: S.ids().id},
        output: S.api_example(%{key_live: false}),
        note: "stop taking a zone's requests"
      }
    ]

  @impl true
  def prepare(actor, input, opts) do
    t = opts[:target]

    with {:ok, job} <- LogpushJobs.get(t.env_id, input.id),
         true <- remote?(job, input) || {:ok, opts},
         {:ok, install} <- S.connection(actor, t, job),
         {:ok, req} <- LogpushJobs.delete_remote(job, install),
         do: {:ok, Keyword.put(opts, :logpush_deleted, {:ok, req})}
  end

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]

    with {:ok, job} <- LogpushJobs.get(t.env_id, input.id),
         :ok <- C.may_change(actor, t, job),
         {:ok, req} <-
           if(remote?(job, input), do: opts[:logpush_deleted] || S.alone(), else: {:ok, nil}),
         :ok <- LogpushJobs.delete(job, t) do
      {:ok, S.view(job),
       Map.merge(
         %{deleted: [job.id, nil]},
         if(req, do: %{cloudflare_request_id: [nil, req]}, else: %{})
       )}
    end
  end

  defp remote?(job, input),
    do: job.mode == :api and job.cloudflare_job_id != nil and input.ket_only != true
end

defmodule Ket.Ops.CloudflareLogpush.Guide do
  @moduledoc "Op `cloudflare_logpush.guide` (28 §10.4)."
  alias Ket.Cloudflare.LogpushJobs
  alias Ket.Ops.Cloudflare.Schemas, as: C
  alias Ket.Ops.CloudflareLogpush.Schemas, as: S
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "CloudflareLogpushGuideInput",
      type: :object,
      properties: %{
        env_id: C.env_id(),
        dataset: S.dataset("the dataset to set up; needed without id"),
        id: C.str("a job of the environment (`cfj_...`) instead of a dataset"),
        scope: S.scope("account or zone, for a dataset Cloudflare has for both"),
        scope_id: %Schema{
          type: :string,
          maxLength: 255,
          description: "the account or zone id to fill in"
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
      title: "CloudflareLogpushGuideOutput",
      type: :object,
      properties: %{
        id: C.nstr("the job shown (`cfj_...`); null = the values a new job would get"),
        dataset: C.str("the dataset"),
        scopes: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "where Cloudflare has the dataset: account, zone or both"
        },
        scope: S.scope("the one shown"),
        destination_conf:
          C.str(
            "the job's destination; `ket_sk_...` stands for the key, which create and rotate_key show once"
          ),
        job: %Schema{
          type: :object,
          additionalProperties: true,
          description: "the body for Cloudflare's jobs API"
        },
        curl: C.str("a command that creates the job with your own Cloudflare token"),
        fields: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "every field of the dataset Ket takes"
        },
        required_fields: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "the fields Ket needs"
        },
        dashboard_url: C.str("Cloudflare's Logpush page"),
        token_url:
          C.str(
            "Cloudflare's API token page with Ket's permissions filled in, for cloudflare.connect"
          ),
        docs_url: C.str("Cloudflare's guide to HTTP destinations"),
        notes: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "what is wrong or still to do"
        }
      }
    })
  end

  use Ket.Op,
    name: "cloudflare_logpush.guide",
    summary: "Get the Cloudflare Logpush setup guide",
    description: """
    What to enter at Cloudflare for a Logpush job of a dataset, or for an existing job: destination_conf, the body
    of Cloudflare's jobs API with the fields Ket reads and the filter, the same as a curl command, the page in
    Cloudflare's dashboard, and every field the dataset has. The key is a placeholder: only create and rotate_key
    show it. notes says what would stop the data, such as a public URL Cloudflare cannot reach. Creates nothing.
    """,
    permission: "integrations:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/cloudflare/logpush/guide"},
    risk: :read,
    toolset: :integrations,
    examples: [
      %{
        input: %{env_id: S.ids().env_id, dataset: "workers_trace_events"},
        output: %{
          id: nil,
          dataset: "workers_trace_events",
          scopes: ["account"],
          scope: "account",
          destination_conf:
            "https://ket.example.com/logpush/v1/workers_trace_events?header_Authorization=Bearer%20ket_sk_...",
          job:
            S.body_example(
              "workers_trace_events",
              "https://ket.example.com/logpush/v1/workers_trace_events?header_Authorization=Bearer%20ket_sk_..."
            ),
          curl: S.curl_example(),
          fields: ["CPUTimeMs", "EventTimestampMs", "Logs", "Outcome", "ScriptName"],
          required_fields: ["EventTimestampMs", "ScriptName"],
          dashboard_url: "https://dash.cloudflare.com/?to=/:account/logs",
          token_url: "https://dash.cloudflare.com/profile/api-tokens?name=Ket",
          docs_url:
            "https://developers.cloudflare.com/logs/logpush/logpush-job/enable-destinations/http/",
          notes: [
            "Create the job in Ket first (cloudflare_logpush.create): it issues the key and returns destination_conf with it once."
          ]
        },
        note: "worker logs, before the job exists"
      }
    ]

  @impl true
  def run(_actor, input, opts) do
    t = opts[:target]

    with {:ok, job} <- job(t, input),
         {:ok, dataset} <- LogpushJobs.dataset(if(job, do: job.dataset, else: input.dataset)) do
      scope = input.scope && String.to_existing_atom(input.scope)

      LogpushJobs.guide(t, dataset, job, %{
        scope: if(job, do: job.scope, else: scope),
        scope_id: input.scope_id
      })
    end
  end

  defp job(t, %{id: id}) when is_binary(id), do: LogpushJobs.get(t.env_id, id)
  defp job(_t, %{dataset: d}) when is_binary(d), do: {:ok, nil}

  defp job(_t, _input),
    do:
      {:error,
       Ket.Error.new(
         :invalid_input,
         "Name what to set up: a dataset for a new job, or the id of an existing one.",
         %{reason: "dataset_or_id"}
       )}
end
