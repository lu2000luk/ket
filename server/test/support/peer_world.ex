defmodule Ket.Test.PeerWorld do
  @moduledoc """
  Both sides of a Ket-to-Ket connection over one analytics database (21 §9, #412): `analytics/0` in `setup_all`
  starts the running backend's named pools on a throwaway database (`Ket.Peering` queries through them, as another
  database user), `world/1` in `setup` two orgs with one `ket` integration on a share of the other. The share's
  calls go through the real listener (`Ket.Test.PeerInstance`).

  Events are ingested into the memory WAL; `flush/0` writes what is there to the analytics tables, as the batchers
  do.
  """
  # test-only code: unchecked boundary
  use Boundary, check: [in: false, out: false]

  alias Ket.{Actor, Ingest, IngestWALMemory, Integrations, Ops, Repo, Tenancy}
  alias Ket.Analytics.CH.Scope
  alias Ket.Ingest.{EnvConfig, RateLimit, Rows}
  alias Ket.Otel.{Normalize, Settings}
  alias Ket.Peering.{Instance, Peers}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.PeerInstance

  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @secret String.duplicate("p", 64)

  def analytics do
    boot = Application.get_env(:ket, :boot, [])

    {fx, extra} =
      case Ket.Analytics.name() do
        :clickhouse ->
          fx = F.setup_db()
          url = "http://ket:ket@#{@host}:18123/#{fx.db}"

          for spec <- Ket.CH.child_specs(Ket.CH.conn_opts(url)),
              do: ExUnit.Callbacks.start_supervised!(spec)

          {fx, [ch_url: url, ch_canon_fn: fx.canon]}

        :duckdb ->
          Ket.DuckDBFixture.start(name: Ket.Analytics.DuckDB.Owner)
          {%{backend: :duckdb, db: "ket"}, []}
      end

    Application.put_env(:ket, :boot, Keyword.merge(boot, [secret_key_base: @secret] ++ extra))

    ExUnit.Callbacks.on_exit(fn ->
      # users and policies are the server's, not the database's
      if fx.backend == :clickhouse, do: drop_users(fx.db)
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    fx
  end

  defp drop_users(db) do
    {:ok, c} = Ch.start_link(F.conn())
    Ket.Analytics.put_backend(:clickhouse)
    {:ok, _} = Scope.sweep([], conn: c, database: db)
  end

  @doc "The two orgs, the share (`share`: params of `ket_shares.create`) and the integration (`config`: its settings)."
  def world(share \\ %{}, config \\ %{}) do
    :ets.delete_all_objects(RateLimit.table())
    IngestWALMemory.reset()
    Instance.forget()
    peer = PeerInstance.start()
    ExUnit.Callbacks.on_exit(fn -> PeerInstance.stop(peer) end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    ExUnit.Callbacks.start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    c = %{peer: peer, remote: org("remote"), local: org("local")}

    base = %{
      "org_id" => c.remote.org,
      "name" => "partner",
      "projects" => [c.remote.project],
      "data_kinds" => ~w(events users traces logs metrics)
    }

    {:ok, %{share: s, key: key}} =
      Ops.run("ket_shares.create", c.remote.actor, Map.merge(base, share))

    {:ok, i} =
      Ops.run("integrations.create", c.local.actor, %{
        "org_id" => c.local.org,
        "env_id" => c.local.env,
        "kind" => "ket",
        "name" => "partner",
        "config" => Map.put(config, "url", peer.url),
        "credentials" => %{"share_key" => key}
      })

    c = Map.merge(c, %{share: s.id, key: key, int: i.id})
    handshake(c)
    c
  end

  def handshake(c) do
    {:ok, peer} =
      Peers.handshake(Repo.get!(Integrations.Integration, c.int), c.local.env, force: true)

    peer
  end

  @doc "The integration as its runs get it."
  def inst(c) do
    {:ok, i} = Integrations.resolved(Repo.get!(Integrations.Integration, c.int), c.local.env)
    i
  end

  def update_share(c, params) do
    {:ok, _} =
      Ops.run(
        "ket_shares.update",
        c.remote.actor,
        Map.merge(params, %{"org_id" => c.remote.org, "share_id" => c.share})
      )

    :ok
  end

  @doc "An Op as an admin of `side` (`:local` or `:remote`), in its environment."
  def run(c, side, op, input \\ %{}) do
    s = Map.fetch!(c, side)
    Ops.run(op, s.actor, Map.put_new(input, "env_id", s.env))
  end

  def org(slug) do
    {:ok, org} = Tenancy.create_org(%{slug: slug, name: slug})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "prod", name: "P", kind: :production})

    mem = Repo.insert!(%Member{email: "#{slug}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "owner"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: mem.id, role: "project_admin"})
    actor = %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    {:ok, bin} = Ket.ID.decode(env.id, "env")
    %{org: org.id, project: p.id, env: env.id, uuid: Ecto.UUID.load!(bin), actor: actor}
  end

  @doc "Ingests events (02 §5.2 JSON, `uuid` and `ts` filled in) into `env_id` and stores them."
  def events(env_id, events) do
    now = System.os_time(:millisecond)

    events =
      for e <- events,
          do:
            Map.merge(
              %{"uuid" => Ecto.UUID.generate(), "ts" => now - 60_000, "anonymous_id" => "a"},
              e
            )

    {:ok, r} =
      Ingest.ingest_internal(env_id, %{"events" => events},
        historical: true,
        trust_timestamps: true
      )

    [] = r[:rejected] || []
    flush()
    events
  end

  @doc "Stores what the memory WAL holds; returns the number of events."
  def flush do
    all = IngestWALMemory.appended()
    IngestWALMemory.reset()
    for {env, entries} <- all, do: store(env, entries)
    all |> Enum.map(&length(elem(&1, 1))) |> Enum.sum()
  end

  def store(env, entries) do
    for t <- Rows.tables() do
      case Rows.encode(t, env, entries) do
        {0, _} ->
          :ok

        {_, data} ->
          :ok =
            Ket.Analytics.insert_encoded(t, data,
              columns: Rows.columns(t),
              conn: :write,
              settings: Rows.settings(t)
            )
      end
    end

    :ok
  end

  @doc "OTLP/JSON of spans `{trace, span, service, attrs, ms}` (hex digits), as an SDK sends it."
  def spans(list) do
    %{
      "resourceSpans" =>
        for {trace, span, service, attrs, ms} <- list do
          %{
            "resource" => %{"attributes" => kv(%{"service.name" => service})},
            "scopeSpans" => [
              %{
                "scope" => %{"name" => "lib"},
                "spans" => [
                  %{
                    "traceId" => String.pad_leading(trace, 32, "0"),
                    "spanId" => String.pad_leading(span, 16, "0"),
                    "name" => "GET /" <> span,
                    "kind" => 2,
                    "startTimeUnixNano" => Integer.to_string(ms * 1_000_000),
                    "endTimeUnixNano" => Integer.to_string((ms + 5) * 1_000_000),
                    "attributes" => kv(attrs)
                  }
                ]
              }
            ]
          }
        end
    }
  end

  @doc "OTLP/JSON of log records `{service, body, attrs, ms}`."
  def logs(list) do
    %{
      "resourceLogs" =>
        for {service, body, attrs, ms} <- list do
          %{
            "resource" => %{"attributes" => kv(%{"service.name" => service})},
            "scopeLogs" => [
              %{
                "scope" => %{},
                "logRecords" => [
                  %{
                    "timeUnixNano" => Integer.to_string(ms * 1_000_000),
                    "severityNumber" => 9,
                    "severityText" => "INFO",
                    "body" => %{"stringValue" => body},
                    "attributes" => kv(attrs)
                  }
                ]
              }
            ]
          }
        end
    }
  end

  @doc "OTLP/JSON of gauge points `{service, name, attrs, value, ms}`."
  def gauges(list) do
    %{
      "resourceMetrics" =>
        for {service, name, attrs, value, ms} <- list do
          %{
            "resource" => %{"attributes" => kv(%{"service.name" => service})},
            "scopeMetrics" => [
              %{
                "scope" => %{},
                "metrics" => [
                  %{
                    "name" => name,
                    "gauge" => %{
                      "dataPoints" => [
                        %{
                          "timeUnixNano" => Integer.to_string(ms * 1_000_000),
                          "asDouble" => value,
                          "attributes" => kv(attrs)
                        }
                      ]
                    }
                  }
                ]
              }
            ]
          }
        end
    }
  end

  defp kv(attrs), do: for({k, v} <- attrs, do: %{"key" => k, "value" => %{"stringValue" => v}})

  @doc "Stores an OTLP/JSON request as if an SDK had sent it to `env_id`."
  def otlp(env_id, signal, request) do
    {:ok, cfg} = EnvConfig.fetch(env_id)
    settings = Settings.effective(cfg.otel)
    ctx = Ket.Otel.ctx(%{env_id: env_id, kind: :sk}, cfg, settings, :json)
    result = Normalize.run(signal, request, ctx)
    store(env_id, result.entries)
  end

  @doc "Rows of a SELECT over this instance's tables; `db.` is their database."
  def q(sql, params \\ %{}) do
    sql = String.replace(sql, "db.", Ket.Analytics.database() <> ".")
    {:ok, %{rows: rows}} = Ket.Analytics.query({sql, params}, conn: :read)
    rows
  end
end
