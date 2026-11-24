defmodule Ket.AuditLogTest do
  # 06 §5.9: audit.list / audit.export, the daily hash-chain checkpoints and audit.verify, sensitive-read rows.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Audit.{Checkpoint, Entry, SensitiveRead}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, other} = Tenancy.create_org(%{slug: "other", name: "Other"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "production",
        name: "P",
        kind: :production
      })

    c = %{org: org, other: other, p: p, env: env}

    entries = [
      entry(c, "flags.update", ~U[2026-03-01 10:05:00.000000Z], %{"enabled" => [false, true]}),
      entry(c, "read:sql.query", ~U[2026-03-01 10:06:00.000000Z], %{"rows" => [nil, 3]}),
      entry(c, "scripts.deploy", ~U[2026-03-01 11:01:00.000000Z], %{},
        user_agent: "=HYPERLINK(1)"
      ),
      entry(c, "flags.create", ~U[2026-03-02 09:00:00.000000Z], %{"key" => [nil, "beta"]}),
      entry(%{c | org: other}, "flags.update", ~U[2026-03-01 10:00:00.000000Z], %{})
    ]

    Map.put(c, :entries, entries)
  end

  defp entry(c, op, at, changes, extra \\ []) do
    Repo.insert!(
      struct(
        %Entry{
          org_id: c.org.id,
          project_id: c.p.id,
          env_id: c.env.id,
          actor_kind: "member",
          actor_id: "mem_x",
          op: op,
          resource_type: op |> String.split(".") |> hd(),
          changes: changes,
          inserted_at: at
        },
        extra
      )
    )
  end

  defp member(c, role) do
    m = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org.id, member_id: m.id, role: role})
    %Actor{kind: :member, id: m.id, org_id: c.org.id, request_id: "req-1"}
  end

  test "audit.list: newest first, filters, pages; org admins only", c do
    owner = member(c, "owner")

    assert {:ok, %{entries: es, next: nil}} =
             Ops.run("audit.list", owner, %{"org_id" => c.org.id})

    assert Enum.map(es, & &1.op) == [
             "flags.create",
             "scripts.deploy",
             "read:sql.query",
             "flags.update"
           ]

    assert hd(es).changes == %{"key" => [nil, "beta"]}

    assert {:ok, %{entries: [%{op: "flags.create"}, %{op: "flags.update"}]}} =
             Ops.run("audit.list", owner, %{"org_id" => c.org.id, "op" => "flags.*"})

    assert {:ok, %{entries: [%{op: "read:sql.query"}]}} =
             Ops.run("audit.list", owner, %{"org_id" => c.org.id, "op" => "read:*"})

    assert {:ok, %{entries: [%{op: "scripts.deploy"}]}} =
             Ops.run("audit.list", owner, %{
               "org_id" => c.org.id,
               "from" => "2026-03-01T11:00:00Z",
               "to" => "2026-03-02T00:00:00Z"
             })

    assert {:ok, %{entries: [_, _], next: next}} =
             Ops.run("audit.list", owner, %{"org_id" => c.org.id, "limit" => 2})

    assert {:ok, %{entries: [%{op: "read:sql.query"}, %{op: "flags.update"}], next: nil}} =
             Ops.run("audit.list", owner, %{"org_id" => c.org.id, "limit" => 2, "after" => next})

    assert {:ok, %{entries: [_, _, _, _]}} =
             Ops.run("audit.list", owner, %{"org_id" => c.org.id, "env" => c.env.id})

    assert {:error, %{code: :invalid_input}} =
             Ops.run("audit.list", owner, %{"org_id" => c.org.id, "env" => "nope"})

    # a project developer cannot read the org's audit log
    dev = member(c, "member")
    Repo.insert!(%ProjectGrant{project_id: c.p.id, member_id: dev.id, role: "developer"})
    assert {:error, %{code: :forbidden}} = Ops.run("audit.list", dev, %{"org_id" => c.org.id})
  end

  test "audit.export: JSONL and CSV, formula cells defused, the export itself audited", c do
    owner = member(c, "owner")

    assert {:ok, %{format: "jsonl", rows: 4, content: jsonl, next: nil}} =
             Ops.run("audit.export", owner, %{"org_id" => c.org.id})

    lines = String.split(jsonl, "\n", trim: true)
    assert length(lines) == 4

    assert %{"op" => "flags.create", "at" => "2026-03-02T09:00:00.000000Z"} =
             Jason.decode!(hd(lines))

    assert {:ok, %{format: "csv", rows: 1, content: csv}} =
             Ops.run("audit.export", owner, %{
               "org_id" => c.org.id,
               "format" => "csv",
               "op" => "scripts.deploy"
             })

    [header, row] = String.split(csv, "\r\n", trim: true)
    assert header =~ "id,op,actor_kind"
    assert row =~ ",'=HYPERLINK(1),"

    assert [%{op: "read:audit.export"} | _] =
             exports = Repo.all(from e in Entry, where: e.op == "read:audit.export")

    # the audit row says which slice was exported
    assert Enum.any?(
             exports,
             &(get_in(&1.changes, ["params", Access.at(1), "op"]) == "scripts.deploy")
           )
  end

  test "checkpoints chain the days; verify finds changed entries and broken chains", c do
    assert [d1, d2] = Checkpoint.run(c.org.id, ~D[2026-03-02])

    assert {d1.day, d1.entry_count, d2.day, d2.entry_count} ==
             {~D[2026-03-01], 3, ~D[2026-03-02], 1}

    assert d1.prev_root_hash == String.duplicate("0", 64)
    assert d2.prev_root_hash == d1.root_hash

    # the root is the documented fold over the canonical entries in id order
    es = day_entries(c.org.id, ~D[2026-03-01])

    manual =
      Enum.reduce(es, <<0::256>>, fn e, acc ->
        :crypto.hash(:sha256, acc <> :crypto.hash(:sha256, Checkpoint.canonical(e)))
      end)

    assert Base.encode16(manual, case: :lower) == d1.root_hash
    assert Checkpoint.canonical(hd(es)) =~ ~s("actor_id":"mem_x","actor_kind":"member","changes":)

    # idempotent: nothing left to write
    assert Checkpoint.run(c.org.id, ~D[2026-03-02]) == []

    owner = member(c, "owner")
    params = %{"org_id" => c.org.id, "from" => "2026-02-28", "to" => "2026-03-02"}

    assert {:ok, %{ok: true, days: [%{day: "2026-03-01", status: "ok"}, %{status: "ok"}]}} =
             Ops.run("audit.verify", owner, params)

    assert {:ok, %{checkpoints: [%{day: "2026-03-01", entry_count: 3}, %{day: "2026-03-02"}]}} =
             Ops.run("audit.checkpoints", owner, params)

    # an entry rewritten after its checkpoint
    flag = hd(c.entries)

    Repo.update_all(from(e in Entry, where: e.id == ^flag.id),
      set: [changes: %{"enabled" => [true, false]}]
    )

    assert %{ok: false, days: [%{day: "2026-03-01", status: "mismatch"}, %{status: "ok"}]} =
             Checkpoint.verify(c.org.id, ~D[2026-03-01], ~D[2026-03-02])

    # an entry deleted, and a checkpoint removed to hide it
    Repo.delete_all(from e in Entry, where: e.id == ^flag.id)
    Repo.delete_all(from k in Checkpoint, where: k.day == ^~D[2026-03-01])

    assert %{
             ok: false,
             days: [
               %{day: "2026-03-01", status: "missing"},
               %{day: "2026-03-02", status: "chain_broken"}
             ]
           } = Checkpoint.verify(c.org.id, ~D[2026-03-01], ~D[2026-03-02])

    assert {:error, %{code: :invalid_input}} =
             Ops.run("audit.verify", owner, %{
               "org_id" => c.org.id,
               "from" => "2026-03-02",
               "to" => "2026-03-01"
             })
  end

  defp day_entries(org_id, day) do
    from = DateTime.new!(day, ~T[00:00:00.000000])
    to = DateTime.add(from, 86_400, :second)

    Repo.all(
      from e in Entry,
        where: e.org_id == ^org_id and e.inserted_at >= ^from and e.inserted_at < ^to,
        order_by: [asc: e.id]
    )
  end

  test "a day larger than one read page folds to the same root as the whole day", c do
    for i <- 1..1001,
        do: entry(c, "read:sql.query", DateTime.add(~U[2026-03-05 00:00:00.000000Z], i), %{})

    es = day_entries(c.org.id, ~D[2026-03-05])
    genesis = String.duplicate("0", 64)

    assert Checkpoint.fold(c.org.id, ~D[2026-03-05], genesis) ==
             {1001, Checkpoint.root(es, genesis)}
  end

  test "the daily job checkpoints every org with entries, from its first day to yesterday", c do
    {:ok, third} = Tenancy.create_org(%{slug: "third", name: "Third"})
    three_days_ago = DateTime.add(DateTime.utc_now(), -3 * 86_400, :second)
    entry(%{c | org: third}, "flags.update", three_days_ago, %{})

    assert :ok = Ket.Audit.Jobs.Checkpoint.perform(%Oban.Job{args: %{"org_id" => third.id}})
    today = Date.utc_today()

    assert [%{entry_count: 1} = first, %{entry_count: 0} = second, %{entry_count: 0} = last] =
             Checkpoint.list(third.id, Date.add(today, -30), today)

    assert first.day == DateTime.to_date(three_days_ago) and last.day == Date.add(today, -1)
    # an empty day keeps the root
    assert second.root_hash == first.root_hash and last.prev_root_hash == second.root_hash
    assert Checkpoint.list(c.org.id, ~D[2026-01-01], today) == []
  end

  @tag :capture_log
  test "sensitive reads outside an Op are read: rows", c do
    actor = %Actor{kind: :member, id: "mem_y", org_id: c.org.id, request_id: "req-9"}

    :ok =
      SensitiveRead.record(actor, "attachments.get", %{org_id: c.org.id, env_id: c.env.id}, %{
        resource_id: "att_1",
        ip: "203.0.113.1"
      })

    assert [
             %{
               op: "read:attachments.get",
               resource_type: "attachments",
               resource_id: "att_1",
               request_id: "req-9"
             }
           ] =
             Repo.all(from e in Entry, where: e.actor_id == "mem_y")

    # a key outside any org is skipped, a broken row never raises
    assert :ok = SensitiveRead.download("script-deps/abc", "tok", nil, nil)
    assert :ok = SensitiveRead.record(%{kind: :member, id: nil}, "x.y", %{org_id: c.org.id})
  end
end
