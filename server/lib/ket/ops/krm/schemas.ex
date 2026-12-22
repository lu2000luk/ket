defmodule Ket.Ops.Krm.Schemas do
  @moduledoc false
  # shared fields, views and examples of the KRM Ops (26 §13, #551)
  alias OpenApiSpex.Schema

  @ids %{
    org_id: "org_01h455vb4pex5vsknk084sn02q",
    env_id: "env_01h455vb4pex5vsknk084sn02q",
    monitor_id: "krm_01h455vb4pex5vsknk084sn02q",
    profile_id: "krp_01h455vb4pex5vsknk084sn02q",
    version_id: "krv_01h455vb4pex5vsknk084sn02q",
    key_id: "key_01h455vb4pex5vsknk084sn02q"
  }

  def ids, do: @ids

  def env, do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}

  @doc false
  # an env-scoped Op input: `env_id` plus `props`, unknown fields rejected
  def input(title, props, required \\ []),
    do: %{
      title: title,
      type: :object,
      properties: Map.merge(env(), props),
      required: [:env_id | required],
      additionalProperties: false
    }

  @doc false
  def output(title, props), do: %{title: title, type: :object, properties: props}

  @doc false
  # a monitor addressed in the path (`:monitor`)
  def in_monitor(title, props \\ %{}, required \\ []),
    do: input(title, Map.put(props, :monitor, monitor_ref()), [:monitor | required])

  def monitor_ref,
    do: %Schema{type: :string, description: "the monitor: `krm_` id or name"}

  def profile_ref,
    do: %Schema{type: :string, description: "the profile: `krp_` id or name"}

  def version_ref,
    do: %Schema{type: :string, description: "a config version: `krv_` id or its number"}

  @doc false
  def json(desc), do: %Schema{type: :object, description: desc}

  @doc false
  def any(desc), do: %Schema{description: desc}

  @doc false
  def lock,
    do:
      any(
        ~s(which keys ignore the agent's krm.toml [overrides]: "none", "all" or a list of dotted key paths ) <>
          "(a path locks every key under it)"
      )

  def labels,
    do: %Schema{
      type: :object,
      additionalProperties: %Schema{type: :string},
      description: "static labels on every series (≤ 32, values ≤ 256 bytes)"
    }

  def problems,
    do: %Schema{
      type: :array,
      items: %Schema{
        type: :object,
        properties: %{path: %Schema{type: :string}, message: %Schema{type: :string}}
      },
      description: "validation problems: the dotted key path and why"
    }

  def ts, do: %Schema{type: :string, format: :"date-time", nullable: true}
  def nstr, do: %Schema{type: :string, nullable: true}
  def nint, do: %Schema{type: :integer, nullable: true}

  # --- views -------------------------------------------------------------------------------------------------------

  @doc false
  def monitor(m, update_available \\ false)
  def monitor(%{monitor: m, update_available: up}, _), do: monitor(m, up)

  def monitor(m, update_available) do
    %{
      id: m.id,
      env_id: m.env_id,
      name: m.name,
      description: m.description,
      profile_ids: m.profile_ids,
      labels: m.labels,
      lock: Map.get(m.overrides || %{}, "lock", "none"),
      enabled: m.enabled,
      self: m.self,
      platform: m.platform,
      platform_ref: m.platform_ref || %{},
      group_key: m.group_key,
      transport_hint: m.transport_hint,
      state: m.state,
      state_reason: m.state_reason,
      state_changed_at: m.state_changed_at,
      last_seen_at: m.last_seen_at,
      agent_version: m.agent_version,
      update_available: update_available,
      protocol: m.protocol,
      os: m.os,
      arch: m.arch,
      hostname: m.hostname,
      machine_changed_at: m.machine_changed_at,
      config_version: m.config_version,
      applied_version: m.applied_version,
      config_error: m.config_error,
      buffer_bytes: m.buffer_bytes,
      dropped_total: m.dropped_total,
      clock_skew_ms: m.clock_skew_ms,
      offline_after_s: m.offline_after_s,
      created_at: m.inserted_at,
      updated_at: m.updated_at
    }
  end

  def monitor_example(over \\ %{}) do
    Map.merge(
      %{
        id: @ids.monitor_id,
        env_id: @ids.env_id,
        name: "web-1",
        description: nil,
        profile_ids: [@ids.profile_id],
        labels: %{"dc" => "fra1", "role" => "web"},
        lock: "none",
        enabled: true,
        self: false,
        platform: nil,
        platform_ref: %{},
        group_key: nil,
        transport_hint: nil,
        state: "online",
        state_reason: "contact",
        state_changed_at: "2026-12-09T10:00:00Z",
        last_seen_at: "2026-12-09T10:04:51Z",
        agent_version: "1.4.0",
        update_available: false,
        protocol: 1,
        os: "linux",
        arch: "x86_64",
        hostname: "web-1.internal",
        machine_changed_at: nil,
        config_version: 3,
        applied_version: 3,
        config_error: nil,
        buffer_bytes: 0,
        dropped_total: 0,
        clock_skew_ms: 12,
        offline_after_s: nil,
        created_at: "2026-12-01T09:00:00Z",
        updated_at: "2026-12-09T10:04:51Z"
      },
      over
    )
  end

  def status(%{monitor: m} = s) do
    Map.merge(monitor(s), %{
      collectors: m.collectors,
      available: m.available,
      buffer: m.buffer,
      inventory: m.inventory,
      overrides_report: m.overrides_report,
      last_seq: m.last_seq
    })
  end

  def status_example do
    Map.merge(monitor_example(), %{
      collectors: %{
        "cpu" => %{"state" => "ok"},
        "temperature" => %{"state" => "unavailable", "reason" => "no sensors"}
      },
      available: ["cpu", "memory", "disk", "network", "uptime", "fds", "self"],
      buffer: %{"bytes" => 0, "oldest_age_s" => 0, "dropping" => false},
      inventory: %{"cpus" => 8, "mounts" => ["/", "/data"], "runtimes" => []},
      overrides_report: %{"applied" => [], "ignored" => []},
      last_seq: 1842
    })
  end

  def profile(p, users) do
    %{
      id: p.id,
      env_id: p.env_id,
      name: p.name,
      description: p.description,
      config: p.config,
      position: p.position,
      monitor_ids: users,
      created_at: p.inserted_at,
      updated_at: p.updated_at
    }
  end

  def profile_example(over \\ %{}) do
    Map.merge(
      %{
        id: @ids.profile_id,
        env_id: @ids.env_id,
        name: "linux-web",
        description: "web nodes",
        config: %{
          "collectors" => %{"disk" => %{"interval" => "60s"}},
          "labels" => %{"role" => "web"}
        },
        position: 0,
        monitor_ids: [@ids.monitor_id],
        created_at: "2026-12-01T09:00:00Z",
        updated_at: "2026-12-01T09:00:00Z"
      },
      over
    )
  end

  def version(nil), do: nil

  def version(v) do
    %{
      id: v.id,
      version: v.version,
      sha256: v.sha256,
      summary: v.summary,
      author: v.author,
      created_at: v.inserted_at,
      acked_at: v.acked_at,
      ack_ok: v.ack_ok,
      ack_error: v.ack_error
    }
  end

  def version_example(over \\ %{}) do
    Map.merge(
      %{
        id: @ids.version_id,
        version: 3,
        sha256: String.duplicate("ab", 32),
        summary: "config changed",
        author: "mem_01h455vb4pex5vsknk084sn02q",
        created_at: "2026-12-09T10:00:00Z",
        acked_at: "2026-12-09T10:00:01Z",
        ack_ok: true,
        ack_error: nil
      },
      over
    )
  end

  def token(k) do
    %{
      id: k.id,
      name: k.name,
      display_prefix: k.display_prefix,
      scopes: k.scopes,
      ip_allow: k.ip_allow,
      expires_at: k.expires_at,
      last_used_at: k.last_used_at,
      last_used_ip: k.last_used_ip,
      created_at: k.inserted_at
    }
  end

  def token_example(over \\ %{}) do
    Map.merge(
      %{
        id: @ids.key_id,
        name: "krm web-1",
        display_prefix: "ket_krm_8fQ2",
        scopes: ["ingest", "logs", "config", "otlp"],
        ip_allow: [],
        expires_at: nil,
        last_used_at: "2026-12-09T10:04:51Z",
        last_used_ip: "10.0.0.7",
        created_at: "2026-12-01T09:00:00Z"
      },
      over
    )
  end

  def enrollment(k) do
    e = k.krm_enroll || %{}

    %{
      id: k.id,
      name: k.name,
      description: k.description,
      display_prefix: k.display_prefix,
      name_pattern: e["name_pattern"] || "*",
      profile_ids: e["profile_ids"] || [],
      labels: e["labels"] || %{},
      max_uses: e["max_uses"],
      uses: k.enroll_uses || 0,
      ip_allow: k.ip_allow,
      expires_at: k.expires_at,
      revoked_at: k.revoked_at,
      created_at: k.inserted_at
    }
  end

  def enrollment_example(over \\ %{}) do
    Map.merge(
      %{
        id: @ids.key_id,
        name: "web fleet",
        description: nil,
        display_prefix: "ket_krm_Zq81",
        name_pattern: "web-*",
        profile_ids: [@ids.profile_id],
        labels: %{"role" => "web"},
        max_uses: 50,
        uses: 3,
        ip_allow: [],
        expires_at: "2027-01-01T00:00:00Z",
        revoked_at: nil,
        created_at: "2026-12-01T09:00:00Z"
      },
      over
    )
  end

  def config_view(view) do
    %{
      monitor_id: view.monitor.id,
      version: version(view.version),
      applied_version: view.monitor.applied_version,
      config_error: view.monitor.config_error,
      lock: view.lock,
      config: view.config,
      effective: view.effective,
      sources: view.sources,
      local: %{applied: view.local.applied, ignored: view.local.ignored},
      local_overrides: view.monitor.local_overrides,
      agent_report: view.agent_report
    }
  end

  def config_example do
    cfg = %{
      "flush_interval" => "10s",
      "labels" => %{"role" => "web"},
      "lock" => "none",
      "collectors" => %{"disk" => %{"interval" => "60s"}}
    }

    %{
      monitor_id: @ids.monitor_id,
      version: version_example(),
      applied_version: 3,
      config_error: nil,
      lock: "none",
      config: cfg,
      effective: cfg,
      sources: %{
        "flush_interval" => "default",
        "labels.role" => "profile:#{@ids.profile_id}",
        "collectors.disk.interval" => "profile:#{@ids.profile_id}"
      },
      local: %{applied: [], ignored: [%{key: "flush_interval", reason: "locked"}]},
      local_overrides: %{"flush_interval" => "5s"},
      agent_report: %{
        "applied" => [],
        "ignored" => [%{"key" => "flush_interval", "reason" => "locked"}]
      }
    }
  end
end

defmodule Ket.Ops.Krm.MonitorView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Krm.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KrmMonitor",
    type: :object,
    description: "a KRM monitor (26 §9.1)",
    properties: %{
      id: %Schema{type: :string, description: "`krm_` id"},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string},
      description: S.nstr(),
      profile_ids: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "ordered; later wins"
      },
      labels: S.labels(),
      lock: S.lock(),
      enabled: %Schema{type: :boolean},
      self: %Schema{type: :boolean, description: "a self-monitor of a Ket node"},
      platform: %Schema{
        type: :string,
        nullable: true,
        description: "railway or cloudflare: fed by the platform, no agent; null for agents"
      },
      platform_ref:
        S.json(
          "the platform's view: kind (service or replica), project, environment, service, deployment and " <>
            "replica ids, region, names, status, first_seen_ms, last_present_ms; Cloudflare: kind (worker or zone), " <>
            "account_id, script_name and modified_on, or zone_id and zone"
        ),
      group_key: %Schema{
        type: :string,
        nullable: true,
        description:
          "railway:<service id> for a Railway service and its replicas, cloudflare:<account id>"
      },
      transport_hint: S.nstr(),
      state: %Schema{
        type: :string,
        enum: ~w(pending online degraded offline disabled retired)
      },
      state_reason: S.nstr(),
      state_changed_at: S.ts(),
      last_seen_at: S.ts(),
      agent_version: S.nstr(),
      update_available: %Schema{
        type: :boolean,
        description: "the agent is older than the KRM this Ket ships"
      },
      protocol: S.nint(),
      os: S.nstr(),
      arch: S.nstr(),
      hostname: S.nstr(),
      machine_changed_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description:
          "when the agent first reported another machine id (a token copied to another host)"
      },
      config_version: %Schema{type: :integer, description: "the current config version number"},
      applied_version: %Schema{
        type: :integer,
        nullable: true,
        description: "the version the agent acked"
      },
      config_error: %Schema{
        type: :string,
        nullable: true,
        description: "why the agent rejected the newest push"
      },
      buffer_bytes: %Schema{type: :integer},
      dropped_total: %Schema{type: :integer},
      clock_skew_ms: S.nint(),
      offline_after_s: %Schema{
        type: :integer,
        nullable: true,
        description: "null = the env default"
      },
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.Krm.StatusView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Krm.MonitorView
  alias Ket.Ops.Krm.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KrmMonitorStatus",
    type: :object,
    description: "a monitor with its live status (26 §9.4)",
    properties:
      Map.merge(MonitorView.schema().properties, %{
        collectors:
          S.json(
            "collector name → {state: ok | slow | unavailable | permission_denied | error, reason, message, grant}"
          ),
        available: %Schema{
          type: :array,
          items: %Schema{type: :string},
          description: "collectors the agent can run"
        },
        buffer: S.json("bytes, oldest_age_s, dropped_batches, dropped_points, dropping"),
        inventory: S.json("CPUs, mounts, interfaces, containers, GPUs, runtimes, checks"),
        overrides_report: S.json("the agent's applied and ignored krm.toml overrides"),
        last_seq: %Schema{type: :integer}
      })
  })
