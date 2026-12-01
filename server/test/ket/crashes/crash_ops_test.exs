defmodule Ket.Crashes.CrashOpsTest do
  # crash_settings.*, crashes.list / crashes.get against a real ClickHouse, crashes.spool_status and the spool
  # janitor sweep. The app env (boot ch_url, :ingest wal_dir) is node-global: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Audit.Entry
  alias Ket.Crashes.{Settings, Spool}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @moduletag :tmp_dir
  @host System.get_env("KET_DEPS_HOST", "127.0.0.1")
  @mib 1024 * 1024
  @mib20 20 * @mib
  @mib100 100 * @mib

  setup_all do
    fx = F.setup_db()
    boot = Application.get_env(:ket, :boot, [])

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{@host}:18123/#{fx.db}")
    )

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      F.drop(fx)
    end)

    %{fx: fx}
  end

  setup %{tmp_dir: dir} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: p.id, slug: slug, name: slug, kind: :custom})

      e
    end

    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})
    viewer = Repo.insert!(%Member{email: "v@b.c"})
    Repo.insert!(%ProjectGrant{project_id: p.id, member_id: viewer.id, role: "viewer"})

    old = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, :ingest, Keyword.put(old, :wal_dir, dir))
    Spool.reset()

    on_exit(fn ->
      Application.put_env(:ket, :ingest, old)
      Spool.reset()
    end)

    %{
      org: org,
      env: env.("prod"),
      other: env.("dev"),
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"},
      viewer: %Actor{kind: :member, id: viewer.id, org_id: org.id, request_id: "r2"}
    }
  end

  defp env_uuid(env) do
    {:ok, bin} = Ket.ID.decode(env.id, "env")
    Ecto.UUID.cast!(bin)
  end

  defp crash(fx, env, n, ts, level, platform \\ "javascript", msg \\ nil) do
    id = String.downcase(F.uuid(1000 + n))
    msg = msg || "boom #{n}"

    payload =
      %{
        "event_id" => id,
        "exception" => [%{"type" => "TypeError", "value" => msg}],
        "user" => %{"app_user_id" => "user-#{n}", "anonymous_id" => nil}
      }
      # the format Ket.Ingest.Rows writes: plain JSON
      |> Jason.encode!()
      |> Base.encode16()

    Ch.query!(
      fx.w,
      """
      INSERT INTO #{fx.db}.crash_occurrences (env_id, ts, uuid, user_id, distinct_id, release, platform, level,
        handled, exception_type, message, received_at, retention_days, payload, identity_verified)
      SELECT toUUID('#{env_uuid(env)}'), toDateTime64('#{ts}', 3, 'UTC'), toUUID('#{id}'),
        toUUID('#{F.uuid(n)}'), 'user-#{n}', 'web@1.0', '#{platform}', '#{level}', 0, 'TypeError',
        '#{msg}', toDateTime64('#{ts}', 3, 'UTC'), 365, unhex('#{payload}'), 1
      """,
      [],
      settings: [insert_deduplicate: 0]
    )

    id
  end

  defp list(c, actor, params),
    do: Ops.run("crashes.list", actor, Map.put(params, "env_id", c.env.id), conn: c.fx.r)

  defp spooled(name, bytes, age_s) do
    path = Path.join(Spool.dir(), name)
    File.mkdir_p!(Spool.dir())
    File.write!(path, :binary.copy("x", bytes))
    File.touch!(path, System.os_time(:second) - age_s)
    path
  end

  describe "crashes.list / crashes.get" do
    setup %{fx: fx, env: env, other: other} do
      a = crash(fx, env, 1, "2026-11-01 10:00:00", "error")
      b = crash(fx, env, 2, "2026-11-02 10:00:00", "fatal", "node")
      c = crash(fx, env, 3, "2026-11-03 10:00:00", "error")
      _ = crash(fx, other, 4, "2026-11-04 10:00:00", "error")
      %{ids: [a, b, c]}
    end

    test "newest first, paged with after/next, filtered, isolated per environment", c do
      [a, b, d] = c.ids
      assert {:ok, %{occurrences: page1, next: next}} = list(c, c.owner, %{"limit" => 2})
      assert Enum.map(page1, & &1.id) == [d, b]
      assert is_binary(next)

      assert {:ok, %{occurrences: [%{id: ^a} = row], next: nil}} =
               list(c, c.owner, %{"limit" => 2, "after" => next})

      assert row.distinct_id == "user-1"
      assert row.level == "error" and row.identity_verified and not row.handled
      assert row.ts == ~U[2026-11-01 10:00:00.000Z]

      assert {:ok, %{occurrences: [%{id: ^b}]}} = list(c, c.owner, %{"level" => "fatal"})
      assert {:ok, %{occurrences: [%{id: ^b}]}} = list(c, c.owner, %{"platform" => "node"})

      # one user's crashes (the user page's Crashes panel)
      usr = Ket.ID.encode("usr", Ecto.UUID.dump!(F.uuid(2)))
      assert {:ok, %{occurrences: [%{id: ^b}]}} = list(c, c.owner, %{"user_id" => usr})

      assert {:error, %Error{code: :invalid_input}} =
               list(c, c.owner, %{"user_id" => "not-a-user"})

      assert {:ok, %{occurrences: [%{id: ^b}]}} =
               list(c, c.owner, %{
                 "from" => "2026-11-02T00:00:00Z",
                 "to" => "2026-11-03T00:00:00Z"
               })

      assert {:ok, %{occurrences: [_]}} =
               Ops.run("crashes.list", c.owner, %{"env_id" => c.other.id}, conn: c.fx.r)

      assert {:error, %Error{code: :invalid_input}} =
               list(c, c.owner, %{"after" => "not-a-cursor"})
    end

    test "callers without pii:read get no user identifiers", c do
      assert {:ok, %{occurrences: rows}} = list(c, c.viewer, %{})
      assert length(rows) == 3
      assert Enum.all?(rows, &is_nil(&1.distinct_id))

      [a | _] = c.ids

      get = fn actor, env ->
        Ops.run("crashes.get", actor, %{"env_id" => env.id, "id" => a}, conn: c.fx.r)
      end

      assert {:ok, %{payload: %{"user" => %{"app_user_id" => "user-1"}}, distinct_id: "user-1"}} =
               get.(c.owner, c.env)

      assert {:ok, %{payload: %{"user" => %{"app_user_id" => nil}, "exception" => [_]}} = masked} =
               get.(c.viewer, c.env)

      assert masked.distinct_id == nil
      assert {:error, %Error{code: :not_found}} = get.(c.owner, c.other)

      assert {:error, %Error{code: :not_found}} =
               Ops.run("crashes.get", c.owner, %{"env_id" => c.env.id, "id" => "nope"},
                 conn: c.fx.r
               )
    end

    test "callers without pii:read get PII left in message and payload masked (OD-26)", c do
      msg = "mail ada@example.com from 203.0.113.9"
      id = crash(c.fx, c.env, 5, "2026-11-05 10:00:00", "error", "javascript", msg)
      masked = "mail a***@e***.com from [ip]"
      day = %{"from" => "2026-11-05T00:00:00Z", "to" => "2026-11-06T00:00:00Z"}
      get = &Ops.run("crashes.get", &1, %{"env_id" => c.env.id, "id" => id}, conn: c.fx.r)

      assert {:ok, %{occurrences: [%{message: ^masked}]}} = list(c, c.viewer, day)
      assert {:ok, %{occurrences: [%{message: ^msg}]}} = list(c, c.owner, day)

      assert {:ok, %{message: ^masked, payload: %{"exception" => [%{"value" => ^masked}]}}} =
               get.(c.viewer)

      assert {:ok, %{message: ^msg, payload: %{"exception" => [%{"value" => ^msg}]}}} =
               get.(c.owner)
    end

    test "a member without access to the project is refused", c do
      stranger = Repo.insert!(%Member{email: "s@b.c"})
      actor = %Actor{kind: :member, id: stranger.id, org_id: c.org.id}
      assert {:error, %Error{code: :forbidden}} = list(c, actor, %{})
    end
  end

  describe "crash_settings" do
    test "defaults, update, limits for the edge, validation and authz", c do
      assert {:ok, %{attachment_max_bytes: @mib20, minidump_max_bytes: @mib100}} =
               Ops.run("crash_settings.get", c.viewer, %{"env_id" => c.env.id})

      assert {:ok, %{attachment_max_bytes: 5, minidump_max_bytes: @mib100}} =
               Ops.run("crash_settings.update", c.owner, %{
                 "env_id" => c.env.id,
                 "attachment_max_bytes" => 5
               })

      assert Settings.limits(c.env.id) == %{attachment: 5, minidump: 100 * @mib}
      assert Settings.limits(c.other.id) == %{attachment: 20 * @mib, minidump: 100 * @mib}
      assert [%{op: "crash_settings.update"}] = Repo.all(Entry)

      # stored under "crashes" in the env settings JSON, beside the other settings
      env = Tenancy.get_environment(c.env.id)
      assert env.settings["crashes"]["attachment_max_bytes"] == 5

      assert {:error, %Error{code: :invalid_input}} =
               Ops.run("crash_settings.update", c.owner, %{
                 "env_id" => c.env.id,
                 "minidump_max_bytes" => 101 * @mib
               })

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("crash_settings.update", c.viewer, %{
                 "env_id" => c.env.id,
                 "attachment_max_bytes" => 1
               })
    end
  end

  describe "spool" do
    test "the janitor sweep deletes files past the retention and frees the cap" do
      old = spooled("att_old", 100, 7200)
      new = spooled("att_new", 30, 10)
      assert Spool.used() == 130

      ref = make_ref()
      me = self()

      :telemetry.attach(
        {__MODULE__, ref},
        [:ket, :crashes, :spool],
        fn _, m, _, _ -> send(me, {ref, m}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

      assert Spool.sweep(3600) == %{deleted: 1, bytes: 100}
      refute File.exists?(old)
      assert File.exists?(new)
      assert Spool.used() == 30
      assert_received {^ref, %{bytes: 30, files: 1}}

      assert %{files: 1, used_bytes: 30, oldest_file_at: %DateTime{}} = Spool.status()
    end

    test "bytes are counted as written: a request killed mid-upload leaves no phantom reservation" do
      Application.put_env(
        :ket,
        :ingest,
        Keyword.put(Application.get_env(:ket, :ingest), :crash_spool_max_bytes, 1000)
      )

      assert Spool.open(%{"length" => 1001}) == :drop
      assert {:ok, h} = Spool.open(%{"length" => 1000})
      assert Spool.used() == 0
      assert {:ok, h} = Spool.write(h, "0123456789")
      assert Spool.used() == 10

      # the request process dies here (no abort); the janitor later frees exactly what is on disk
      :file.close(h.fd)
      assert Spool.sweep(0, System.os_time(:second) + 10) == %{deleted: 1, bytes: 10}
      assert Spool.used() == 0

      assert {:ok, h} = Spool.open(%{"length" => 1000})
      assert {:ok, h} = Spool.write(h, "abc")
      Spool.abort(h)
      assert Spool.used() == 0
    end

    test "crashes.spool_status lists every edge node; org owner/admin only", c do
      spooled("att_a", 10, 5)
      :ok = Ket.Cluster.join(:edge)

      assert {:ok, %{nodes: nodes}} =
               Ops.run("crashes.spool_status", c.owner, %{"org_id" => c.org.id})

      me = Atom.to_string(node())
      assert [%{node: ^me, files: 1, used_bytes: 10}] = Enum.filter(nodes, &(&1.node == me))

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("crashes.spool_status", c.viewer, %{"org_id" => c.org.id})
    end
  end
end
