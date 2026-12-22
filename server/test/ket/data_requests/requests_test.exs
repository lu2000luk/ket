defmodule Ket.DataRequests.RequestsTest do
  # Data request forms end to end (14 §13-§21, roadmap #274) against a throwaway ClickHouse database and a fake SMTP
  # server: verified submissions become data subject requests with the jurisdiction's deadline, the opt-outs reach the
  # edge, exports go out behind a link and a code, erasures redact older submissions. ClickHouse only, as the DSR
  # store below it (`Ket.Compliance.DSRTest`).
  use Ket.AnalyticsCase, repo: true, backends: [:clickhouse]

  import Ket.Test.DataRequestsFixture

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Compliance.{DeleteBatcher, DSR, Jurisdictions, Subject, Suppression}
  alias Ket.Compliance.DSR.Request
  alias Ket.Compliance.Jobs.Deadline
  alias Ket.DataRequests.{Submission, Submissions}
  alias Ket.Events.PropertyDefinition
  alias Ket.Fixtures.UserToken
  alias Ket.QueryFixture, as: F

  @moduletag :tmp_dir
  @moduletag :capture_log
  @marketing 0x02

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{fx: fx, tmp_dir: dir} do
    {:ok, ch} = Ch.start_link(F.conn() ++ [database: fx.db])
    test = self()

    emit = fn env, events ->
      send(test, {:emit, env, events})
      {:ok, %{}}
    end

    Application.put_env(:ket, DSR, conn: ch, emit: emit)
    Application.put_env(:ket, Ket.Users, ch: ch)
    read = [conn: ch, database: fx.db, canon_fn: fx.canon]
    Application.put_env(:ket, Ket.DataRequests, read: read)
    on_exit(fn -> for m <- [DSR, Ket.Users], do: Application.delete_env(:ket, m) end)
    start(dir)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "Shop"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    %{
      ch: ch,
      env: env,
      org_id: org.id,
      project_id: prj.id,
      env_id: env.id,
      u: Ket.ID.derive_user(env.id, :app_user, "u_1"),
      admin: %Actor{kind: :system, id: "system", org_id: org.id}
    }
  end

  defp uuid(id, prefix), do: id |> Ket.ID.decode(prefix) |> elem(1) |> Ecto.UUID.cast!()

  # app user u_1 with the address ann@example.com and one event with a property tagged sensitive
  defp ann(c) do
    hash =
      :hmac
      |> :crypto.mac(:sha256, Subject.pii_key(c.env_id), "ann@example.com")
      |> Base.encode16(case: :lower)

    Ch.query!(c.ch, """
    INSERT INTO user_properties (env_id, user_id, key, value, value_type, version, is_deleted, ts, source_uuid)
    SELECT toUUID('#{uuid(c.env_id, "env")}'), toUUID('#{uuid(c.u, "usr")}'), k, v, 'string', 1, 0, now64(3),
      generateUUIDv4()
    FROM values('k String, v String', ('$email', '"#{hash}"'), ('religion', '"none"'), ('plan', '"pro"'))
    """)

    # `health%2Enote`: how the ingest writes the key `health.note` (json_type_escape_dots_in_keys)
    for {user, app} <- [{c.u, "u_1"}, {Ket.ID.derive_user(c.env_id, :app_user, "b_1"), "b_1"}] do
      Ch.query!(c.ch, """
      INSERT INTO events (env_id, ts, event, uuid, distinct_id, user_id, app_user_id, retention_days, received_at,
        properties)
      SELECT toUUID('#{uuid(c.env_id, "env")}'), now64(3), 'page', generateUUIDv4(), '#{app}',
        toUUID('#{uuid(user, "usr")}'), '#{app}', 30, now64(3), '{"religion":"none","health%2Enote":"x","plan":"pro"}'
      """)
    end

    :ok
  end

  defp op(c, name, input), do: Ops.run(name, c.admin, Map.put(input, :env_id, c.env_id))
  defp row, do: Repo.one!(from(s in Submission, order_by: [desc: s.id], limit: 1))
  defp run_dsr(id), do: :ok = DSR.resolve(id)

  defp confirm(mail) do
    conn = http(:post, "verify/" <> link(mail, "verify"))
    assert conn.status == 200, conn.resp_body
    json(conn)
  end

  test "an address confirmed by link files the request with its deadline; the export needs link and code",
       c do
    ann(c)
    form!(c, "privacy")

    assert {202,
            %{
              "status" => "check_email",
              "verify" => "link",
              "status_url" => nil,
              "submission" => id
            }} =
             submit("privacy", %{
               type: "access",
               jurisdiction: "ccpa",
               identity: %{email: "Ann@example.com"}
             })

    assert %{status: "unverified", contact_ok: false} = row()
    # nothing of the requester is readable in the row
    refute inspect(Repo.query!("SELECT * FROM dsr_submissions").rows) =~ "xample.com"

    drain()

    assert [%{to: "Ann@example.com", subject: "Confirm your privacy request to Shop"} = m] =
             mails()

    token = link(m, "verify")

    # mail scanners open links: a GET confirms nothing
    assert http(:get, "verify/" <> token).status == 200
    assert row().status == "unverified"

    assert %{"status_url" => url} = confirm(m)
    assert http(:post, "verify/" <> token).status == 200, "a second click answers the same"
    assert http(:post, "verify/" <> String.reverse(token)).status == 404

    drain()
    assert [%{subject: "We received your privacy request"}] = mails()
    s = row()
    assert %{id: ^id, status: "accepted", verified_via: ["email"], jurisdiction: "ccpa"} = s
    assert s.person_hash == Submissions.person_hash(c.env_id, c.u)

    r = Repo.get!(Request, s.dsr_id)
    assert %{type: "access", subject_kind: "email", jurisdiction: "ccpa", contact: "email"} = r
    assert r.submission_id == id and r.reference == id and r.requested_by == id
    assert DateTime.diff(r.deadline_at, s.inserted_at, :day) == 45

    status = "https://ket.example.com/p/v1/dsr/status/"
    assert String.starts_with?(url, status)
    path = "status/" <> String.replace_prefix(url, status, "")

    assert %{"state" => "processing", "type" => "access", "can_download" => false} =
             json(http(:get, path <> ".json"))

    run_dsr(r.id)
    :ok = DSR.export(r.id)
    drain()
    assert [ready, code] = Enum.sort_by(mails(), &(&1.text =~ "code is"))
    assert ready.text =~ "separate email" and not (ready.text =~ ~r/\b\d{6}\b/)
    download = "download/" <> link(ready, "download")

    assert %{status: 400} = http(:post, download, %{code: "000000"})
    assert %{"url" => "http" <> _} = json(http(:post, download, %{code: code(code)}))
    assert %{downloads: 1, closed_at: %DateTime{}} = row()
    assert %{"state" => "completed", "can_download" => true} = json(http(:get, path <> ".json"))

    assert Repo.exists?(from(a in Ket.Audit.Entry, where: a.op == "read:dsr.export_downloaded")) or
             Repo.exists?(from(a in Ket.Audit.Entry, where: a.op == "dsr.export_downloaded"))
  end

  test "a code confirms the address on the page; wrong ones run out", c do
    ann(c)
    form!(c, "privacy", %{verification: %{email: "code", code_attempts: 2}})
    ask = %{type: "object", jurisdiction: "gdpr", identity: %{email: "ann@example.com"}}

    assert {202, %{"verify" => "code", "submission" => id}} = submit("privacy", ask)
    drain()
    [m] = mails()
    verify = &http(:post, "acme/app/privacy/verify", %{submission: id, code: &1})

    assert verify.("12").status == 400
    assert %{"status" => "in_review"} = json(verify.(" #{code(m)} "))
    drain()
    assert row().status == "accepted"
    run_dsr(row().dsr_id)
    assert Suppression.drop?(c.env_id, System.os_time(:millisecond) + 60_000, nil, "u_1")

    assert {202, %{"submission" => id}} = submit("privacy", %{ask | type: "restrict"})
    drain()
    m = Enum.find(mails(), &(&1.text =~ "confirmation code"))
    wrong = if code(m) == "111111", do: "222222", else: "111111"

    for _ <- 1..2,
        do:
          assert(
            http(:post, "acme/app/privacy/verify", %{submission: id, code: wrong}).status == 400
          )

    assert http(:post, "acme/app/privacy/verify", %{submission: id, code: code(m)}).status == 400

    # a new code starts over
    assert http(:post, "acme/app/privacy/resend", %{submission: id}).status == 202
    drain()
    [m] = mails()
    assert http(:post, "acme/app/privacy/verify", %{submission: id, code: code(m)}).status == 200
  end

  test "opt_out_sale: no proof asked, the consent record and the suppression the edge honours",
       c do
    ann(c)

    form!(c, "privacy", %{
      fields: [
        %{key: "app_user_id", kind: "app_user_id", required: true},
        %{key: "email", kind: "email", required: true}
      ]
    })

    ask = %{
      type: "opt_out_sale",
      jurisdiction: "ccpa",
      identity: %{app_user_id: "u_1", email: "ann@example.com"}
    }

    assert {202, %{"status" => "received", "verify" => nil, "status_url" => "https://" <> _}} =
             submit("privacy", ask)

    drain()
    assert mails() == [], "an unproven address gets no mail"
    s = row()
    assert %{status: "accepted", verified_via: []} = s
    r = Repo.get!(Request, s.dsr_id)
    # 15 business days
    assert r.deadline_at == Jurisdictions.deadline("opt_out_sale", "ccpa", s.inserted_at) or
             abs(
               DateTime.diff(
                 r.deadline_at,
                 Jurisdictions.deadline("opt_out_sale", "ccpa", s.inserted_at)
               )
             ) <= 1

    run_dsr(r.id)
    assert Repo.get!(Request, r.id).status == "complete"
    env_id = c.env_id

    assert_received {:emit, ^env_id,
                     [
                       %{
                         "event" => "$consent",
                         "app_user_id" => "u_1",
                         "consent" => bits,
                         "properties" => p
                       }
                     ]}

    assert p == %{"purposes" => %{"marketing" => false}, "source" => "dsr"}
    assert Bitwise.band(bits, @marketing) == 0

    # the edge clears the marketing bit of what comes later, whatever the SDK says; others keep theirs
    ev = fn app ->
      {"page", 1, nil, app, nil, nil, 0xFF, nil, ~s({"gclid":"x","a":1}), nil, nil, [], [], true}
    end

    assert {[mine, other], 0} = Suppression.filter([ev.("u_1"), ev.("b_1")], c.env_id)
    assert Bitwise.band(elem(mine, 6), @marketing) == 0
    assert Jason.decode!(elem(mine, 8)) == %{"a" => 1}
    assert Jason.decode!(elem(mine, 9))["$marketing_opt_out"] == true
    assert other == ev.("b_1")
    assert Suppression.opted_out(c.env_id, [c.u, "usr_other"]) == MapSet.new([c.u])

    assert {:ok, %{status: "canceled"}} = op(c, "dsr.cancel", %{id: r.id})
    assert {[same], 0} = Suppression.filter([ev.("u_1")], c.env_id)
    assert same == ev.("u_1")
  end

  test "limit_sensitive erases the tagged properties, stored and new", c do
    ann(c)

    for {key, tags} <- [{"religion", ["special"]}, {"health.note", ["sensitive"]}, {"plan", []}],
        do:
          Repo.insert!(%PropertyDefinition{
            project_id: c.project_id,
            key: key,
            type: "string",
            tags: tags
          })

    assert {:ok, r} =
             op(c, "dsr.create", %{
               type: "limit_sensitive",
               jurisdiction: "ccpa",
               subject: %{app_user_id: "u_1"}
             })

    run_dsr(r.id)

    assert %{status: "complete", options: %{"properties" => 2, "rows_changed" => 2}} =
             Repo.get!(Request, r.id)

    props = fn app ->
      [[json]] =
        Ch.query!(
          c.ch,
          "SELECT toJSONString(properties) FROM events WHERE app_user_id = '#{app}' AND " <>
            "env_id = '#{uuid(c.env_id, "env")}'"
        ).rows

      json |> Jason.decode!() |> Map.keys() |> Enum.sort()
    end

    assert props.("u_1") == ["plan"]
    assert length(props.("b_1")) == 3

    assert Ch.query!(
             c.ch,
             "SELECT key FROM user_properties FINAL WHERE is_deleted = 0 AND " <>
               "env_id = '#{uuid(c.env_id, "env")}' ORDER BY key"
           ).rows == [
             ["$email"],
             ["plan"]
           ]

    ev =
      {"page", 1, nil, "u_1", nil, nil, 0xFF, nil,
       ~s({"religion":"x","health.note":1,"plan":"pro"}), nil, nil, [], [], true}

    assert {[kept], 0} = Suppression.filter([ev], c.env_id)
    assert Jason.decode!(elem(kept, 8)) == %{"plan" => "pro"}
  end

  test "an erasure waits for a member, then redacts the person's finished submissions", c do
    ann(c)
    form!(c, "privacy")
    old = %{type: "access", jurisdiction: "gdpr", identity: %{email: "ann@example.com"}}

    # an older one that ended, and one of somebody else
    {202, %{"submission" => first}} = submit("privacy", old)
    drain()
    [m] = mails()
    confirm(m)
    drain()
    run_dsr(row().dsr_id)
    :ok = DSR.export(row().dsr_id)
    drain()

    {202, %{"submission" => other}} =
      submit("privacy", put_in(old.identity.email, "bob@example.com"))

    {:ok, _} = op(c, "dsr_submissions.reject", %{id: other, reason: "test"})
    drain()
    mails()

    {202, %{"submission" => id}} = submit("privacy", %{old | type: "erase"})
    drain()
    [m] = mails()
    confirm(m)
    drain()
    mails()
    assert %{status: "verified", dsr_id: nil} = Repo.get!(Submission, id)

    assert {:ok, %{confirm: :always}} = Ops.fetch("dsr_submissions.accept")

    assert {:ok, %{status: "accepted", dsr_id: dsr_id}} =
             op(c, "dsr_submissions.accept", %{id: id})

    assert {:error, %{code: :conflict}} = op(c, "dsr_submissions.accept", %{id: id})
    drain()
    assert [%{subject: "We are working on your privacy request"}] = mails()

    run_dsr(dsr_id)
    Oban.drain_queue(queue: :compliance)
    {:ok, _} = DeleteBatcher.flush(c.env_id)
    assert Repo.get!(Request, dsr_id).status == "logically_complete"

    assert %{
             redacted_at: %DateTime{},
             identity_enc: nil,
             contact_email_enc: nil,
             request_type: "access"
           } =
             Repo.get!(Submission, first)

    assert %{redacted_at: nil} = Repo.get!(Submission, other)
    # the one being answered keeps its address until the answer is out
    assert %{redacted_at: nil, contact_email_enc: ct} = Repo.get!(Submission, id)
    assert is_binary(ct)
  end

  test "nobody found and identifiers of different people wait for a member; both look the same outside",
       c do
    ann(c)

    form!(c, "privacy", %{
      fields: [
        %{key: "email", kind: "email", required: true},
        %{key: "app_user_id", kind: "app_user_id"}
      ]
    })

    states =
      for identity <- [
            %{email: "nobody@example.com"},
            %{email: "nobody@example.org", app_user_id: "u_1"}
          ] do
        {202, body} =
          submit("privacy", %{type: "access", jurisdiction: "gdpr", identity: identity})

        drain()
        [m] = mails()
        %{"status_url" => url} = confirm(m)
        drain()
        assert [%{subject: "We received your privacy request"}] = mails()
        state = json(http(:get, "status/" <> List.last(String.split(url, "/")) <> ".json"))
        {Map.delete(body, "submission"), Map.drop(state, ["submitted_at", "deadline_at"])}
      end

    assert [same, same] = states
    assert {:ok, %{submissions: rows}} = op(c, "dsr_submissions.list", %{})
    assert Enum.sort(Enum.map(rows, & &1.status)) == ["needs_review", "verified"]
    assert {:ok, %{submissions: ^rows}} = op(c, "dsr_submissions.list", %{undecided: true})

    # a member may still answer for nobody: "no data" is told only then
    id = Enum.find(rows, &(&1.status == "verified")).id
    {:ok, %{dsr_id: dsr}} = op(c, "dsr_submissions.accept", %{id: id})
    assert {:ok, %{submissions: [_]}} = op(c, "dsr_submissions.list", %{undecided: true})
    run_dsr(dsr)
    drain()
    assert Enum.any?(mails(), &(&1.text =~ "found no personal data"))
    assert %{status: "complete", options: %{"no_data" => true}} = Repo.get!(Request, dsr)

    # the conflicting one needs the person named
    id = Enum.find(rows, &(&1.status == "needs_review")).id
    assert {:error, %{code: :conflict}} = op(c, "dsr_submissions.accept", %{id: id})

    assert {:ok, %{status: "accepted"}} =
             op(c, "dsr_submissions.accept", %{id: id, subject: %{app_user_id: "u_1"}})
  end

  test "an id or address nobody has is a conflict next to one somebody has", c do
    ann(c)

    form!(c, "privacy", %{
      verification: %{user_token: "optional"},
      fields: [
        %{key: "email", kind: "email", required: true},
        %{key: "app_user_id", kind: "app_user_id"}
      ]
    })

    ask = fn identity, more ->
      ask = Map.merge(%{type: "access", jurisdiction: "gdpr", identity: identity}, more)
      {202, _} = submit("privacy", ask)
      drain()
      [m] = mails()
      state = confirm(m)
      drain()
      mails()
      {row(), state["status"]}
    end

    # the own address and a guessed user id: the answer does not tell whether the id exists
    {known, state} = ask.(%{email: "ann@example.com", app_user_id: "b_1"}, %{})
    {unknown, ^state} = ask.(%{email: "ann@example.com", app_user_id: "ghost"}, %{})
    assert known.status == "needs_review" and unknown.status == "needs_review"
    assert Submissions.public_state(known) == Submissions.public_state(unknown)

    # somebody's session and an address that is not theirs: no export leaves by itself
    token = UserToken.mint(c.env, "u_1")
    {s, _} = ask.(%{email: "thief@example.com"}, %{user_token: token})
    assert %{status: "needs_review", dsr_id: nil, verified_via: ["user_token", "email"]} = s

    # spam by mistake: once accepted its requester is told again
    assert {:ok, _} = op(c, "dsr_submissions.mark_spam", %{id: s.id})
    accept = %{id: s.id, subject: %{app_user_id: "u_1"}}
    assert {:ok, %{status: "accepted"}} = op(c, "dsr_submissions.accept", accept)
    assert %{closed_at: nil} = Repo.reload(s)
  end

  test "a filing that fails is retried whole: nothing filed, one `received` message", c do
    ann(c)

    form!(c, "privacy", %{
      request_types: [%{type: "rectify", auto_create: true}],
      fields: [
        %{key: "email", kind: "email", required: true},
        %{key: "name", kind: "text", maps_to: "$name"}
      ]
    })

    config = Application.get_env(:ket, DSR)
    down = Keyword.put(config, :emit, fn _, _ -> {:error, :down} end)
    identity = %{email: "ann@example.com"}

    {202, %{"submission" => id}} =
      submit("privacy", %{
        type: "rectify",
        jurisdiction: "gdpr",
        identity: identity,
        answers: %{name: "Ann B."}
      })

    drain()
    [m] = mails()
    confirm(m)

    Application.put_env(:ket, DSR, down)
    for _ <- 1..2, do: assert({:error, %{code: :unavailable}} = Submissions.process(id))
    assert %{status: "verified", dsr_id: nil} = row()
    assert Repo.aggregate(Request, :count) == 0

    Application.put_env(:ket, DSR, config)
    drain()
    assert %{status: "accepted"} = row()
    assert [%{subject: "We received your privacy request"}] = mails()
  end

  test "a signed user token proves the user; a correction sets the mapped property", c do
    ann(c)

    form!(c, "privacy", %{
      request_types: [%{type: "rectify", auto_create: true}],
      verification: %{user_token: "optional"},
      fields: [
        %{key: "email", kind: "email", required: true},
        %{key: "name", kind: "text", maps_to: "$name"},
        %{key: "other", kind: "textarea"}
      ]
    })

    ask = %{type: "rectify", jurisdiction: "gdpr", identity: %{}, answers: %{name: "Ann B."}}
    assert {401, _} = submit("privacy", Map.put(ask, :user_token, "nope"))
    token = UserToken.mint(c.env, "u_1")
    assert {202, %{"verify" => nil}} = submit("privacy", Map.put(ask, :user_token, token))
    drain()

    assert %{status: "accepted", verified_via: ["user_token"]} = s = row()
    assert %{type: "rectify", options: options} = Repo.get!(Request, s.dsr_id)
    refute options["manual"]

    assert_received {:emit, _,
                     [
                       %{
                         "event" => "$set",
                         "app_user_id" => "u_1",
                         "set" => %{"$name" => "Ann B."}
                       }
                     ]}

    # what maps to nothing is a member's work
    ask = %{ask | answers: %{other: "My invoice address is wrong"}}
    assert {202, _} = submit("privacy", Map.put(ask, :user_token, token))
    drain()
    refute_received {:emit, _, _}
    dsr = row().dsr_id
    assert %{status: "received", options: %{"manual" => true}} = Repo.get!(Request, dsr)

    assert {:ok, %{status: "processing"}} =
             op(c, "dsr.update_status", %{id: dsr, status: "processing"})

    assert {:ok, %{status: "complete"}} =
             op(c, "dsr.update_status", %{id: dsr, status: "complete", note: "Fixed."})

    assert {:error, %{code: :conflict}} =
             op(c, "dsr.update_status", %{id: dsr, status: "rejected"})

    drain()
    assert %{closed_at: %DateTime{}} = row()
  end

  test "an open request tells its deadline 7 days before and at it, a finished one does not", c do
    ann(c)

    {:ok, r} =
      op(c, "dsr.create", %{type: "manual", subject: %{app_user_id: "u_1"}, reference: "T-1"})

    assert r.jurisdiction == "gdpr"

    jobs = Repo.all(from(j in Oban.Job, where: j.worker == "Ket.Compliance.Jobs.Deadline"))
    assert Enum.sort(Enum.map(jobs, & &1.args["stage"])) == ["due_soon", "overdue"]

    fire = fn ->
      for j <- jobs, do: assert(:ok = Deadline.perform(j))
      dispatched = from(j in Oban.Job, where: j.worker == "Ket.Webhooks.Dispatch")

      for %{args: %{"type" => "dsr.overdue"} = a} <- Repo.all(dispatched),
          do: a["object"]["stage"]
    end

    assert Enum.sort(fire.()) == ["due_soon", "overdue"]
    assert {:ok, %{status: "canceled"}} = op(c, "dsr.cancel", %{id: r.id})
    assert length(fire.()) == 2
  end
end
