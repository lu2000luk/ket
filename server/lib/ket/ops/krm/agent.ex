defmodule Ket.Ops.Krm.Agent do
  @moduledoc false
  # shared parts of the agent API Ops (26 §9.3): only a `ket_krm_` token reaches them, through `KetWeb.Krm`, which
  # passes the authenticated token as `opts[:krm]`
  alias Ket.Ops.Krm.Schemas
  alias OpenApiSpex.Schema

  @doc false
  def auth(%Ket.Actor{kind: :krm}, opts) do
    env_id = opts[:target].env_id

    case opts[:krm] do
      %{env_id: ^env_id} = auth -> {:ok, auth}
      _ -> denied()
    end
  end

  def auth(_actor, _opts), do: denied()

  defp denied,
    do: {:error, Ket.Error.new(:forbidden, "the KRM agent API takes a ket_krm_ token on /krm/v1")}

  @doc false
  # `sha256` is the stored version's, whose secrets are still references
  def config(v), do: %{id: v.id, version: v.version, sha256: v.sha256, config: v.config}

  @doc false
  def config_schema,
    do: %Schema{
      type: :object,
      nullable: true,
      properties: %{
        id: %Schema{
          type: :string,
          description: "opaque version id (starts with `krv_`); send it back as `have`"
        },
        version: %Schema{type: :integer},
        sha256: %Schema{type: :string},
        config: Schemas.json("the resolved monitor config")
      }
    }

  @doc false
  def config_example,
    do: %{
      id: Schemas.ids().version_id,
      version: 3,
      sha256: String.duplicate("ab", 32),
      config: %{"flush_interval" => "10s", "lock" => "none"}
    }

  @doc false
  def strings(input),
    do:
      input
      |> Ket.Op.params()
      |> Map.drop([:env_id])
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
end

