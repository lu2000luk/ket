defmodule Ket.ConfigTest do
  use ExUnit.Case, async: true

  @secret String.duplicate("s", 64)

  test "defaults to all roles and default ports" do
    assert {:ok, c} = Ket.Config.from_env(%{})
    assert c[:roles] == Ket.Config.roles()
    assert {c[:http_port], c[:admin_port], c[:app_db_pool_size]} == {8080, 9090, 20}
  end

  test "edge WAL vars (01 §6.3, §10.4)" do
    assert {:ok, c} = Ket.Config.from_env(%{})

    assert {c[:wal_dir], c[:wal_max_bytes], c[:wal_fsync]} ==
             {"/var/lib/ket/wal", 21_474_836_480, :group}

    assert {:ok, c} =
             Ket.Config.from_env(%{
               "KET_WAL_DIR" => "/data/wal",
               "KET_WAL_FSYNC" => "interval_10ms"
             })

    assert {c[:wal_dir], c[:wal_fsync]} == {"/data/wal", :interval_10ms}

    assert {:error, "KET_WAL_FSYNC: expected group, interval_10ms or none" <> _} =
             Ket.Config.from_env(%{"KET_WAL_FSYNC" => "always"})
  end

  test "KET_DOCS_UPSTREAM takes only http(s) URLs (30 §13.2)" do
    assert {:ok, c} = Ket.Config.from_env(%{"KET_DOCS_UPSTREAM" => "https://ket-docs:3000/x"})
    assert c[:docs_upstream] == "https://ket-docs:3000/x"

    for bad <- ["tcp://ket-docs:3000", "ket-docs:3000", "http://"] do
      assert {:error, "KET_DOCS_UPSTREAM: " <> _} =
               Ket.Config.from_env(%{"KET_DOCS_UPSTREAM" => bad})
    end
  end

  test "scripts runtime vars (03 §3.1)" do
    assert {:ok, c} = Ket.Config.from_env(%{})

    assert {c[:workerd_bin], c[:workerd_procs], c[:workerd_mode], c[:scripts_sandbox_procs]} ==
             {"workerd", 1, :process, 1}

    assert {:ok, c} =
             Ket.Config.from_env(%{
               "KET_WORKERD_BIN" => "/opt/wd",
               "KET_WORKERD_PROCS" => "4",
               "KET_WORKERD_MODE" => "nocgroup",
               "KET_SCRIPTS_SANDBOX_PROCS" => "0"
             })

    assert {c[:workerd_bin], c[:workerd_procs], c[:workerd_mode], c[:scripts_sandbox_procs]} ==
             {"/opt/wd", 4, :nocgroup, 0}

    assert {:error, "KET_WORKERD_MODE: expected process or nocgroup" <> _} =
             Ket.Config.from_env(%{"KET_WORKERD_MODE" => "sidecar"})

    assert {:error, "KET_WORKERD_PROCS: expected a positive integer" <> _} =
             Ket.Config.from_env(%{"KET_WORKERD_PROCS" => "0"})
  end

  test "parses roles, implying state for edge and scripts" do
    assert {:ok, c} = Ket.Config.from_env(%{"KET_ROLES" => "api, edge"})
    assert c[:roles] == [:api, :edge, :state]
    assert {:ok, c} = Ket.Config.from_env(%{"KET_ROLES" => "jobs"})
    assert c[:roles] == [:jobs]
    # a duplicate would be two `{:role, r}` child ids and a raw supervisor crash at boot
    assert {:ok, c} = Ket.Config.from_env(%{"KET_ROLES" => "jobs,edge,jobs"})
    assert c[:roles] == [:jobs, :edge, :state]
  end

  test "the public and admin listeners need different ports" do
    assert {:error, "KET_HTTP_PORT and KET_ADMIN_PORT: expected different ports, both are 9000"} =
             Ket.Config.from_env(%{"KET_HTTP_PORT" => "9000", "KET_ADMIN_PORT" => "9000"})

    assert {:ok, _} = Ket.Config.from_env(%{"KET_HTTP_PORT" => "0", "KET_ADMIN_PORT" => "0"})
  end

  @tag :tmp_dir
  test "preflight: an edge node needs an absolute, writable KET_WAL_DIR", %{tmp_dir: tmp} do
    edge = &[roles: [:edge], wal_dir: &1]
    assert :ok = Ket.Config.preflight(edge.(Path.join(tmp, "wal")))
    assert File.dir?(Path.join(tmp, "wal"))

    assert {:error, "KET_WAL_DIR: expected an absolute path" <> _} =
             Ket.Config.preflight(edge.("wal"))

    File.write!(Path.join(tmp, "file"), "")

    assert {:error, "KET_WAL_DIR: " <> msg} =
             Ket.Config.preflight(edge.(Path.join(tmp, "file/wal")))

    assert msg =~ "is not writable"
    assert :ok = Ket.Config.preflight(roles: [:api], wal_dir: "wal")
  end

  test "deploy/compose/.env.example documents every config var" do
    example = File.read!(Path.expand("../../../deploy/compose/.env.example", __DIR__))
    missing = Enum.reject(Ket.Config.env_vars(), &(example =~ ~r/^#? ?#{&1}=/m))
    assert missing == []
  end

  @tag :tmp_dir
  test "preflight: a scripts node needs a resolvable KET_WORKERD_BIN", %{tmp_dir: tmp} do
    scripts = &Ket.Config.preflight([roles: [:scripts], workerd_bin: &1], runtime?: true)
    bin = Path.join(tmp, "workerd")
    File.write!(bin, "#!/bin/sh\n")

    assert {:error, "KET_WORKERD_BIN: " <> msg} = scripts.(bin)
    assert msg =~ "is not an executable file"

    File.chmod!(bin, 0o755)
    assert :ok = scripts.(bin)
    assert :ok = scripts.("sh")

    assert {:error, "KET_WORKERD_BIN: \"ket-no-such-bin\" is not on PATH"} =
             scripts.("ket-no-such-bin")

    assert {:error, _} = scripts.(Path.join(tmp, "missing"))

    # the runtime off (or no scripts role): nothing to check
    assert :ok =
             Ket.Config.preflight([roles: [:scripts], workerd_bin: "ket-no-such-bin"],
               runtime?: false
             )

    assert :ok =
             Ket.Config.preflight([roles: [:api], workerd_bin: "ket-no-such-bin"], runtime?: true)
  end

  @tag :tmp_dir
  test "preflight: GeoIP files on an edge node are readable files when present", %{tmp_dir: tmp} do
    edge = &Ket.Config.preflight(roles: [:edge], wal_dir: Path.join(tmp, "wal"), geoip_db: &1)
    file = Path.join(tmp, "city.mmdb")
    File.write!(file, "x")

    assert :ok = edge.(file)
    # missing is fine: the refresh job or the operator adds it later
    assert :ok = edge.(Path.join(tmp, "none.mmdb"))
    assert {:error, "KET_GEOIP_DB: " <> msg} = edge.(tmp)
    assert msg =~ "is not a regular file"

    assert {:error, "KET_GEOIP_ASN_DB: " <> _} =
             Ket.Config.preflight(
               roles: [:edge],
               wal_dir: Path.join(tmp, "wal"),
               geoip_asn_db: tmp
             )
  end

  test "errors name the var, expectation and given value" do
    assert {:error, msg} = Ket.Config.from_env(%{"KET_ROLES" => "edge,bogus"})
    assert msg =~ "KET_ROLES: expected a comma list of all,edge"
    assert msg =~ ~s(got "edge,bogus")

    assert {:error, ~s(KET_HTTP_PORT: expected an integer port between 0 and 65535, got "70000")} =
             Ket.Config.from_env(%{"KET_HTTP_PORT" => "70000"})

    assert {:error, "KET_CH_URL: expected a URL" <> _} =
             Ket.Config.from_env(%{"KET_CH_URL" => "nope"})

    assert {:error, "KET_SECRET_KEY_BASE: expected at least 64 bytes" <> _} =
             Ket.Config.from_env(%{"KET_SECRET_KEY_BASE" => "short"})
  end

  test "KET_ANALYTICS_DB names a Ket.Analytics backend; duckdb runs on one node with every role (11 §5)" do
    assert Enum.sort(Ket.Analytics.names()) == [:clickhouse, :doris, :duckdb]

    assert {:ok, c} =
             Ket.Config.from_env(%{"KET_ANALYTICS_DB" => "duckdb", "KET_DUCKDB_THREADS" => "2"})

    assert {c[:analytics_db], c[:duckdb_path], c[:duckdb_threads]} ==
             {:duckdb, "/var/lib/ket/analytics.duckdb", 2}

    assert c[:duckdb_backups] == 2

    assert {:error, "KET_ANALYTICS_DB: duckdb runs on one node, but KET_CH_CLUSTER is set"} =
             Ket.Config.from_env(%{"KET_ANALYTICS_DB" => "duckdb", "KET_CH_CLUSTER" => "c1"})

    assert {:error,
            "KET_ANALYTICS_DB: duckdb runs on one node with every role, but KET_ROLES is api"} =
             Ket.Config.from_env(%{"KET_ANALYTICS_DB" => "duckdb", "KET_ROLES" => "api"})

    assert {:error, ~s(KET_ANALYTICS_DB: expected clickhouse or duckdb or doris, got "mongo")} =
             Ket.Config.from_env(%{"KET_ANALYTICS_DB" => "mongo"})

    # KET_CH_URL is required in production only with clickhouse
    assert {:error, "KET_CH_URL: required in production" <> _} =
             Ket.Config.from_env(prod_env(), prod?: true)

    assert {:ok, _} =
             Ket.Config.from_env(Map.put(prod_env(), "KET_ANALYTICS_DB", "duckdb"), prod?: true)
  end

  defp prod_env,
    do: %{
      "KET_PUBLIC_URL" => "https://ket.test",
      "KET_SECRET_KEY_BASE" => @secret,
      "KET_APP_DB_URL" => "postgres://u:p@h/db"
    }

  @tag :tmp_dir
  test "preflight: KET_DUCKDB_PATH is absolute and writable", %{tmp_dir: tmp} do
    duck = &[roles: [:api], analytics_db: :duckdb, duckdb_path: &1]
    assert :ok = Ket.Config.preflight(duck.(Path.join(tmp, "data/analytics.duckdb")))
    assert File.dir?(Path.join(tmp, "data"))

    assert {:error, "KET_DUCKDB_PATH: expected an absolute path" <> _} =
             Ket.Config.preflight(duck.("analytics.duckdb"))

    File.write!(Path.join(tmp, "file"), "")

    assert {:error, "KET_DUCKDB_PATH: " <> msg} =
             Ket.Config.preflight(duck.(Path.join(tmp, "file/a.duckdb")))

    assert msg =~ "is not writable"
  end

  test "app DB URLs accept every Ket.Repo scheme" do
    for url <- [
          "postgres://u:p@h/db",
          "postgresql://u:p@h:5432/db",
          "file:/var/lib/ket/app.db",
          "libsql://db.turso.io?authToken=t",
          "libsql+replica://db.turso.io?authToken=t&path=/d/app.db"
        ] do
      assert {:ok, c} = Ket.Config.from_env(%{"KET_APP_DB_URL" => url})
      assert c[:app_db_url] == url
    end

    assert {:error, "KET_APP_DB_URL: expected a URL with scheme" <> _} =
             Ket.Config.from_env(%{"KET_APP_DB_URL" => "mysql://u:s3cret@h/db"})

    assert {:error, _} = Ket.Config.from_env(%{"KET_APP_DB_URL" => "postgres:///db"})
  end

  test "errors never echo secrets or URLs" do
    assert {:error, msg} = Ket.Config.from_env(%{"KET_SECRET_KEY_BASE" => "short-s3cret"})
    refute msg =~ "s3cret"

    assert {:error, msg} = Ket.Config.from_env(%{"KET_APP_DB_URL" => "mysql://u:s3cret@h/db"})
    refute msg =~ "s3cret"

    assert {:error, msg} = Ket.Config.from_env(%{"KET_CH_URL" => "s3cret"})
    refute msg =~ "s3cret"
  end

  test "redact masks credential query params" do
    {:ok, c} =
      Ket.Config.from_env(%{
        "KET_APP_DB_URL" => "libsql+replica://h?authToken=s3cret&path=/d/app.db",
        "KET_APP_DB_READ_URL" => "postgres://u@h/db?password=s3cret&sslmode=require"
      })

    dump = c |> Ket.Config.redact() |> inspect(limit: :infinity)
    refute dump =~ "s3cret"
    assert dump =~ "path=/d/app.db"
    assert dump =~ "sslmode=require"
  end

  test "prod requires secrets and URLs" do
    assert {:error, "KET_PUBLIC_URL: required in production" <> _} =
             Ket.Config.from_env(%{}, prod?: true)

    env = %{
      "KET_PUBLIC_URL" => "https://ket.example.com",
      "KET_SECRET_KEY_BASE" => @secret,
      "KET_APP_DB_URL" => "postgres://ket:pw@db/ket",
      "KET_CH_URL" => "http://ket:pw@ch:8123/ket"
    }

    assert {:ok, _} = Ket.Config.from_env(env, prod?: true)
  end

  test "redact masks secrets and URL passwords" do
    {:ok, c} =
      Ket.Config.from_env(%{
        "KET_SECRET_KEY_BASE" => @secret,
        "KET_APP_DB_URL" => "postgres://ket:hunter2@db/ket"
      })

    dump = c |> Ket.Config.redact() |> inspect(limit: :infinity)
    refute dump =~ "hunter2"
    refute dump =~ @secret
    assert dump =~ "postgres://ket:[REDACTED]@db/ket"
  end

  test "redact masks a bare-token userinfo" do
    {:ok, c} = Ket.Config.from_env(%{"KET_CH_URL" => "https://TOK3N@ch.example:8443/ket"})
    dump = c |> Ket.Config.redact() |> inspect(limit: :infinity)
    refute dump =~ "TOK3N"
    assert dump =~ "https://[REDACTED]@ch.example:8443/ket"
  end

  test "placeholder secrets are rejected" do
    assert {:error, "KET_SECRET_KEY_BASE: expected a real secret" <> _} =
             Ket.Config.from_env(%{"KET_SECRET_KEY_BASE" => "change-me-" <> @secret})

    assert {:error, "KET_CH_PASSWORD: expected a real secret" <> _} =
             Ket.Config.from_env(%{"KET_CH_PASSWORD" => "change-me"})
  end

  test "KET_CH_USER / KET_CH_PASSWORD override the URL userinfo, any characters" do
    pw = "p/a#s?s%40 w:d"

    assert {:ok, c} =
             Ket.Config.from_env(%{
               "KET_CH_URL" => "http://old:old@ch:8123/ket",
               "KET_CH_USER" => "ket",
               "KET_CH_PASSWORD" => pw
             })

    assert [username: "ket", password: ^pw] =
             Keyword.take(Ket.CH.conn_opts(c[:ch_url]), [:username, :password])

    assert Ket.CH.conn_opts(c[:ch_url])[:hostname] == "ch"
    refute inspect(Ket.Config.redact(c), limit: :infinity) =~ "p/a#s"
  end

  test "KET_DATA_DIR moves the default data paths; set path vars win (11 §5)" do
    assert {:ok, c} = Ket.Config.from_env(%{})
    assert {c[:data_dir], c[:app_db_url]} == {"/var/lib/ket", nil}

    assert {:ok, c} =
             Ket.Config.from_env(%{"KET_DATA_DIR" => "/data/ket/", "KET_WAL_DIR" => "/fast/wal"})

    assert {c[:data_dir], c[:app_db_url], c[:wal_dir], c[:storage_url], c[:geoip_db],
            c[:symcache_dir]} ==
             {"/data/ket", "file:/data/ket/app.db", "/fast/wal", "file:///data/ket/objects",
              "/data/ket/geoip/dbip-city-lite.mmdb", "/data/ket/symcache"}

    # the app DB default satisfies the prod requirement
    refute match?(
             {:error, "KET_APP_DB_URL" <> _},
             Ket.Config.from_env(%{"KET_DATA_DIR" => "/d"}, prod?: true)
           )

    assert {:error, "KET_DATA_DIR: expected an absolute path" <> _} =
             Ket.Config.from_env(%{"KET_DATA_DIR" => "data"})
  end

  @tag :tmp_dir
  test "KET_SECRETS_DIR files supply unset vars (11 §5)", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "KET_SECRET_KEY_BASE"), String.duplicate("k", 64) <> "
")
    File.write!(Path.join(dir, "KET_CH_PASSWORD"), "from-file")
    File.write!(Path.join(dir, "not_a_var"), "x")
    File.mkdir_p!(Path.join(dir, "KET_DIR"))

    env = %{"KET_SECRETS_DIR" => dir, "KET_CH_PASSWORD" => "from-env"}
    assert {:ok, merged} = Ket.Config.with_secrets_dir(env)
    assert merged["KET_SECRET_KEY_BASE"] == String.duplicate("k", 64)
    assert merged["KET_CH_PASSWORD"] == "from-env"
    refute Map.has_key?(merged, "not_a_var") or Map.has_key?(merged, "KET_DIR")

    assert {:ok, %{"KET_CH_PASSWORD" => "from-file"}} =
             Ket.Config.with_secrets_dir(%{env | "KET_CH_PASSWORD" => " "})

    assert {:ok, %{}} = Ket.Config.with_secrets_dir(%{})

    assert {:error, "KET_SECRETS_DIR: " <> msg} =
             Ket.Config.with_secrets_dir(%{"KET_SECRETS_DIR" => Path.join(dir, "missing")})

    assert msg =~ "is not readable"
    assert {:ok, c} = Ket.Config.from_env(merged)
    assert c[:secrets_dir] == dir
  end

  # a regular file whose read fails even as root (tests run as root in the dev image)
  @tag :tmp_dir
  test "an unreadable KET_SECRETS_DIR file is a config error naming it, not a crash", %{
    tmp_dir: dir
  } do
    File.ln_s!("/proc/self/mem", Path.join(dir, "KET_CH_PASSWORD"))

    assert {:error, "KET_SECRETS_DIR: KET_CH_PASSWORD is not readable" <> _} =
             Ket.Config.with_secrets_dir(%{"KET_SECRETS_DIR" => dir})
  end
end
