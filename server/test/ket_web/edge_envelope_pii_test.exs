defmodule KetWeb.Edge.EnvelopePIITest do
  # 06 §5.4.2 at the crash seam (Ket.Crashes.Ingest), through POST /i/v1/envelope: query strings are kept and
  # scrubbed, breadcrumbs and the event are redacted per the env's policy before the WAL; findings are sampled.
  # Shares the edge tables and the in-memory WAL: not async
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.Compliance.PII.Findings
  alias Ket.Crashes.Spool
  alias Ket.Ingest.RateLimit
  alias Ket.{IngestWALMemory, Keys, Tenancy}

  @moduletag :tmp_dir
  @header ~s({"event_id":"9ec79c33ec9942ab8353589fcb2e04dc","sent_at":"2026-11-21T10:00:00Z"})

  @event %{
    "exception" => %{
      "values" => [%{"type" => "Error", "value" => "failed for ada@example.com from 203.0.113.9"}]
    },
    "message" => "card 4111 1111 1111 1111",
    "request" => %{
      "url" => "https://shop.example/reset?token=abc123&lang=en",
      "query_string" => "password=hunter2&page=2",
      "headers" => %{"Referer" => "https://shop.example/a?session=s1", "Accept" => "text/html"}
    },
    "breadcrumbs" => %{
      "values" => [
        %{
          "category" => "fetch",
          "data" => %{"url" => "https://api.example/v1?api_key=k1&q=shoes"}
        },
        %{"message" => "user typed +44 20 7946 0958"}
      ]
    },
    "contexts" => %{"os" => %{"name" => "Windows", "version" => "10.0.19041.1"}},
    "extra" => %{"password" => "hunter2", "note" => "call (555) 123-4567"},
    "user" => %{"id" => "u1"}
  }

  setup %{tmp_dir: dir} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, kind, pii ->
      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: prj.id,
          slug: slug,
          name: slug,
          kind: kind,
          settings: %{"consent" => %{"enforcement" => "trust_sdk"}, "pii" => pii}
        })

      {:ok, k, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: env.id, name: "pk"})
      {env, k}
    end

    {prod, pk} = env.("prod", :production, %{})

    {_, pk_drop} =
      env.("drop", :production, %{"actions" => %{"contact" => %{"crash" => "drop_event"}}})

    {_, pk_flag} =
      env.("flag", :staging, %{"actions" => %{"contact" => %{"crash" => "flag_only"}}})

    IngestWALMemory.reset()
    Findings.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)

    old = Application.get_env(:ket, :ingest)
    Application.put_env(:ket, :ingest, Keyword.put(old, :wal_dir, dir))
    Spool.reset()

    on_exit(fn ->
      Application.put_env(:ket, :ingest, old)
      Spool.reset()
    end)

    %{prod: prod, pk: pk, pk_drop: pk_drop, pk_flag: pk_flag}
  end

  defp post(pk, event) do
    body = Enum.join([@header, ~s({"type":"event"}), Jason.encode!(event)], "\n")

    conn(:post, "/i/v1/envelope", body)
    |> put_req_header("authorization", "Bearer " <> pk)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp payloads,
    do:
      for(
        {_env, entries} <- IngestWALMemory.appended(),
        {:crash_raw, r} <- entries,
        do:
          {r.columns, r.payload |> :zstd.decompress() |> IO.iodata_to_binary() |> Jason.decode!()}
      )

  test "the crash is scrubbed before the WAL; query strings are kept with their secrets redacted",
       c do
    conn = post(c.pk, @event)
    assert conn.status == 200
    assert [{cols, e}] = payloads()

    assert hd(e["exception"])["value"] == "failed for [redacted:email] from [redacted:ip_address]"
    assert e["message"] == "card [redacted:credit_card]"
    assert cols.message == "failed for [redacted:email] from [redacted:ip_address]"

    assert e["request"] == %{
             "method" => nil,
             "url" => "https://shop.example/reset?token=[redacted:sensitive_param]&lang=en",
             "query_string" => "password=[redacted:sensitive_param]&page=2",
             "headers" => %{
               "Referer" => "https://shop.example/a?session=[redacted:sensitive_param]",
               "Accept" => "text/html"
             }
           }

    assert [%{"data" => %{"url" => url}}, %{"message" => msg}] = e["breadcrumbs"]
    assert url == "https://api.example/v1?api_key=[redacted:sensitive_param]&q=shoes"
    assert msg == "user typed [redacted:phone]"

    assert e["extra"] == %{
             "password" => "[redacted:sensitive_param]",
             "note" => "call [redacted:phone]"
           }

    # structure is not scanned: the OS version stays, the (consented) user id stays
    assert e["contexts"]["os"]["version"] == "10.0.19041.1"
    assert e["user"]["app_user_id"] == "u1"

    refute Jason.encode!(e) =~
             ~r/hunter2|ada@example|4111|203\.0\.113|7946|abc123|session=s1|api_key=k1/

    {:ok, {rows, nil}} = Findings.list(c.prod.id, %{}, [])

    assert rows |> Enum.map(&{&1.context, &1.detector}) |> Enum.uniq() |> Enum.sort() == [
             {"breadcrumbs", "phone"},
             {"breadcrumbs", "sensitive_param"},
             {"crash", "credit_card"},
             {"crash", "email"},
             {"crash", "ip_address"},
             {"crash", "phone"},
             {"crash", "sensitive_param"}
           ]

    assert Enum.all?(rows, &(&1.ref == "9ec79c33-ec99-42ab-8353-589fcb2e04dc"))
    assert Enum.any?(rows, &(&1.path == "/breadcrumbs/1/message"))
  end

  test "a drop_event rule drops the crash; flag_only keeps the value and sets pii_detected", c do
    conn = post(c.pk_drop, @event)
    assert %{"accepted" => 0, "warnings" => %{"pii_dropped" => 1}} = Jason.decode!(conn.resp_body)
    assert payloads() == []

    conn = post(c.pk_flag, %{"message" => "mail ada@example.com", "user" => %{"id" => "u1"}})
    assert conn.status == 200
    assert [{_, e}] = payloads()
    assert e["message"] == "mail ada@example.com"
    assert e["pii_detected"] == ["email"]
  end
end
