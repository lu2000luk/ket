defmodule Ket.Accounts.TwoFactorTest do
  # 08 §2.8 (#126): TOTP enrolment, sign-in with a code or a recovery code, replay protection, rate limits and the
  # org's required 2FA. Shares the login limiter: not async.
  use Ket.RepoCase, async: false

  alias Ket.Accounts.{Limiter, TOTP, TwoFactor}
  alias Ket.Tenancy
  alias Ket.Tenancy.{Member, Membership}

  @pw "correct horse battery"

  setup do
    Limiter.reset()
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})

    m =
      Repo.insert!(%Member{
        email: "dev@example.com",
        name: "Dev",
        password_hash: Argon2.hash_pwd_salt(@pw)
      })

    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "admin"})
    %{org: org, member: m}
  end

  defp req(method, path, body, headers \\ []) do
    conn =
      if body,
        do:
          Plug.Test.conn(method, path, Jason.encode!(body))
          |> Plug.Conn.put_req_header("content-type", "application/json"),
        else: Plug.Test.conn(method, path)

    conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)

  defp login(extra \\ %{}) do
    req(:post, "/api/v1/session", Map.merge(%{email: "dev@example.com", password: @pw}, extra))
  end

  defp session(conn) do
    assert conn.status == 200, conn.resp_body

    [
      {"cookie", "ket_session=" <> conn.resp_cookies["ket_session"].value},
      {"x-ket-csrf", body(conn)["csrf_token"]}
    ]
  end

  # enrols through the API like the account page: setup, then a code of the new key
  defp enrol(h) do
    setup = req(:post, "/api/v1/me/2fa/setup", %{}, h)
    assert setup.status == 200, setup.resp_body
    %{"secret" => b32, "uri" => uri, "enrollment" => enrollment} = body(setup)
    secret = Base.decode32!(b32, padding: false)
    assert "otpauth://totp/Ket:dev%40example.com?" <> q = uri

    assert %{"secret" => ^b32, "issuer" => "Ket", "digits" => "6", "period" => "30"} =
             URI.decode_query(q)

    assert req(:post, "/api/v1/me/2fa/enable", %{enrollment: enrollment, code: "000000x"}, h).status ==
             401

    done =
      req(
        :post,
        "/api/v1/me/2fa/enable",
        %{enrollment: enrollment, code: TOTP.code(secret, TOTP.step())},
        h
      )

    assert done.status == 200, done.resp_body
    {secret, body(done)["recovery_codes"]}
  end

  test "RFC 6238 SHA-1 vectors" do
    secret = "12345678901234567890"

    for {t, code} <- [
          {59, "94287082"},
          {1_111_111_109, "07081804"},
          {1_234_567_890, "89005924"},
          {2_000_000_000, "69279037"}
        ] do
      assert TOTP.code(secret, TOTP.step(t), 8) == code
    end

    s = TOTP.step(1_234_567_890)
    assert TOTP.match(secret, TOTP.code(secret, s - 1), s) == s - 1
    assert TOTP.match(secret, TOTP.code(secret, s + 1), s) == s + 1
    assert TOTP.match(secret, TOTP.code(secret, s - 2), s) == nil
    assert TOTP.match(secret, "12345", s) == nil
  end

  test "enrol, then sign in with a code once per step or a recovery code once", c do
    h = session(login())
    {secret, codes} = enrol(h)
    assert length(codes) == 10 and Enum.all?(codes, &(&1 =~ ~r/\A[a-z0-9]{5}-[a-z0-9]{5}\z/))

    m = Repo.get!(Member, c.member.id)
    assert TwoFactor.enabled?(m) and m.totp_enabled_at
    # the key is sealed in the vault, never stored as is
    refute m.totp_secret == secret

    assert %{"two_factor" => %{"enabled" => true, "recovery_codes_left" => 10}} =
             body(req(:get, "/api/v1/me", nil, h))

    assert login().status == 401 and body(login())["code"] == "totp_required"
    assert body(login(%{code: "000000"}))["code"] == "invalid_totp"

    # the enrolment code was used: replaying it fails
    assert body(login(%{code: TOTP.code(secret, TOTP.step())}))["code"] == "invalid_totp"
    next = TOTP.code(secret, TOTP.step() + 1)
    assert login(%{code: next}).status == 200
    assert login(%{code: next}).status == 401

    [rc | _] = codes
    assert login(%{recovery_code: String.upcase(rc)}).status == 200
    assert body(login(%{recovery_code: rc}))["code"] == "invalid_totp"
    assert TwoFactor.status(Repo.get!(Member, c.member.id)).recovery_codes_left == 9

    # new codes replace the old ones
    regen = req(:post, "/api/v1/me/2fa/recovery-codes", %{}, h)
    [new | _] = body(regen)["recovery_codes"]
    assert login(%{recovery_code: Enum.at(codes, 1)}).status == 401
    assert login(%{recovery_code: new}).status == 200

    # turning it off needs a current factor
    assert req(:post, "/api/v1/me/2fa/disable", %{code: "000000"}, h).status == 401

    assert req(
             :post,
             "/api/v1/me/2fa/disable",
             %{recovery_code: Enum.at(body(regen)["recovery_codes"], 1)},
             h
           ).status == 204

    refute TwoFactor.enabled?(Repo.get!(Member, c.member.id))
    assert login().status == 200
    assert Repo.aggregate(from(r in "member_recovery_codes"), :count) == 0
  end

  test "second-factor guesses are rate limited", c do
    h = session(login())
    _ = enrol(h)
    _ = c

    statuses = for _ <- 1..12, do: login(%{code: "000000"}).status
    assert 429 in statuses
  end

  test "second-factor failures are capped per account across ips" do
    fail = fn -> {:error, :invalid} end

    for i <- 1..20,
        do: assert({:error, :invalid} = Limiter.check("10.0.0.#{i}", "2fa:x@example.com", fail))

    assert {:error, :rate_limited} =
             Limiter.check("10.0.1.1", "2fa:X@example.com", fn -> {:ok, 1} end)

    # password checks keep the per (ip, email) and per ip rules only
    for i <- 1..21,
        do: assert({:error, :invalid} = Limiter.check("10.0.2.#{i}", "x@example.com", fail))
  end

  test "an enrolment token is bound to its member and setup needs sudo", c do
    h = session(login())
    {:ok, %{enrollment: e}} = TwoFactor.setup(c.member)
    other = Repo.insert!(%Member{email: "o@example.com", name: "O"})
    assert {:error, %{code: :invalid_input}} = TwoFactor.enable(other, e, "123456")

    Repo.update_all(from(s in Ket.Accounts.Session), set: [sudo_at: nil])
    assert body(req(:post, "/api/v1/me/2fa/setup", %{}, h))["code"] == "reauth_required"
  end

  test "an org that requires 2FA refuses members without it until they turn it on", c do
    h = session(login())
    path = "/api/v1/orgs/#{c.org.id}/security"
    assert req(:get, path, nil, h).status == 200

    c.org
    |> Ecto.Changeset.change(settings: %{"security" => %{"require_2fa" => true}})
    |> Repo.update!()

    gated = req(:get, path, nil, h)
    assert gated.status == 403
    assert %{"code" => "two_factor_required", "details" => %{"org_slug" => "acme"}} = body(gated)
    # the account pages stay reachable to turn it on
    assert %{
             "two_factor" => %{"required_by" => ["acme"]},
             "org_gates" => %{"acme" => "two_factor_required"}
           } =
             body(req(:get, "/api/v1/me", nil, h))

    {_secret, _codes} = enrol(h)
    assert req(:get, path, nil, h).status == 200
  end
end