end

defmodule Ket.Ops.Krm.ProfileView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Krm.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KrmProfile",
    type: :object,
    description: "a KRM config profile (26 §5.2)",
    properties: %{
      id: %Schema{type: :string, description: "`krp_` id"},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string},
      description: S.nstr(),
      config: S.json("a partial monitor config"),
      position: %Schema{type: :integer},
      monitor_ids: %Schema{type: :array, items: %Schema{type: :string}},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.Krm.VersionView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Krm.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KrmConfigVersion",
    type: :object,
    nullable: true,
    description: "one pushed config version (26 §5.2)",
    properties: %{
      id: %Schema{type: :string, description: "`krv_` id"},
      version: %Schema{type: :integer},
      sha256: %Schema{type: :string},
      summary: S.nstr(),
      author: S.nstr(),
      created_at: %Schema{type: :string, format: :"date-time"},
      acked_at: S.ts(),
      ack_ok: %Schema{type: :boolean, nullable: true},
      ack_error: S.nstr()
    }
  })
end

defmodule Ket.Ops.Krm.TokenView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Krm.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KrmToken",
    type: :object,
    description:
      "a monitor token's metadata (`ket_krm_`); the token itself only in a mint result",
    properties: %{
      id: %Schema{type: :string, description: "`key_` id"},
      name: %Schema{type: :string},
      display_prefix: %Schema{type: :string},
      scopes: %Schema{
        type: :array,
        items: %Schema{type: :string, enum: ~w(ingest logs config otlp)}
      },
      ip_allow: %Schema{type: :array, items: %Schema{type: :string}},
      expires_at: S.ts(),
      last_used_at: S.ts(),
      last_used_ip: S.nstr(),
      created_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end

defmodule Ket.Ops.Krm.EnrollmentView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Krm.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KrmEnrollmentKey",
    type: :object,
    description: "an enrollment key (26 §9.2); the key itself only in the create result",
    properties: %{
      id: %Schema{type: :string, description: "`key_` id"},
      name: %Schema{type: :string},
      description: S.nstr(),
      display_prefix: %Schema{type: :string},
      name_pattern: %Schema{type: :string},
      profile_ids: %Schema{type: :array, items: %Schema{type: :string}},
      labels: S.labels(),
      max_uses: S.nint(),
      uses: %Schema{type: :integer},
      ip_allow: %Schema{type: :array, items: %Schema{type: :string}},
      expires_at: S.ts(),
      revoked_at: S.ts(),
      created_at: %Schema{type: :string, format: :"date-time"},
      token: %Schema{
        type: :string,
        description: "the enrollment key: only in the create result, shown once"
      }
    }
  })
