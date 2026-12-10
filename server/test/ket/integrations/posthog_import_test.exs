defmodule Ket.Integrations.PostHogImportTest do
  # #243 (12 §9): the PostHog import kind through the integrations framework, on the memory WAL. Destination
  # payloads land as `import:posthog` events with person properties as $set and $identify merges, and a redelivery
  # keeps every uuid; a batch-export backfill from a fake S3 bucket resumes after a broken file without re-reading
  # what it finished; HogQL backfills page by keyset through a 429; the env's primary analytics source. The app env,
  # Oban and the WAL are node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.Ingest.Rows
  alias Ket.{IngestWALMemory, Integrations, Repo, Tenancy}
  alias Ket.Integrations.{Imports, Integration, Run}
  alias Ket.Integrations.Kinds.PostHog
  alias Ket.Test.{ConnectorsFixture, FakePostHog, FakeS3}

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    IngestWALMemory.reset()
    prev = Application.get_env(:ket, Ket.ObjectStore)
    Application.put_env(:ket, Ket.ObjectStore, allow_hosts: ["localhost"], retry_base_ms: 1)
    Application.put_env(:ket, PostHog, allow_hosts: ["localhost"])

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.ObjectStore, prev),
        else: Application.delete_env(:ket, Ket.ObjectStore)

      Application.delete_env(:ket, PostHog)
    end)

    Map.put(c, :target, %{org_id: c.org, project_id: c.project, env_id: c.env})
  end

  defp install(c, config, creds \\ %{}) do
    attrs = %{kind: "posthog", name: "posthog", config: config, credentials: creds}

    case Integrations.create(c.target, attrs, "test") do
      {:ok, i, _secret} -> i
      {:ok, i} -> i
    end
  end

  defp rows do
    for {_env, events} <- IngestWALMemory.appended(), {ev, cols} <- events, do: {ev, cols}
  end

  defp uuid({ev, _}), do: Ecto.UUID.load!(elem(ev, 7))
  defp props({ev, _}), do: Jason.decode!(elem(ev, 8))

  defp now_iso(shift_s \\ 0),
    do: DateTime.utc_now() |> DateTime.add(shift_s) |> DateTime.to_iso8601()

  defp receive!(i, body) do
    :ok =
      Integrations.perform_receive(%{
        "int" => i.id,
        "env" => nil,
        "headers" => %{},
        "body_b64" => Base.encode64(Jason.encode!(body)),
        "received_at" => System.os_time(:millisecond),
        "verified" => "bearer"
      })
  end

  describe "live destination" do
    test "payloads land as import:posthog events with person props and merges; redelivery keeps uuids",
         c do
      i = install(c, %{})
      assert i.whk_id
      u1 = "0193f1c2-0000-7000-8000-000000000101"
      u2 = "0193f1c2-0000-7000-8000-000000000102"

      body = [
        %{
          "event" => %{
            "uuid" => u1,
            "event" => "$pageview",
            "distinct_id" => "anon-1",
            "properties" => %{"$current_url" => "https://shop.test/a", "plan_seen" => "free"},
            "timestamp" => now_iso(-5)
          },
          "person" => %{"id" => "p1", "properties" => %{"plan" => "free"}}
        },
        %{
          "event" => %{
            "uuid" => u2,
            "event" => "$identify",
            "distinct_id" => "user-42",
            "properties" => %{"$anon_distinct_id" => "anon-1"},
            "timestamp" => now_iso()
          },
          "person" => %{"properties" => %{"email" => "ada@shop.test", "plan" => "pro"}}
        }
      ]

      receive!(i, body)
      [view, ident] = rows()

      assert elem(elem(view, 0), 0) == "$pageview"
      assert {"anon-1", nil} == {elem(elem(view, 0), 2), elem(elem(view, 0), 3)}
      assert elem(view, 1).event_source == "import:posthog"
      assert props(view)["$import_integration"] == i.id
      assert props(view)["$import_id"] == u1
      assert uuid(view) == Imports.uuid(i.id, u1)
      assert uuid(view) != u1

      # $identify with $anon_distinct_id: the app user and the anonymous id it merges
      {ev, _} = ident
      assert {"$identify", "anon-1", "user-42"} == {elem(ev, 0), elem(ev, 2), elem(ev, 3)}
      assert %{"email" => "ada@shop.test", "plan" => "pro"} = Jason.decode!(elem(ev, 9))

      # the row stores the source column
      [row] = Rows.rows(:events, c.env, ident)

      assert Enum.at(row, Enum.find_index(Rows.columns(:events), &(&1 == "source"))) ==
               "import:posthog"

      # a redelivery writes the same uuids (the batchers' uuid dedupe collapses them)
      IngestWALMemory.reset()
      receive!(i, body)
      assert Enum.map(rows(), &uuid/1) == [Imports.uuid(i.id, u1), Imports.uuid(i.id, u2)]
    end

    test "rules, anonymize and the env of a project install", c do
      env = c.env

      {:ok, i, _} =
        Integrations.create(
          %{org_id: c.org, project_id: c.project},
          %{
            kind: "posthog",
            name: "ph",
            config: %{
              "env_id" => env,
              "exclude" => ["$autocapture"],
              "rename" => %{"Signed Up" => "signup"},
              "consent_basis" => "anonymize"
            }
          },
          "test"
        )

      ev = fn id, name ->
        %{
          "uuid" => id,
          "event" => name,
          "distinct_id" => "u1",
          "timestamp" => now_iso(),
          "properties" => %{
            "$device_id" => "dev-1",
            "$session_id" => "s-1",
            "$window_id" => "w-1",
            "$ip" => "203.0.113.9",
            "$groups" => %{"company" => "acme"},
            "plan" => "pro"
          }
        }
      end

      receive!(i, %{
        "batch" => [
          ev.("0193f1c2-0000-7000-8000-000000000201", "Signed Up"),
          ev.("0193f1c2-0000-7000-8000-000000000202", "$autocapture"),
          ev.("0193f1c2-0000-7000-8000-000000000203", "$identify")
        ]
      })

      assert [{^env, [{signup, _} = row]}] = IngestWALMemory.appended()
      p = props(row)
      assert p["plan"] == "pro"
      refute Enum.any?(~w($device_id $session_id $window_id $ip $groups), &Map.has_key?(p, &1))
      assert elem(signup, 0) == "signup"
      # anonymized: no app user, an anonymous id of its own
      assert elem(signup, 3) == nil
      assert elem(signup, 2) =~ "anonymized:"
    end
  end

  describe "batch export backfill (S3)" do
    setup do
      f = FakeS3.start()
      on_exit(fn -> FakeS3.stop(f) end)
      %{s3: f}
    end

    defp line(id, name, ts, extra \\ %{}) do
      Jason.encode!(
        Map.merge(
          %{
            "uuid" => id,
            "event" => name,
            "distinct_id" => "user-#{id}",
            "properties" => Jason.encode!(%{"$browser" => "Firefox"}),
            "timestamp" => ts,
            "person_properties" => Jason.encode!(%{"plan" => "pro"})
          },
          extra
        )
      ) <> "\n"
    end

    defp backfill!(c, i) do
      {:ok, run} =
        Integrations.start_run(
          c.target,
          i.id,
          :backfill,
          %{"from" => "2026-11-01T00:00:00Z", "to" => "2026-11-04T00:00:00Z"},
          "test"
        )

      :ok = Integrations.perform_run(run.id)
      Repo.get!(Run, run.id)
    end

    test "newest file first, resumable after a broken file, persons rows as $set", c do
      f = c.s3

      good =
        :zlib.gzip(
          line("b1", "order", "2026-11-02 10:00:00.000") <>
            line("b2", "order", "2026-11-02 11:00:00")
        )

      FakeS3.put(
        f,
        "ket",
        "ph/2026-11-01.jsonl",
        line("a1", "$pageview", "2026-11-01T09:00:00Z") <>
          line("a2", "$pageview", "2026-10-01T09:00:00Z")
      )

      FakeS3.put(f, "ket", "ph/2026-11-02.jsonl.gz", <<31, 139, 8, 0, "not gzip at all">>)

      FakeS3.put(
        f,
        "ket",
        "ph/2026-11-03.jsonl",
        line("c1", "$pageview", "2026-11-03T08:00:00+00:00") <>
          Jason.encode!(%{
            "person_id" => "p-9",
            "distinct_id" => "user-c1",
            "properties" => %{"email" => "c1@shop.test"},
            "created_at" => "2026-11-03T08:00:00Z",
            "is_identified" => true
          }) <> "\n"
      )

      FakeS3.put(f, "ket", "ph/2026-11-01.parquet", "PAR1")
      # an hourly export key from before the window: listed, never downloaded
      FakeS3.put(
        f,
        "ket",
        "ph/2026-10-01T00:00:00+00:00-2026-10-01T01:00:00+00:00.jsonl",
        "not read"
      )

      i =
        install(
          c,
          %{
            "history" => "s3",
            "s3_endpoint" => f.endpoint,
            "s3_bucket" => "ket",
            "s3_prefix" => "ph/"
          },
          %{
            "s3_access_key_id" => "AKTEST",
            "s3_secret_access_key" => "secret-key-123"
          }
        )

      # the broken gzip stops the run after the newest file; the cursor keeps that file done
      run = backfill!(c, i)
      assert run.status == :error

      assert %{"below" => "ph/2026-11-03.jsonl", "via" => "s3"} =
               Repo.get!(Integration, i.id).cursor["backfill"]

      assert Enum.map(rows(), &elem(elem(&1, 0), 0)) == ["$pageview", "$set"]
      assert Enum.all?(rows(), &(elem(&1, 1).event_source == "import:posthog"))

      # repaired, the same window continues below it; the newest file is not read again
      FakeS3.put(f, "ket", "ph/2026-11-02.jsonl.gz", good)
      run = backfill!(c, i)
      assert run.status == :ok

      assert %{"files" => 2, "skipped_files" => 2, "written" => 3, "outside_window" => 1} =
               run.stats

      reads = for {:get_object, %{}} = e <- FakeS3.log(f), do: e
      assert length(reads) == 4

      assert rows() |> Enum.map(&props(&1)["$import_id"]) |> Enum.sort() ==
               ~w(a1 b1 b2 c1 person:p-9:0)

      assert Repo.get!(Integration, i.id).cursor["backfill"]["done"] == true
      assert [_] = for(r <- rows(), elem(elem(r, 0), 0) == "$set", do: r)
    end
  end

  describe "HogQL" do
    test "backfill pages by keyset, waits out a 429 and marks the window done", c do
      base = ~U[2026-11-01 00:00:00Z]

      fixture =
        for n <- 1..150 do
          ts =
            base
            |> DateTime.add(div(n, 2) * 60)
            |> DateTime.to_iso8601()
            |> String.replace("Z", ".000Z")

          id = "0193f1c2-0000-7000-8000-#{String.pad_leading("#{n}", 12, "0")}"
          [id, "view", "d#{n}", Jason.encode!(%{"n" => n}), ts, %{"plan" => "pro"}]
        end

      ph = FakePostHog.start(fixture, "phx_key_123")
      on_exit(fn -> FakePostHog.stop(ph) end)

      i =
        install(
          c,
          %{"history" => "hogql", "host" => ph.url, "project_id" => "7", "page_size" => 100},
          %{
            "personal_api_key" => "phx_key_123"
          }
        )

      assert {:ok, %{"hogql" => "ok"}} =
               i |> Integrations.resolved(c.env) |> elem(1) |> PostHog.test([])

      FakePostHog.rate_limit(ph, 1)

      {:ok, run} =
        Integrations.start_run(
          c.target,
          i.id,
          :backfill,
          %{"from" => "2026-11-01T00:00:00Z", "to" => "2026-11-02T00:00:00Z"},
          "test"
        )

      :ok = Integrations.perform_run(run.id)
      run = Repo.get!(Run, run.id)
      assert run.status == :ok
      assert %{"pages" => 2, "written" => 150} = run.stats
      assert rows() |> Enum.map(&props(&1)["n"]) |> Enum.sort() == Enum.to_list(1..150)
      assert %{"done" => true, "via" => "hogql"} = Repo.get!(Integration, i.id).cursor["backfill"]

      # the second page starts after the first page's last (timestamp, uuid)
      [_probe, first, second] = FakePostHog.queries(ph)
      refute first["query"]["values"]["after_uuid"]
      assert second["query"]["values"]["after_uuid"] == Enum.at(Enum.at(fixture, 99), 0)
    end
  end

  describe "primary analytics source" do
    test "sdk only once an import applies; all and explicit sources", c do
      target = fn -> Map.put(c.target, :env, Tenancy.get_environment(c.env)) end
      assert Imports.primary_source(target.()) == nil

      install(c, %{})
      assert Imports.primary_source(target.()) == "sdk"

      for {set, want} <- [{"all", nil}, {"import:posthog", "import:posthog"}, {"sdk", "sdk"}] do
        env = Tenancy.get_environment(c.env)

        {:ok, _} =
          Tenancy.update_environment(env, %{
            settings: Map.put(env.settings || %{}, "primary_source", set)
          })

        assert Imports.primary_source(target.()) == want
      end
    end
  end
end
