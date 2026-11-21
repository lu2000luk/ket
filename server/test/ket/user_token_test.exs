defmodule Ket.UserTokenTest do
  # telemetry handlers are global and the reload test replaces the whole identity table: not async
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Ket.Fixtures.UserToken
  alias Ket.{Keys, Tenancy}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    env = env(prj, "prod")
    other = env(prj, "staging")

    test = self()

    :telemetry.attach(
      "user-token-test",
      [:ket, :identity, :token_invalid],
      fn _, %{count: 1}, %{reason: r}, _ -> send(test, {:invalid, r}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("user-token-test") end)
    %{env: env, other: other, prj: prj}
  end

  defp env(prj, slug) do
    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: :production})

    env
  end

  defp verify(env, token), do: Keys.verify_user_token(env.id, token)

  defp invalid(env, token) do
    assert {:error, reason} = verify(env, token)
    assert_received {:invalid, ^reason}
    reason
  end

  test "a valid token proves its sub", %{env: env} do
    assert verify(env, UserToken.mint(env, "user_1")) == {:ok, "user_1"}
    # kid in the claims (the 01 §4.7 layout) or absent: the active secrets are tried
    assert verify(env, UserToken.mint(env, "user_1", kid_in: :claims)) == {:ok, "user_1"}
    assert verify(env, UserToken.mint(env, "user_1", kid_in: :none)) == {:ok, "user_1"}
    refute_received {:invalid, _}
  end

  test "expiry, future iat and lifetime, with 60 s leeway", %{env: env} do
    now = System.os_time(:second)

    assert invalid(env, UserToken.mint(env, "u", now: now - 7200, ttl: 3600)) == :expired
    # just expired but inside the leeway
    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", now: now - 3630, ttl: 3600))
    assert invalid(env, UserToken.mint(env, "u", now: now + 600)) == :not_yet_valid
    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", now: now + 30))
    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", ttl: 7 * 86_400))
    assert invalid(env, UserToken.mint(env, "u", ttl: 7 * 86_400 + 1)) == :ttl_too_long
    assert invalid(env, UserToken.mint(env, "u", ttl: 0)) == :bad_claims
  end

  test "float NumericDates are floored; nbf is honoured; crit is refused", %{env: env} do
    now = System.os_time(:second)
    floats = %{"iat" => now + 0.5, "exp" => (now + 3600) * 1.0}
    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", claims: floats))
    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", claims: %{"nbf" => now - 10}))
    assert invalid(env, UserToken.mint(env, "u", claims: %{"nbf" => now + 600})) == :not_yet_valid
    assert invalid(env, UserToken.mint(env, "u", claims: %{"nbf" => "now"})) == :bad_claims
    assert invalid(env, UserToken.mint(env, "u", header: %{"crit" => ["exp"]})) == :malformed
  end

  test "bad signature, wrong alg, malformed, bad claims", %{env: env} do
    token = UserToken.mint(env, "u")
    [h, p, s] = String.split(token, ".")
    other_sig = String.split(UserToken.mint(env, "v"), ".") |> List.last()

    assert invalid(env, Enum.join([h, p, other_sig], ".")) == :bad_signature

    forged = Base.url_encode64(~s({"sub":"victim","env":"#{env.id}"}), padding: false)
    assert invalid(env, Enum.join([h, forged, s], ".")) == :bad_signature

    assert invalid(env, UserToken.mint(env, "u", header: %{"alg" => "none"})) == :bad_alg
    assert invalid(env, UserToken.mint(env, "u", header: %{"alg" => "HS512"})) == :bad_alg
    assert invalid(env, UserToken.mint(env, "u", header: %{"kid" => "nope"})) == :unknown_kid
    assert invalid(env, UserToken.mint(env, "")) == :bad_claims
    assert invalid(env, UserToken.mint(env, String.duplicate("u", 201))) == :bad_claims
    assert invalid(env, UserToken.mint(env, "u", claims: %{"exp" => "soon"})) == :bad_claims

    for t <- ["", "a.b", "a.b.c", h <> "." <> p <> ".", String.duplicate("a", 4097), nil, 7],
        do: assert(invalid(env, t) == :malformed)
  end

  test "a token of another env does not verify", %{env: env, other: other} do
    # signed with the other env's secret
    assert invalid(env, UserToken.mint(other, "u", kid_in: :none)) == :bad_signature
    # signed with this env's secret but claiming the other env
    assert invalid(env, UserToken.mint(env, "u", claims: %{"env" => other.id})) == :wrong_env
    assert invalid(%{id: "env_unknown"}, "x.y.z") == :unknown_env
  end

  test "rotation keeps the previous secret valid until the next rotation", %{env: env} do
    old = hd(env.identity_secrets)
    {:ok, env, new} = Tenancy.rotate_identity_secret(env)
    assert Enum.map(env.identity_secrets, & &1["kid"]) == [new["kid"], old["kid"]]

    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", secret: old))
    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", secret: new))

    {:ok, env, newer} = Tenancy.rotate_identity_secret(env)
    assert Enum.map(env.identity_secrets, & &1["kid"]) == [newer["kid"], new["kid"]]
    assert invalid(env, UserToken.mint(env, "u", secret: old)) == :unknown_kid
    assert invalid(env, UserToken.mint(env, "u", secret: old, kid_in: :none)) == :bad_signature
    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", secret: new))
  end

  test "rotation reads the stored secrets, not the caller's stale struct", %{env: env} do
    {:ok, _, a} = Tenancy.rotate_identity_secret(env)
    # same pre-rotation struct (a concurrent or double-clicked rotation): a stays the grace secret
    {:ok, env, b} = Tenancy.rotate_identity_secret(env)
    assert Enum.map(env.identity_secrets, & &1["kid"]) == [b["kid"], a["kid"]]
    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", secret: a))
  end

  test "an older identity broadcast never replaces a newer row", %{env: env} do
    {:ok, env, new} = Tenancy.rotate_identity_secret(env)
    stale = {env.id, [{"old", "s"}], true, env.config_version - 1}
    Keys.Cache.apply_change({:identity, stale})
    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u", secret: new))
  end

  test "user_identity/2 and verified?/3 for later pk endpoints", %{env: env} do
    pk = %{kind: :pk, env_id: env.id}
    token = UserToken.mint(env, "user_1")

    assert Keys.user_identity(%{kind: :sk, env_id: env.id}, nil) == :trusted
    assert Keys.user_identity(pk, token) == {:ok, "user_1"}
    assert Keys.user_identity(pk, nil) == :unverified
    assert Keys.user_identity(pk, "junk") == :unverified

    assert Keys.verified?(pk, token, "user_1")
    refute Keys.verified?(pk, token, "victim")
    refute Keys.verified?(pk, nil, "user_1")
    assert Keys.verified?(%{kind: :sk, env_id: env.id}, nil, "victim")
  end

  test "require_verified_identity defaults on and follows the setting", %{env: env} do
    assert Keys.require_verified_identity?(env.id)
    {:ok, env} = Tenancy.set_require_verified_identity(env, false)
    refute Keys.require_verified_identity?(env.id)
    {:ok, _} = Tenancy.set_require_verified_identity(env, true)
    assert Keys.require_verified_identity?(env.id)
    # unknown env: fail closed
    assert Keys.require_verified_identity?("env_unknown")
  end

  test "a missed broadcast is repaired by a reload; deleted envs drop out", %{
    env: env,
    other: other
  } do
    if Repo.dialect() == :postgres, do: Sandbox.allow(Repo.impl(), self(), Keys.Cache)
    _ = :sys.get_state(Keys.Cache)
    :ets.delete(:ket_identity, env.id)
    assert {:error, :unknown_env} = verify(env, UserToken.mint(env, "u"))

    {:ok, _} = Tenancy.delete_environment(other)
    assert :ok = Keys.Cache.reload_now()

    assert {:ok, "u"} = verify(env, UserToken.mint(env, "u"))
    assert {:error, :unknown_env} = verify(other, UserToken.mint(other, "u"))
  end

  test "tokens and secrets never reach the log", %{env: env} do
    token = UserToken.mint(env, "u", header: %{"alg" => "none"})

    log =
      capture_log(fn ->
        verify(env, token)
        {:ok, env, secret} = Tenancy.rotate_identity_secret(env)
        send(self(), {:rotated, env, secret["secret"]})
        verify(env, UserToken.mint(env, "u"))
      end)

    assert_received {:rotated, env, secret}
    refute log =~ token
    refute log =~ secret
    # the schema field is redacted, so an inspected env (crash reports) carries no secret
    refute inspect(env) =~ secret
  end
end