end

defmodule Ket.Ops.Krm.ConfigView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Krm.Schemas, as: S
  alias Ket.Ops.Krm.VersionView
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KrmConfig",
    type: :object,
    description: "a monitor's configuration with the source of every key (26 §5.2)",
    properties: %{
      monitor_id: %Schema{type: :string},
      version: VersionView,
      applied_version: S.nint(),
      config_error: S.nstr(),
      lock: S.lock(),
      config: S.json("levels 1–4 resolved: what the agent receives"),
      effective: S.json("with the agent's applicable krm.toml overrides"),
      sources: %Schema{
        type: :object,
        additionalProperties: %Schema{type: :string},
        description: "dotted key path → default, env, profile:<krp_>, monitor or local"
      },
      local: %Schema{
        type: :object,
        description:
          "the reported krm.toml overrides: applied keys and ignored ones with the reason",
        properties: %{
          applied: %Schema{type: :array, items: %Schema{type: :string}},
          ignored: %Schema{
            type: :array,
            items: %Schema{
              type: :object,
              properties: %{
                key: %Schema{type: :string},
                reason: %Schema{type: :string, enum: ~w(server_set locked invalid)},
                error: %Schema{type: :string}
              }
            }
          }
        }
      },
      local_overrides: S.json("the krm.toml [overrides] the agent reported in its hello"),
      agent_report: S.json("the overrides report of the agent's newest ack")
    }
  })
end

defmodule Ket.Ops.Krm.SettingsView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.Ops.Krm.Schemas, as: S
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "KrmSettings",
    type: :object,
    description: "an environment's KRM settings (26 §5.2 level 2, §25)",
    properties: %{
      env_id: %Schema{type: :string},
      defaults:
        S.json(
          "a partial monitor config every monitor of the env starts from (retention, flush, caps, …)"
        ),
      offline_after_s: %Schema{
        type: :integer,
        nullable: true,
        description:
          "seconds without contact before a monitor is offline; null = 3 × its flush interval, at least 60"
      },
      max_monitors: %Schema{type: :integer},
      max_profiles: %Schema{type: :integer},
      max_series_per_env: %Schema{type: :integer}
    }
  })

  @doc false
  def view(env_id, s) do
    %{
      env_id: env_id,
      defaults: s["defaults"],
      offline_after_s: s["offline_after_s"],
      max_monitors: s["max_monitors"],
      max_profiles: s["max_profiles"],
      max_series_per_env: s["max_series_per_env"]
    }
  end
end
