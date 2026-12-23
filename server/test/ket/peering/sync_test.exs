defmodule Ket.Peering.SyncTest do
  # Copies of a peer's data (21 §9.2, #412) on ClickHouse and DuckDB: an overlap and a backfill write each row once,
  # the reconcile finds an hour that differs, erasures follow the copy in both directions. The memory WAL is flushed
  # to the analytics tables between runs, as the batchers do.
  use Ket.AnalyticsCase, repo: true

  import Ket.Test.PeerWorld, except: [world: 0, world: 1, world: 2]

  alias Ket.Analytics.DuckDB.{Conn, Owner}
  alias Ket.Compliance.{DSR, Subject, Tombstones}
  alias Ket.Compliance.DSR.Request
  alias Ket.Integrations
  alias Ket.Integrations.Run
  alias Ket.Peering.{Remote, Sync}
  alias Ket.Test.{PeerInstance, PeerWorld}

  @moduletag :capture_log
  @hour 3_600_000
  @day 86_400_000

  setup_all do
    %{fx: PeerWorld.analytics()}
  end

  defp world(share \\ %{}, config \\ %{}) do
    config = Map.merge(%{"sync" => [%{"remote_env" => "shop/prod"}]}, config)
    c = PeerWorld.world(Map.merge(%{"pii" => "raw"}, share), config)
    Map.put(c, :now, System.os_time(:millisecond))
  end

  # one run as `Ket.Integrations.perform_run/1` makes it; what it wrote is stored
  defp sync(c, cursor \\ nil, kind \\ :sync, params \\ %{}) do
    r = Sync.run(inst(c), %{kind: kind, params: params, cursor: cursor})
    flush()
    r
  end

  defp ago(c, ms), do: c.now - ms
  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  # rows as they lie in the table: a second copy counts
  defp count(side, table, cond \\ "true"),
    do:
      q("SELECT count(*) FROM db.#{table} WHERE env_id = {e:UUID} AND #{cond}", %{
        "e" => side.uuid
      })
      |> hd()
      |> hd()

  defp uuids(side),
    do:
      q("SELECT toString(uuid) FROM db.events WHERE env_id = {e:UUID} AND event <> '$set'", %{
        "e" => side.uuid
      })
      |> List.flatten()
      |> Enum.sort()

  defp exports(c),
    do: c.peer |> PeerInstance.calls() |> Enum.count(&(&1.path == "/api/v1/peering/export"))

  test "an overlap and a backfill write each row once", _ do
    c = world()

    fresh =
      events(c.remote.env, [
        %{
          "event" => "buy",
          "app_user_id" => "u1",
          "properties" => %{"plan" => "pro", "n" => 2, "$os" => "iOS"},
          "ts" => ago(c, 60_000)
        },
        %{"event" => "buy", "anonymous_id" => "a2", "ts" => ago(c, 50_000)},
        %{
          "event" => "$set",
          "app_user_id" => "u1",
          "set" => %{"tier" => "gold"},
          "ts" => ago(c, 40_000)
        }
      ])

    old =
      events(c.remote.env, [
        %{"event" => "buy", "app_user_id" => "u1", "ts" => ago(c, 10 * @day)},
        %{"event" => "buy", "app_user_id" => "u3", "ts" => ago(c, 12 * @day)}
      ])

    otlp(c.remote.env, :traces, spans([{"a1", "1", "shop", %{"k" => "v"}, ago(c, 60_000)}]))
    otlp(c.remote.env, :traces, spans([{"a2", "2", "shop", %{}, ago(c, 9 * @day)}]))
    otlp(c.remote.env, :logs, logs([{"shop", "paid", %{}, ago(c, 60_000)}]))
    otlp(c.remote.env, :metrics, gauges([{"shop", "queue", %{"q" => "a"}, 3.0, ago(c, 60_000)}]))

    assert {:ok, first, cursor} = sync(c)
    assert first["written"] > 0
    # the window again
    assert {:ok, %{"written" => 0, "read" => read}, cursor} = sync(c, cursor)
    assert read > 0

    range = %{"from" => iso(ago(c, 13 * @day)), "to" => iso(c.now)}
    assert {:ok, _, cursor} = sync(c, cursor, :backfill, range)
    assert {:ok, %{"written" => 0}, _} = sync(c, cursor, :backfill, range)

    all = fresh ++ old
    want = for(%{"event" => "buy", "uuid" => id} <- all, do: id) |> Enum.sort()
    assert uuids(c.local) == want

    for t <- ~w(otel_spans otel_logs otel_metrics),
        do: assert(count(c.local, t) == count(c.remote, t), t)

    # stored as an import: marked, with ids of this environment
    assert count(c.local, "events", "source <> 'import:ket'") == 0
    assert count(c.local, "otel_spans", "source <> 'peer:partner'") == 0

    user = Ket.ID.derive_user(c.local.env, :app_user, "u1")
    {:ok, bin} = Ket.ID.decode(user, "usr")

    [[props, os, user_id]] =
      q(
        "SELECT properties, os, toString(user_id) FROM db.events WHERE env_id = {e:UUID} AND uuid = {u:UUID}",
        %{"e" => c.local.uuid, "u" => hd(fresh)["uuid"]}
      )

    props = if is_binary(props), do: Jason.decode!(props), else: props
    assert %{"plan" => "pro", "$import_integration" => int} = props
    assert int == c.int and os == "iOS" and user_id == Ecto.UUID.load!(bin)

    # what was copied here is not given on to anybody
    refute Enum.any?(uuids(c.remote), &(&1 not in want))
  end

  test "the reconcile pulls an hour that differs again, and only that", _ do
    c = world(%{"data_kinds" => ["events", "traces"]})
    at = div(ago(c, 3 * @hour), @hour) * @hour + 60_000

    events(
      c.remote.env,
      for(i <- 1..2, do: %{"event" => "e", "ts" => at + i, "app_user_id" => "u"})
    )

    otlp(c.remote.env, :traces, spans([{"b1", "1", "shop", %{}, at}]))

    # the first run compares the last days: nothing is here yet
    assert {:ok, %{"written" => 3}, cursor} = sync(c)
    assert length(uuids(c.local)) == 2

    # a phone that was offline for three hours
    events(c.remote.env, [%{"event" => "late", "ts" => at + 9, "app_user_id" => "u"}])
    otlp(c.remote.env, :traces, spans([{"b1", "2", "shop", %{}, at + 20}]))
    assert {:ok, %{"written" => 0}, cursor} = sync(c, cursor)

    due = Map.update!(cursor, "reconciled_at", &(&1 - 25 * @hour))
    assert {:ok, %{"written" => 2, "deduped" => 3}, cursor} = sync(c, due)
    assert uuids(c.local) == uuids(c.remote)
    assert count(c.local, "otel_spans") == 2

    # equal now: only the counts are asked
    due = Map.update!(cursor, "reconciled_at", &(&1 - 25 * @hour))
    before = exports(c)
    assert {:ok, %{"written" => 0, "read" => 0}, _} = sync(c, due)
    # two kinds: a page each and the counts each
    assert exports(c) - before == 4
  end

  test "a catch-up of hours with the reconcile due writes each row once", _ do
    c = world(%{"data_kinds" => ["events", "traces"]})
    assert {:ok, _, cursor} = sync(c)

    # the link was down for six hours
    for h <- 1..5 do
      events(c.remote.env, [%{"event" => "e", "ts" => ago(c, h * @hour), "app_user_id" => "u"}])
      otlp(c.remote.env, :traces, spans([{"c#{h}", "#{h}", "shop", %{}, ago(c, h * @hour)}]))
    end

    back = fn cursor ->
      cursor
      |> Map.update!("at", &Map.new(&1, fn {k, ms} -> {k, ms - 6 * @hour} end))
      |> Map.update!("reconciled_at", &(&1 - 25 * @hour))
    end

    counted = fn ->
      [[n]] =
        q("SELECT sum(event_count) FROM db.users WHERE env_id = {e:UUID}", %{"e" => c.local.uuid})

      {count(c.local, "events"), count(c.local, "otel_spans"), n}
    end

    assert {:ok, %{"written" => 10}, cursor} = sync(c, back.(cursor))
    assert counted.() == {5, 5, 5}

    # those hours are compared the next time
    due = Map.update!(cursor, "reconciled_at", &(&1 - 25 * @hour))
    assert {:ok, %{"written" => 0}, _} = sync(c, due)
    assert counted.() == {5, 5, 5}
  end

  test "a backfill that stopped continues where it was", _ do
    c =
      world(%{"data_kinds" => ["events"]}, %{
        "sync" => [%{"remote_env" => "prod", "continuous" => false}]
      })

    events(
      c.remote.env,
      for(d <- 1..4, do: %{"event" => "e", "ts" => ago(c, d * @day), "app_user_id" => "u"})
    )

    range = %{"from" => iso(ago(c, 5 * @day)), "to" => iso(c.now)}

    # not a continuous mapping: a sync run has nothing to copy
    assert {:ok, %{"read" => 0}, _} = sync(c)

    # the third page breaks
    seen = :counters.new(1, [])

    PeerInstance.patch(c.peer, fn
      %{"rows" => _} = page ->
        :counters.add(seen, 1, 1)
        if :counters.get(seen, 1) == 3, do: %{"rows" => "nope"}, else: page

      other ->
        other
    end)

    assert {:error, msg} = sync(c, nil, :backfill, range)
    assert msg =~ "events of env_" and msg =~ "not a page of rows"
    PeerInstance.patch(c.peer, nil)
    saved = Repo.get!(Integrations.Integration, c.int).cursor
    assert %{"backfill" => %{"days" => days}} = saved
    assert map_size(days) == 1

    before = exports(c)
    assert {:ok, _, cursor} = sync(c, saved, :backfill, range)
    # the range has six days (or parts of one), two of them were done
    assert (exports(c) - before) in 3..4
    refute is_map_key(cursor, "backfill")
    assert uuids(c.local) == uuids(c.remote)
  end

  test "rows of a newer format, an unknown environment and one that is not ours are errors with the reason",
       _ do
    c = world(%{"data_kinds" => ["events"]})
    events(c.remote.env, [%{"event" => "e"}])

    PeerInstance.patch(c.peer, fn
      %{"rows" => rows} = page ->
        %{page | "rows" => Enum.map(rows, &Map.put(&1, "schema_version", "2.0"))}

      other ->
        other
    end)

    assert {:error, msg} = sync(c)
    assert msg =~ "upgrade this one"
    assert uuids(c.local) == []

    with_sync = fn m -> %{inst(c) | config: Map.put(inst(c).config, "sync", [m])} end
    args = %{kind: :sync, params: %{}, cursor: nil}
    assert {:error, msg} = Sync.run(with_sync.(%{"remote_env" => "staging"}), args)
    assert msg =~ ~s(shares no environment "staging") and msg =~ "shop/prod"

    assert {:error, msg} =
             Sync.run(with_sync.(%{"remote_env" => "prod", "env_id" => c.remote.env}), args)

    assert msg =~ "must be an environment this integration covers"
  end

  test "a sync install is pulled by the tick and its run is recorded", _ do
    c = world(%{"data_kinds" => ["events"]})
    events(c.remote.env, [%{"event" => "e"}])

    Integrations.start_due_pulls()

    assert [%Run{kind: :sync, status: :running} = run] =
             Repo.all(from r in Run, where: r.integration_id == ^c.int)

    Integrations.perform_run(run.id)
    flush()
    assert %{status: :ok, stats: %{"written" => 1}} = Repo.get!(Run, run.id)
    assert uuids(c.local) == uuids(c.remote)
    # not due again yet
    Integrations.start_due_pulls()
    assert Repo.aggregate(from(r in Run, where: r.integration_id == ^c.int), :count) == 1
  end

  describe "erasures" do
    defp erase_there(c, ids) do
      Tombstones.put(%Subject{env_id: c.remote.env, app_user_ids: ids}, nil)

      for {t, col} <- [{"events", "app_user_id"}, {"otel_spans", "distinct_id"}] do
        :ok =
          Ket.Analytics.delete(
            t,
            {"env_id = {e:UUID} AND #{col} IN {ids:Array(String)}",
             %{"e" => c.remote.uuid, "ids" => ids}},
            conn: :write
          )
      end
    end

    defp by(side, id), do: count(side, "events", "app_user_id = '#{id}'")

    test "a person erased there goes here too; what is this instance's own stays", ctx do
      c = world(%{"data_kinds" => ["events", "traces"]})

      events(
        c.remote.env,
        for(
          id <- ~w(gone both kept),
          do: %{"event" => "e", "app_user_id" => id, "anonymous_id" => "device-" <> id}
        )
      )

      otlp(
        c.remote.env,
        :traces,
        spans([
          {"c1", "1", "shop", %{"enduser.id" => "gone"}, ago(c, 60_000)},
          {"c2", "2", "shop", %{"enduser.id" => "kept"}, ago(c, 60_000)}
        ])
      )

      events(c.local.env, [%{"event" => "own", "app_user_id" => "both"}])
      assert {:ok, _, cursor} = sync(c)
      assert {by(c.local, "gone"), by(c.local, "both"), by(c.local, "kept")} == {1, 2, 1}
      assert count(c.local, "otel_spans") == 2

      erase_there(c, ["gone", "both"])
      assert {:ok, _, cursor} = sync(c, cursor)
      assert {by(c.local, "gone"), by(c.local, "both"), by(c.local, "kept")} == {0, 1, 1}

      assert [["kept"]] =
               q("SELECT distinct_id FROM db.otel_spans WHERE env_id = {e:UUID}", %{
                 "e" => c.local.uuid
               })

      # the person nobody else knows here is erased whole
      reqs = Repo.all(from r in Request, where: r.env_id == ^c.local.env)

      if ctx.backend == :clickhouse do
        assert [%{type: "erase", reference: ref}] = reqs
        assert ref == "peer:" <> c.int
      else
        assert reqs == []
        user = Ket.ID.derive_user(c.local.env, :app_user, "gone")
        {:ok, bin} = Ket.ID.decode(user, "usr")
        assert count(c.local, "users", "user_id = '#{Ecto.UUID.load!(bin)}'") == 0
      end

      # the log again (the overlap) changes nothing
      assert {:ok, _, _} = sync(c, cursor)
      assert {by(c.local, "both"), by(c.local, "kept")} == {1, 1}
      assert length(Repo.all(from r in Request, where: r.env_id == ^c.local.env)) == length(reqs)
    end

    test "an erasure that failed half-way is done by the next run", ctx do
      c = world(%{"data_kinds" => ["events"]})
      events(c.remote.env, [%{"event" => "e", "app_user_id" => "gone"}])
      assert {:ok, _, cursor} = sync(c)
      erase_there(c, ["gone"])

      # the person's own erasure fails: no key to file the request with, or a table that is away
      inst = inst(c)
      broken = fn -> Sync.run(inst, %{kind: :sync, params: %{}, cursor: cursor}) end

      result =
        if ctx.backend == :clickhouse do
          boot = Application.get_env(:ket, :boot)
          Application.put_env(:ket, :boot, Keyword.put(boot, :encryption_keys, []))

          try do
            broken.()
          after
            Application.put_env(:ket, :boot, boot)
          end
        else
          rename("users", "users_away")

          try do
            broken.()
          after
            rename("users_away", "users")
          end
        end

      assert {:error, msg} = result
      assert msg =~ "erasures of env_"
      flush()

      saved = Repo.get!(Integrations.Integration, c.int).cursor
      assert saved["dsr"] == cursor["dsr"]
      assert {:ok, _, _} = sync(c, saved)
      assert by(c.local, "gone") == 0

      if ctx.backend == :clickhouse do
        assert [%{type: "erase"}] = Repo.all(from r in Request, where: r.env_id == ^c.local.env)
      else
        assert count(c.local, "users") == 0
      end
    end

    defp rename(from, to) do
      Owner.write(Owner, &Conn.exec!(&1, "ALTER TABLE ket.#{from} RENAME TO #{to}"))
    end

    test "the log holds salted hashes, by environment, and forgets after its days", _ do
      c = world()

      Tombstones.put(
        %Subject{env_id: c.remote.env, app_user_ids: ["u1"], anonymous_ids: ["a1"]},
        nil
      )

      body = %{env_id: c.remote.env, limit: 1}

      assert {:ok, %{"salt" => salt, "entries" => [e1]}} =
               Remote.post(inst(c), "dsr_log", body)

      next = Map.merge(body, %{after_ms: e1["erased_ms"], after_hash: e1["hash"]})
      assert {:ok, %{"entries" => [e2]}} = Remote.post(inst(c), "dsr_log", next)

      assert Enum.sort([e1["hash"], e2["hash"]]) ==
               Enum.sort([Tombstones.hash(salt, "u1"), Tombstones.hash(salt, "a1")])

      refute inspect([e1, e2]) =~ "u1"
      assert Tombstones.salt(c.local.env) != salt

      assert Tombstones.prune() == 0
      assert Tombstones.prune(DateTime.add(DateTime.utc_now(), 366, :day)) == 2
    end

    test "dsr_forward files manual requests there, and never sends an erasure back", ctx do
      c = world(%{}, %{"dsr_forward" => true})
      events(c.remote.env, [%{"event" => "e", "app_user_id" => "u1"}])
      Tombstones.put(%Subject{env_id: c.local.env, app_user_ids: ["u1", "stranger"]}, nil)
      # this one came from there
      Tombstones.put(%Subject{env_id: c.local.env, app_user_ids: ["u2"]}, "peer:" <> c.int)

      result = sync(c)
      filed = Repo.all(from r in Request, where: r.env_id == ^c.remote.env)
      sent = Repo.get!(Integrations.Integration, c.int).cursor["dsr_sent"]

      # without the manual type (#274) or on a backend without requests the peer says so; the next run tries again
      if "manual" in DSR.types() and ctx.backend == :clickhouse do
        assert {:ok, _, %{"dsr_sent" => _}} = result
        assert [%{type: "manual", reference: "peer:" <> _}] = filed
      else
        assert {:error, msg} = result
        assert msg =~ "erasures not forwarded" and msg =~ "data subject requests"
        assert filed == [] and sent == nil
      end
    end
  end
end