defmodule Ket.Ops.Krm.Hello do
  @moduledoc "Op `krm.hello` (26 §9.3)."
  alias Ket.Ops.Krm.{Agent, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmHelloInput", %{
        name: %Schema{
          type: :string,
          description: "the monitor name (needed with an enrollment key)"
        },
        agent_version: %Schema{type: :string},
        protocol_min: %Schema{type: :integer},
        protocol_max: %Schema{type: :integer},
        os: %Schema{type: :string},
        arch: %Schema{type: :string},
        hostname: %Schema{type: :string},
        machine_id_hash: %Schema{type: :string},
        boot_id: %Schema{type: :string},
        available: %Schema{type: :array, items: %Schema{type: :string}},
        overrides: Schemas.json("the krm.toml [overrides]"),
        runtimes: %Schema{type: :array, items: %Schema{type: :object}},
        runtimes_total: %Schema{
          type: :integer,
          minimum: 0,
          description: "how many runtimes were found; runtimes may be cut"
        },
        sent_at_ms: %Schema{
          type: :integer,
          description: "the agent clock (Unix ms) when it sent the hello"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Agent

    OpenApiSpex.schema(%{
      title: "KrmHelloOutput",
      type: :object,
      properties: %{
        monitor_id: %Schema{type: :string},
        name: %Schema{type: :string},
        protocol: %Schema{type: :integer},
        server_time_ms: %Schema{type: :integer},
        clock_skew_ms: %Schema{type: :integer, nullable: true},
        latest_agent_version: %Schema{type: :string},
        update_available: %Schema{type: :boolean},
        token: %Schema{
          type: :string,
          nullable: true,
          description: "after an enrollment: the monitor's token, once"
        },
        config: Agent.config_schema(),
        poll_wait_s: %Schema{type: :integer},
        status_interval_s: %Schema{type: :integer}
      }
    })
  end

  use Ket.Op,
    name: "krm.hello",
    summary: "KRM agent hello",
    description: """
    The KRM agent's first call (POST /krm/v1/hello with its ket_krm_ token; not for members or models): agent
    version, protocol range (426 when this Ket speaks none of it), OS, arch, hostname, machine id hash, boot id,
    available collectors, krm.toml overrides, detected runtimes. Answers the monitor, its config version, server
    time (clock skew), protocol and the latest agent version. With an enrollment key and a matching name it creates
    (or adopts a pending) monitor and returns that monitor's own token once.
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm/agent/hello"},
    risk: :write,
    toolset: :monitors,
    exposure: [:rest],
    secret_output: true,
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          agent_version: "1.4.0",
          protocol_min: 1,
          protocol_max: 1,
          os: "linux",
          arch: "x86_64",
          hostname: "web-1.internal",
          machine_id_hash: "5f1c…",
          available: ["cpu", "memory", "disk", "network"],
          sent_at_ms: 1_796_464_800_000
        },
        output: %{
          monitor_id: Schemas.ids().monitor_id,
          name: "web-1",
          protocol: 1,
          server_time_ms: 1_796_464_800_012,
          clock_skew_ms: 12,
          latest_agent_version: "1.4.0",
          update_available: false,
          token: nil,
          config: Agent.config_example(),
          poll_wait_s: 55,
          status_interval_s: 60
        },
        note: "a monitor token's hello"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, auth} <- Agent.auth(actor, opts),
         {:ok, h} <- Ket.Krm.hello(auth, Agent.strings(input)) do
      out = %{
        monitor_id: h.monitor.id,
        name: h.monitor.name,
        protocol: h.protocol,
        server_time_ms: h.server_time_ms,
        clock_skew_ms: h.clock_skew_ms,
        latest_agent_version: h.latest_agent_version,
        update_available: Ket.Krm.update_available?(h.monitor.agent_version),
        token: h.token,
        config: Agent.config(h.version),
        poll_wait_s: 55,
        status_interval_s: 60
      }

      {:ok, out, %{monitor: [nil, h.monitor.id], agent_version: [nil, h.monitor.agent_version]}}
    end
  end
end

defmodule Ket.Ops.Krm.ConfigPoll do
  @moduledoc "Op `krm.config_poll` (26 §9.3)."
  alias Ket.Ops.Krm.{Agent, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmConfigPollInput", %{
        have: %Schema{
          type: :string,
          description: "the config id the agent runs, as last answered"
        },
        wait: %Schema{
          type: :integer,
          minimum: 0,
          maximum: 120,
          description: "seconds to wait for a change (default 55)"
        }
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Agent

    OpenApiSpex.schema(%{
      title: "KrmConfigPollOutput",
      type: :object,
      properties: %{
        changed: %Schema{
          type: :boolean,
          description: "false: still `have` after the wait (HTTP 304)"
        },
        config: Agent.config_schema()
      }
    })
  end

  use Ket.Op,
    name: "krm.config_poll",
    summary: "KRM agent config long poll",
    description: """
    The KRM agent's config long poll (GET /krm/v1/config?have=<krv>&wait=55 with its ket_krm_ token; not for
    members or models): answers the monitor's current config version at once when it differs from have, else
    waits up to wait seconds for a change pushed on any Ket node (about a second after it is saved) and answers
    changed: false (304) when none came. Vault references (vault:<secret name>) in the config are answered resolved,
    and a changed secret counts as a change. Counts as contact for the online state.
    """,
    permission: "monitors:read",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:get, "/api/v1/environments/:env_id/krm/agent/config"},
    risk: :read,
    toolset: :monitors,
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, have: "krv_01h455vb4pex5vsknk084sn03r", wait: 55},
        output: %{changed: true, config: Agent.config_example()},
        note: "a new version"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, auth} <- Agent.auth(actor, opts),
         {:ok, res} <- Ket.Krm.config_poll(auth, input.have, (input.wait || 55) * 1000) do
      case res do
        :unchanged -> {:ok, %{changed: false, config: nil}}
        v -> {:ok, %{changed: true, config: Agent.config(v)}}
      end
    end
  end
end

defmodule Ket.Ops.Krm.ConfigAck do
  @moduledoc "Op `krm.config_ack` (26 §9.3)."
  alias Ket.Ops.Krm.{Agent, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input(
        "KrmConfigAckInput",
        %{
          version: %Schema{
            description: "the config id (or the version number) the agent applied or rejected"
          },
          ok: %Schema{type: :boolean},
          error: %Schema{
            type: :string,
            maxLength: 2000,
            description: "why it rejected the version"
          },
          overrides:
            Schemas.json("the overrides report: applied keys and ignored ones with the reason")
        },
        [:version]
      )
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmConfigAckOutput",
      type: :object,
      properties: %{
        applied_version: %Schema{type: :integer, nullable: true},
        state: %Schema{type: :string}
      }
    })
  end

  use Ket.Op,
    name: "krm.config_ack",
    summary: "KRM agent config ack",
    description: """
    The KRM agent reports a config version it applied (ok: true) or rejected (ok: false with error; it keeps the
    last good version and the monitor turns degraded), with its overrides report (POST /krm/v1/config/ack with its
    ket_krm_ token; not for members or models).
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm/agent/config/ack"},
    risk: :write,
    toolset: :monitors,
    exposure: [:rest],
    examples: [
      %{
        input: %{env_id: Schemas.ids().env_id, version: Schemas.ids().version_id, ok: true},
        output: %{applied_version: 3, state: "online"},
        note: "applied"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, auth} <- Agent.auth(actor, opts),
         {:ok, m} <- Ket.Krm.config_ack(auth, Agent.strings(input)) do
      {:ok, %{applied_version: m.applied_version, state: m.state},
       %{applied_version: [nil, m.applied_version], config_error: [nil, m.config_error]}}
    end
  end
end

defmodule Ket.Ops.Krm.StatusReport do
  @moduledoc "Op `krm.status_report` (26 §9.3, §9.4)."
  alias Ket.Ops.Krm.{Agent, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmStatusReportInput", %{
        collectors:
          Schemas.json(
            "name → {state: ok | slow | unavailable | permission_denied | error, reason, message, grant}"
          ),
        buffer:
          Schemas.json(
            "bytes, oldest_age_s, dropped_batches, dropped_points (totals since start)"
          ),
        inventory: Schemas.json("CPUs, mounts, interfaces, containers, GPUs, checks (≤ 256 KiB)"),
        runtimes: %Schema{type: :array, items: %Schema{type: :object}},
        runtimes_total: %Schema{
          type: :integer,
          minimum: 0,
          description: "how many runtimes were found; runtimes may be cut"
        },
        clock_skew_ms: %Schema{type: :integer},
        last_seq: %Schema{type: :integer},
        transport: Schemas.json("mode, state, last_error, last_success (shown on the monitor)")
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmStatusReportOutput",
      type: :object,
      properties: %{state: %Schema{type: :string}}
    })
  end

  use Ket.Op,
    name: "krm.status_report",
    summary: "KRM agent status report",
    description: """
    The KRM agent's status (POST /krm/v1/status every 60 s and on change, with its ket_krm_ token; not for members
    or models): collector states, buffer stats, inventory and detected runtimes. Collector errors, growing drops
    or clock skew over 30 s turn the monitor degraded; a clean report turns it online. Not audited.
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm/agent/status"},
    risk: :write,
    toolset: :monitors,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          collectors: %{"cpu" => %{"state" => "ok"}},
          buffer: %{"bytes" => 0, "dropped_batches" => 0, "dropped_points" => 0},
          last_seq: 1842
        },
        output: %{state: "online"},
        note: "all fine"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    with {:ok, auth} <- Agent.auth(actor, opts),
         {:ok, m} <- Ket.Krm.status_report(auth, Agent.strings(input)),
         do: {:ok, %{state: m.state}, :unchanged}
  end
end

defmodule Ket.Ops.Krm.Ingest do
  @moduledoc "Op `krm.ingest` (26 §8.2, §12.4)."
  alias Ket.Krm.Ingest, as: Batches
  alias Ket.Ops.Krm.{Agent, Schemas}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex
    alias Ket.Ops.Krm.Schemas

    OpenApiSpex.schema(
      Schemas.input("KrmIngestInput", %{
        batch_id: %Schema{
          type: :string,
          description: "16 bytes: base64, hex or a UUID (dedupe key)"
        },
        seq: %Schema{type: :integer},
        sent_at_ms: %Schema{type: :integer},
        config_version: %Schema{type: :string},
        defs: %Schema{
          type: :array,
          items: Schemas.json("ref, name, kind (gauge | counter | histogram), unit, labels, hash")
        },
        points: %Schema{
          type: :array,
          items: Schemas.json("ref, ts_ms, value; min, max, count, p95 for an aggregated point")
        },
        logs: %Schema{type: :array, items: Schemas.json("OTLP ResourceLogs (JSON)")},
        otlp: %Schema{
          type: :array,
          items:
            Schemas.json(
              "an OTLP export request the agent forwards: signal (metrics | logs | traces), body (base64 protobuf)"
            )
        },
        stats: Schemas.json("the agent's buffer and collection counters"),
        part: %Schema{type: :integer},
        parts: %Schema{type: :integer}
      })
    )
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "KrmIngestOutput",
      type: :object,
      properties: %{
        accepted: %Schema{type: :integer, description: "points stored"},
        duplicate: %Schema{type: :boolean, description: "the batch was already accepted"},
        config_version: %Schema{
          type: :string,
          nullable: true,
          description: "the monitor's current `krv_`"
        },
        series_refused: %Schema{
          type: :integer,
          description: "series over max_series or max_series_per_env"
        },
        logs: %Schema{type: :integer, description: "ResourceLogs passed to otel_logs"}
      }
    })
  end

  use Ket.Op,
    name: "krm.ingest",
    summary: "KRM agent batch ingest",
    description: """
    The KRM agent's metric batch (POST /krm/v1/ingest with its ket_krm_ token and scope ingest; not for members or
    models): a krm.v1 Batch as application/x-krm-batch+protobuf or as JSON (proto JSON mapping), zstd or gzip
    Content-Encoding, ≤ 8 MiB decoded and ≤ 50 000 points. A batch_id already accepted in the last 15 minutes
    answers duplicate: true; new series past max_series (per monitor) or max_series_per_env are refused and
    counted. Over 10 batches/s per monitor is 429, ingest backpressure 503 with Retry-After. Points land in
    krm_samples (rolled up to 1 m, 1 h and 1 d), logs in otel_logs with source krm (scope logs), and
    otlp (what apps sent to the agent's local receiver) where the OTLP receiver puts it. Not audited.
    """,
    permission: "monitors:write",
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/krm/agent/ingest"},
    risk: :read,
    toolset: :monitors,
    exposure: [:rest],
    examples: [
      %{
        input: %{
          env_id: Schemas.ids().env_id,
          batch_id: "0f6f2c2e-7d41-4c55-9a0b-3d7c1b2a9e10",
          seq: 42,
          defs: [
            %{
              ref: 1,
              name: "container.cpu.utilization",
              kind: "gauge",
              unit: "1",
              labels: %{"cpu" => "total"}
            }
          ],
          points: [%{ref: 1, ts_ms: 1_796_464_800_000, value: 0.42}]
        },
        output: %{
          accepted: 1,
          duplicate: false,
          config_version: "krv_01h455vb4pex5vsknk084sn03r",
          series_refused: 0,
          logs: 0
        },
        note: "one point"
      }
    ]

  @impl true
  # `KetWeb.Krm` decodes the body (protobuf or JSON) into `opts[:batch]`; a JSON input is decoded here
  def run(actor, input, opts) do
    with {:ok, auth} <- Agent.auth(actor, opts),
         {:ok, batch} <- batch(input, opts),
         do: Batches.ingest(auth, batch)
  end

  defp batch(input, opts) do
    case opts[:batch] do
      %{} = b -> {:ok, b}
      nil -> Batches.decode(Jason.encode!(Agent.strings(input)), "application/json", nil)
    end
  end
end
