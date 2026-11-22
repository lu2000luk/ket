defmodule Ket.Connectors.CredentialsTest do
  # Connector credentials at rest and in use (03 §11, §12.4, 01 §13, #53): Vault envelopes, secret refs resolved
  # per environment, pools retired on a secret change, log redaction through the bridge, sealing of plaintext rows
  # and keyring rotation with vault.status / vault.rewrap. Node-global app env, Oban and pools: not async.
  use Ket.RepoCase, async: false
  @moduletag :capture_log

  alias Ket.{Connectors, Ops, Secrets, Vault}
  alias Ket.Connectors.{EnvConfig, Pool}
  alias Ket.Connectors.Jobs.Rewrap
  alias Ket.Scripts.Bridge.AppDb
  alias Ket.Test.{ConnectorsFixture, FakeRedis}

  @test_key {"test", :binary.copy(<<9>>, 32)}
  @k2 {"k2", :binary.copy(<<2>>, 32)}

  setup do
    c = ConnectorsFixture.tenancy()
    on_exit(ConnectorsFixture.allow_hosts())
    old = Application.get_env(:ket, Vault)
    on_exit(fn -> Application.put_env(:ket, Vault, old) end)
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    redis = FakeRedis.start(password: "pw-one-111")
    on_exit(fn -> FakeRedis.stop(redis) end)
    FakeRedis.put(redis, "k", "v")

    {:ok, _} =
      Ops.run("connectors.create", c.admin, %{project_id: c.project, name: "cache", kind: "redis"})

    Map.merge(c, %{redis: redis, t: %{org_id: c.org, project_id: c.project}})
  end

  defp configure(c, creds, env \\ nil),
    do:
      Ops.run("connectors.configure", c.admin, %{
        env_id: env || c.env,
        id: "cache",
        settings: %{"host" => "127.0.0.1", "port" => c.redis.port},
        credentials: creds
      })

  defp q(c, env \\ nil),
    do:
      Connectors.query(
        %{org_id: c.org, project_id: c.project, env_id: env || c.env},
        "cache",
        "get",
        %{"args" => ["k"]}
      )

  defp config(c, env \\ nil) do
    {:ok, cnn} = Connectors.get(%{project_id: c.project}, "cache")
    {cnn, Connectors.config(cnn, env || c.env)}
  end

  defp ref(name), do: "https://ket-secret.invalid/" <> name
  defp password(c, pw), do: Agent.update(c.redis.store, &%{&1 | password: pw})

  test "credentials are stored as a Vault envelope, never in plaintext", c do
    {:ok, e} = configure(c, %{"password" => "pw-one-111"})
    assert e.has_credentials

    {_cnn, row} = config(c)
    assert %EnvConfig{legacy_credentials: nil, kid: "test", credentials_enc: ct} = row
    refute ct =~ "pw-one-111"
    assert Connectors.credentials(row) == {:ok, %{"password" => "pw-one-111"}}

    raw = Repo.query!("SELECT credentials, credentials_enc FROM connector_env_configs").rows
    refute inspect(raw) =~ "pw-one-111"
    assert {:ok, "v"} = q(c)

    # the envelope is bound to its row: copied to another environment it does not open
    {:ok, _} = configure(c, %{}, c.staging)
    {cnn, stg} = config(c, c.staging)

    Repo.update_all(
      from(x in EnvConfig, where: x.connector_id == ^cnn.id and x.env_id == ^stg.env_id),
      set: [credentials_enc: ct, kid: "test"]
    )

    {_, stg} = config(c, c.staging)
    assert {:error, %{code: :unavailable}} = Connectors.credentials(stg)

    # without a keyring credentials cannot be stored (a config without them still can)
    Application.put_env(:ket, Vault, keys: [])
    assert {:error, %{code: :unavailable}} = configure(c, %{"password" => "other-pw-9"})
    assert {:ok, %{has_credentials: false}} = configure(c, %{}, c.staging)
  end

  test "secret refs resolve to the environment's value; a secret change retires the pool", c do
    {:ok, _} =
      Secrets.create(
        c.t,
        %{name: "REDIS_PW", values: %{c.env => "pw-one-111", c.staging => "staging-pw"}},
        "t"
      )

    {:ok, _} = configure(c, %{"password" => ref("REDIS_PW")})
    assert {:ok, "v"} = q(c)

    {cnn, e} = config(c)
    key = {cnn.id, e.env_id, e.version}
    %{pid: pid} = Pool.lookup(key)
    mon = Process.monitor(pid)

    # rotation: the pool with the old value leaves the registry, the next call authenticates with the new one
    password(c, "pw-two-222")
    {:ok, _, _} = Secrets.rotate(c.project, "REDIS_PW", c.env, "pw-two-222", "t")
    assert_receive {:DOWN, ^mon, :process, ^pid, _}
    assert Pool.lookup(key) == nil
    assert {:ok, "v"} = q(c)
    assert %{pid: new} = Pool.lookup(key)
    assert new != pid

    # staging resolves the same ref to its own value
    {:ok, _} = configure(c, %{"password" => ref("REDIS_PW")}, c.staging)

    # (production's value would authenticate)
    assert {:error, %{message: message}} = q(c, c.staging)
    refute message =~ "staging-pw"

    # an unknown secret is not_found (reason secret), also for connectors.test
    {:ok, _} = configure(c, %{"password" => ref("NOPE")})
    assert {:error, %{code: :not_found, details: %{reason: "secret"}}} = q(c)

    assert {:ok, %{ok: false, error: "secret NOPE has no value" <> _}} =
             Ops.run("connectors.test", c.admin, %{env_id: c.env, id: "cache"})
  end

  defmodule NullDriver do
    @moduledoc false
    def start(_cfg), do: {:ok, :handle}
    def stop(_handle), do: :ok
  end

  test "a pool whose secret rotates while it starts still retires", c do
    key = {"cnn_race", c.env, 1}

    # the values were read, then a rotation commits and broadcasts before the pool has registered
    resolve = fn ->
      Phoenix.PubSub.broadcast(Ket.PubSub, Secrets.topic(), {:secrets_changed, c.project})
      {:ok, %{secrets: %{"REDIS_PW" => "pw-one-111"}, watch_secrets: c.project}}
    end

    assert {:ok, %{pid: pid}} = Pool.checkout(key, NullDriver, resolve, fn m, _ -> m end)
    mon = Process.monitor(pid)
    assert_receive {:DOWN, ^mon, :process, ^pid, _}, 5_000
    assert Pool.lookup(key) == nil
  end

  test "secret refs need secrets:reveal and a human caller", c do
    {:ok, _} = Secrets.create(c.t, %{name: "REDIS_PW", values: %{c.staging => "staging-pw"}}, "t")
    mem = Repo.insert!(%Ket.Tenancy.Member{email: "dev@b.c"})

    Repo.insert!(%Ket.Tenancy.ProjectGrant{
      project_id: c.project,
      member_id: mem.id,
      role: "developer"
    })

    dev = %Ket.Actor{kind: :member, id: mem.id, org_id: c.org}
    agent = %Ket.Actor{kind: :agent, id: "agt_x", org_id: c.org, on_behalf_of: c.member}

    run = fn actor, extra ->
      input = %{env_id: c.staging, id: "cache", settings: %{"host" => "127.0.0.1", "port" => 1}}
      Ops.run("connectors.configure", actor, Map.merge(input, extra))
    end

    # a developer has connectors:write but not secrets:reveal
    assert {:error, %{code: :forbidden, details: %{reason: "secret_refs"}}} =
             run.(dev, %{credentials: %{"password" => ref("REDIS_PW")}})

    assert {:ok, _} = run.(dev, %{credentials: %{"password" => "literal-pw"}})

    # an admin may; afterwards neither the developer nor an agent can repoint it (the stored refs would follow)
    {:ok, _} = configure(c, %{"password" => ref("REDIS_PW")}, c.staging)
    assert {:error, %{code: :forbidden, details: %{reason: "secret_refs"}}} = run.(dev, %{})
    assert {:error, %{code: :forbidden, details: %{reason: "secret_refs"}}} = run.(agent, %{})
  end

  test "an invocation keeps every value a secret had for its log redaction" do
    start_supervised!(Ket.Scripts.Bridge.Registry)
    inv = Ket.ID.generate("inv")
    call = %{inv: inv}
    Ket.Scripts.Bridge.Secrets.track(call, %{"DB_PW" => "old-value-1"})
    Ket.Scripts.Bridge.Secrets.track(call, %{"DB_PW" => "new-value-2"})

    assert Ket.Scripts.Bridge.Secrets.scrub(inv, "old-value-1 new-value-2") ==
             "[secret:DB_PW] [secret:DB_PW]"
  end

  test "the bridge records credential plaintexts for the invocation's log redaction", c do
    {:ok, _} = Secrets.create(c.t, %{name: "REDIS_PW", values: %{c.env => "pw-one-111"}}, "t")

    {:ok, _} =
      configure(c, %{"username" => "default", "password" => ref("REDIS_PW"), "x" => "literal-77"})

    start_supervised!(Ket.Scripts.Bridge.Registry)
    inv = Ket.ID.generate("inv")

    call = %{
      inv: inv,
      org_id: c.org,
      project_id: c.project,
      env_id: c.env,
      capabilities: ["connectors:read"],
      deadline_mono_ms: System.monotonic_time(:millisecond) + 5_000
    }

    Agent.update(c.redis.store, &%{&1 | username: "default"})

    assert {:ok, "v"} =
             AppDb.query(call, %{
               "connector" => "cache",
               "kind_op" => "get",
               "payload" => %{"args" => ["k"]}
             })

    assert Ket.Scripts.Bridge.Secrets.scrub(inv, "auth pw-one-111 literal-77 as default") ==
             "auth [secret:REDIS_PW] [secret:cache.x] as default"
  end

  test "plaintext rows from before the vault are read, then sealed by the rewrap job", c do
    {:ok, _} = configure(c, %{"password" => "pw-one-111"})
    {cnn, _} = config(c)

    Repo.update_all(from(x in EnvConfig, where: x.connector_id == ^cnn.id),
      set: [credentials_enc: nil, kid: nil, legacy_credentials: %{"password" => "pw-one-111"}]
    )

    {_, legacy} = config(c)
    assert Connectors.credentials(legacy) == {:ok, %{"password" => "pw-one-111"}}
    assert Connectors.unsealed_count() == 1
    assert {:ok, %{unsealed: 1, rewrap_pending: 1}} = status(c)

    assert :ok = Rewrap.perform(%Oban.Job{args: %{}})
    {_, sealed} = config(c)
    assert %{legacy_credentials: nil, kid: "test"} = sealed
    assert Connectors.credentials(sealed) == {:ok, %{"password" => "pw-one-111"}}
    assert {:ok, %{unsealed: 0, rewrap_pending: 0}} = status(c)
    assert {:ok, "v"} = q(c)
  end

  test "keyring rotation: prepend a key, vault.rewrap, drop the old key", c do
    {:ok, _} = configure(c, %{"password" => "pw-one-111"})
    {:ok, _} = Secrets.create(c.t, %{name: "S", values: %{c.env => "secret-v1"}}, "t")

    Application.put_env(:ket, Vault, keys: [@k2, @test_key])

    assert {:ok, %{rewrap_pending: 2, kids: [%{kid: "test", values: 2, current: false}]}} =
             status(c)

    assert {:ok, %{job_id: _, connectors_job_id: _, rewrap_pending: 2}} =
             Ops.run("vault.rewrap", owner(c), %{org_id: c.org})

    assert %{rewrapped: 1, remaining: 0} =
             Rewrap.run(%{rewrapped: 0, sealed: 0, failed: 0, remaining: 0})

    Ket.Secrets.Jobs.Rewrap.perform(%Oban.Job{args: %{}})

    assert {:ok, %{rewrap_pending: 0, kids: [%{kid: "k2", values: 2, current: true}]}} =
             status(c)

    # the old key is gone: everything still opens
    Application.put_env(:ket, Vault, keys: [@k2])
    {_, e} = config(c)
    assert Connectors.credentials(e) == {:ok, %{"password" => "pw-one-111"}}
    assert {:ok, %{unreadable: 0}} = status(c)
  end

  defp status(c), do: Ops.run("vault.status", owner(c), %{org_id: c.org})

  defp owner(c) do
    mem = Repo.insert!(%Ket.Tenancy.Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Ket.Tenancy.Membership{org_id: c.org, member_id: mem.id, role: "owner"})
    %Ket.Actor{kind: :member, id: mem.id, org_id: c.org, request_id: "req-1"}
  end
end
