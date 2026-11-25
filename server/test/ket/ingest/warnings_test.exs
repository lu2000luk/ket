defmodule Ket.Ingest.WarningsTest do
  # 02 §13: edge aggregation of ingestion warnings, flushed to `ingest_warnings` on a fresh ClickHouse database and
  # read back through `ingest.list_warnings`. Shares the node's warning table and flusher: not async.
  use Ket.AnalyticsCase, repo: true

  alias Ket.{Actor, Error, IngestWALMemory, Keys, Ops, Repo, Tenancy}
  alias Ket.Compliance.Consent
  alias Ket.Ingest.{RateLimit, Warnings}
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Environment, Member, ProjectGrant}

  setup_all do
    fx = F.setup_db()
    {:ok, w} = Ch.start_link(F.conn() ++ [database: fx.db])
    boot = Application.get_env(:ket, :boot, [])
    host = System.get_env("KET_DEPS_HOST", "127.0.0.1")

    Application.put_env(
      :ket,
      :boot,
      Keyword.put(boot, :ch_url, "http://ket:ket@#{host}:18123/#{fx.db}")
    )

    # the periodic flush writes here too, so a window closing mid-test cannot lose rows
    Application.put_env(:ket, Warnings, conn: w)

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, Warnings)
      F.drop(fx)
    end)

    {:ok, r} = Ch.start_link(F.conn())
    %{fx: fx, fx_conn: r}
  end

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production,
        settings: %{"consent" => %{"enforcement" => "trust_sdk"}}
      })

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})

    member = Repo.insert!(%Member{email: "m#{System.unique_integer([:positive])}@b.c"})
    nobody = Repo.insert!(%Member{email: "n#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: member.id, role: "viewer"})
    actor = &%Actor{kind: :member, id: &1.id, org_id: org.id}

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

    %{env: env.id, pk: pk, member: actor.(member), nobody: actor.(nobody)}
  end

  defp post(c, body) do
    Plug.Test.conn(:post, "/i/v1/batch", body)
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> c.pk)
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp list(c, params \\ %{}) do
    {:ok, _} = Warnings.flush(all: true)

    {:ok, %{warnings: ws}} =
      Ops.run("ingest.list_warnings", c.member, Map.put(params, "env_id", c.env), conn: c.fx_conn)

    ws
  end

  test "a malformed batch is one warning row, without its body", c do
    for _ <- 1..2, do: assert(post(c, ~s({"events": [secret-body)).status == 400)
    assert post(c, Jason.encode!(%{"events" => []})).status == 400

    assert [%{code: "invalid_frame", event: "", count: 3, sample: sample}] = list(c)
    assert %{"error" => "invalid_frame"} = Jason.decode!(sample)
    refute sample =~ "secret"
    assert IngestWALMemory.appended() == []
  end

  test "per-event warnings carry the event and one hashed, bounded sample; batch counts do not",
       c do
    future = System.os_time(:millisecond) + 86_400_000

    events = [
      %{
        "event" => "view",
        "anonymous_id" => "alice@example.com",
        "ts" => future,
        "properties" => %{"blob" => String.duplicate("é", 3000)}
      },
      %{"event" => "view", "anonymous_id" => "bob", "ts" => future},
      %{
        "event" => "buy",
        "anonymous_id" => "bob",
        "properties" => %{"s" => String.duplicate("x", 70_000)}
      },
      %{"event" => String.duplicate("n", 300), "anonymous_id" => "bob"}
    ]

    conn = post(c, Jason.encode!(%{"events" => events}))
    assert conn.status == 200

    ws = Map.new(list(c), &{{&1.code, &1.event}, &1})

    assert %{count: 2, sample: sample} = ws[{"future_timestamp", "view"}]
    assert byte_size(sample) <= 2048 and String.valid?(sample)
    assert %{"uuid" => _, "property_keys" => keys} = Jason.decode!(sample)
    assert "blob" in keys
    # DSR-exempt table: no subject ids, no property values
    refute sample =~ "usr_"
    refute sample =~ "alice"
    refute sample =~ "é"

    assert %{count: 1, sample: ""} = ws[{"string_truncated", ""}]
    assert %{count: 1, sample: ""} = ws[{"name_too_long", ""}]

    assert [%{code: "future_timestamp"}] = list(c, %{"code" => ["future_timestamp"]})
    assert [%{event: "view"}] = list(c, %{"event" => "view"})
  end

  test "enrichment's per-event warnings and dropped events name their event, never with the IP",
       c do
    events = [
      %{
        "event" => "old",
        "anonymous_id" => "a",
        "ts" => 1,
        "properties" => %{"$ip" => "198.51.100.7"}
      },
      %{
        "event" => "tv",
        "anonymous_id" => "a",
        "properties" => %{"$device_type" => "watch", "$ip" => "198.51.100.7"}
      }
    ]

    assert post(c, Jason.encode!(%{"events" => events})).status == 200
    ws = Map.new(list(c), &{{&1.code, &1.event}, &1})

    assert %{count: 1, sample: old} = ws[{"too_old", "old"}]
    assert %{count: 1, sample: tv} = ws[{"unknown_registry_value", "tv"}]
    refute old =~ "198.51.100"
    refute tv =~ "198.51.100"
    refute Map.has_key?(ws, {"too_old", ""})
    assert [] = list(c, %{"to" => "2001-01-01T00:00:00Z"})
  end

  test "a too-old event consent would drop leaves no sample", c do
    env = Repo.get!(Environment, c.env)
    {:ok, _} = Tenancy.update_environment(env, %{settings: %{"consent" => %{"mode" => "opt_in"}}})
    Consent.invalidate(c.env)

    events = [
      %{"event" => "old", "anonymous_id" => "alice", "ts" => 1, "properties" => %{"k" => "v"}}
    ]

    assert post(c, Jason.encode!(%{"events" => events})).status == 200
    ws = Map.new(list(c), &{{&1.code, &1.event}, &1})

    assert %{count: 1, sample: ""} = ws[{"too_old", ""}]
    refute Map.has_key?(ws, {"too_old", "old"})
  end

  test "past max_env_keys an env's new keys collapse into event *; other envs keep their names" do
    Application.put_env(
      :ket,
      Warnings,
      Keyword.put(Application.get_env(:ket, Warnings), :max_env_keys, 2)
    )

    on_exit(fn ->
      Application.put_env(
        :ket,
        Warnings,
        Keyword.delete(Application.get_env(:ket, Warnings, []), :max_env_keys)
      )
    end)

    [a, b] = for _ <- 1..2, do: Ket.ID.generate("env")
    rows = collapsed(a, b)
    bin = &elem(Ket.ID.decode(&1, "env"), 1)
    names = fn env -> for [^env, _, _, e, n, _, _] <- rows, do: {e, n} end

    assert Enum.sort(names.(bin.(a))) == [{"$e1", 1}, {"$e2", 1}, {"*", 2}]
    assert names.(bin.(b)) == [{"$e9", 1}]
  end

  # recorded within one window, so the per-window cap applies to all of them
  defp collapsed(a, b) do
    w = div(System.os_time(:millisecond), 10_000)
    Warnings.take(true)
    for e <- ~w($e1 $e2 $e3 $e4), do: Warnings.record(a, :unknown_builtin, e)
    Warnings.record(b, :unknown_builtin, "$e9")
    rows = Warnings.take(true)
    if div(System.os_time(:millisecond), 10_000) == w, do: rows, else: collapsed(a, b)
  end

  test "the aggregation table is bounded", c do
    Application.put_env(
      :ket,
      Warnings,
      Keyword.put(Application.get_env(:ket, Warnings), :max_keys, 0)
    )

    on_exit(fn ->
      Application.put_env(
        :ket,
        Warnings,
        Keyword.delete(Application.get_env(:ket, Warnings, []), :max_keys)
      )
    end)

    assert post(c, ~s({nope)).status == 400
    assert [] = list(c)
  end

  test "truncate keeps UTF-8 boundaries" do
    s = Warnings.truncate(String.duplicate("é", 2000))
    assert byte_size(s) == 2048 and String.valid?(s)
    assert Warnings.truncate("short") == "short"
    assert byte_size(Warnings.truncate("a" <> String.duplicate("é", 2000))) == 2047
  end

  test "ingest.list_warnings needs events:read", c do
    assert {:ok, %{permission: "events:read", scope: :environment, risk: :read}} =
             Ops.fetch("ingest.list_warnings")

    assert {:error, %Error{code: :forbidden}} =
             Ops.run("ingest.list_warnings", c.nobody, %{"env_id" => c.env}, conn: c.fx_conn)
  end
end
