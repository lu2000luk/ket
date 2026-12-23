defmodule Ket.Cloudflare.LogpushTest do
  # #582 (28 §10–§11): Logpush deliveries through the real edge (KetWeb.PathDispatch) over the node's key cache,
  # dedupe table and in-memory WAL: not async. Rows in an analytics database: logpush_storage_test.exs.
  use Ket.RepoCase, async: false

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias Ket.{Analytics, Annotations, IngestWALMemory, Keys, Tenancy}
  alias Ket.Cloudflare.{Dedupe, Logpush, LogpushJob, LogpushJobs, State}
  alias Ket.Cloudflare.Logpush.{Datasets, Mapper}
  alias Ket.Fixtures.Cloudflare, as: Fixtures
  alias Ket.Ingest.{RateLimit, Rows}
  alias Ket.Test.Golden

  @fixtures ~w(workers_trace_events http_requests firewall_events audit_logs_v2 audit_logs nel_reports dns_logs
               ai_gateway_events zaraz_events)
  # request traces are looked up in a database these tests do not have
  @moduletag :capture_log

  setup do
    boot = Application.get_env(:ket, :boot, [])
    put_boot(public_url: "https://ket.example.com")
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "shop", name: "Shop"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "live", name: "L", kind: :custom})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(State.table())
    %{env: env.id, target: %{org_id: org.id, project_id: prj.id, env_id: env.id}}
  end

  defp put_boot(kv),
    do: Application.put_env(:ket, :boot, Keyword.merge(Application.get_env(:ket, :boot, []), kv))

  defp job!(c, dataset, attrs \\ %{}) do
    {:ok, job, token} = LogpushJobs.create(c.target, Map.put(attrs, :dataset, dataset))
    {job, token}
  end

  defp request(dataset, key, body, headers \\ []) do
    [{"content-type", "application/x-ndjson"}, {"authorization", "Bearer #{key}"} | headers]
    |> Enum.reduce(conn(:post, "/logpush/v1/#{dataset}", body), fn {k, v}, conn ->
      put_req_header(conn, k, v)
    end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp send!(dataset, key, lines) do
    body = if is_list(lines), do: Enum.map_join(lines, "\n", &Jason.encode!/1), else: lines
    conn = request(dataset, key, :zlib.gzip(body), [{"content-encoding", "gzip"}])
    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  defp entries, do: IngestWALMemory.appended() |> Enum.flat_map(&elem(&1, 1))
  defp columns, do: Enum.map(entries(), &elem(&1, 1))

  defp reload(job) do
    State.flush()
    Repo.get!(LogpushJob, job.id)
  end

  defp http(ray, extra \\ %{}),
    do:
      Map.merge(
        %{
          "RayID" => ray,
          "EdgeStartTimestamp" => 1_793_491_200_000_000_000,
          "EdgeResponseStatus" => 502,
          "EdgeColoCode" => "AMS"
        },
        extra
      )

  # --- datasets and mappers -----------------------------------------------------------------------------------------

  test "the dataset file: every dataset has a mapper, a scope and its time field" do
    assert length(Datasets.names()) >= 36

    for name <- Datasets.names(), d = Datasets.get(name) do
      assert d.name == name
      assert d.map in ~w(workers edge firewall audit generic ai_gateway zaraz)
      assert d.scopes != [] and Enum.all?(d.scopes, &(&1 in ~w(account zone)))
      assert d.severity in ~w(info warn)
      assert d.time in d.fields, name
      assert d.summary -- d.fields == [], name
      assert Mapper.required(name) -- d.fields == [], name
      assert Mapper.job_fields(name) -- d.fields == [], name

      # one record with only its time is mapped, or named as what is missing
      assert {:ok, %{logs: logs}} =
               Mapper.record(
                 d,
                 %{d.time => 1_793_491_200, "RayID" => "8f3a1c2d4e5f6071"},
                 privacy()
               )

      if d.map not in ["edge", "zaraz"],
        do: assert([%{ns: 1_793_491_200_000_000_000}] = logs)

      assert {:error, :no_time} = Mapper.record(d, %{}, privacy())
    end

    assert Datasets.get("nope") == nil
  end

  defp privacy, do: %{ip_mode: :truncate, geo_precision: :city}

  # the fixtures follow https://developers.cloudflare.com/logs/logpush/logpush-job/datasets/
  test "every mapper gives its golden" do
    for name <- @fixtures do
      text =
        name
        |> Fixtures.logpush()
        |> Enum.map_join("\n", fn record ->
          case Mapper.record(Datasets.get(name), record, privacy()) do
            {:ok, mapped} -> mapped |> plain() |> Jason.encode!(pretty: true)
            {:error, reason} -> inspect(reason)
          end
        end)

      Golden.text!("wire", "cloudflare_logpush", name <> ".txt", text <> "\n")
    end
  end

  # maps in key order, so the text does not depend on the runtime
  defp plain(%{} = m),
    do:
      m
      |> Enum.sort()
      |> Enum.map(fn {k, v} -> {to_string(k), plain(v)} end)
      |> Jason.OrderedObject.new()

  defp plain([{k, _} | _] = pairs) when is_binary(k),
    do: Jason.OrderedObject.new(Enum.map(pairs, fn {k, v} -> {k, plain(v)} end))

  defp plain(l) when is_list(l), do: Enum.map(l, &plain/1)
  defp plain(v), do: v

  test "times in every timestamp_format" do
    ns = 1_793_491_200_000_000_000

    for t <- [
          ns,
          div(ns, 1000),
          div(ns, 1_000_000),
          div(ns, 1_000_000_000),
          "2026-11-01T00:00:00Z",
          to_string(ns)
        ],
        do: assert(Mapper.time_ns(t) == ns, inspect(t))

    for t <- [nil, "", "soon", 0, -5, %{}, 1.0e30, "1969-01-01T00:00:00Z"],
        do: assert(Mapper.time_ns(t) == nil, inspect(t))
  end

  # --- the endpoint -------------------------------------------------------------------------------------------------

  test "Cloudflare's test upload verifies the job and writes nothing", c do
    for content <- ["test", "tests"] do
      {job, key} = job!(c, "nel_reports", %{name: "j-" <> content})
      assert job.verified_at == nil
      assert send!("nel_reports", key, [%{"content" => content}]) == %{"kind" => "validation"}

      assert %{verified_at: %DateTime{}, items: 0, requests: 1, last_delivery_at: nil} =
               reload(job)
    end

    assert entries() == []
  end

  test "the ownership file is kept, as text or JSON", c do
    {job, key} = job!(c, "nel_reports")
    token = "eyJhbGciOiJkaXIiLCJlbmMiOiJBMTI4R0NNIn0..x-1_y.z"

    for {body, i} <- Enum.with_index([token <> "\n", Jason.encode!(%{content: token <> "2"})]) do
      assert send!("nel_reports", key, body) == %{"kind" => "ownership"}
      assert %{ownership_challenge: t, verified_at: %DateTime{}} = reload(job)
      assert t == if(i == 0, do: token, else: token <> "2")
    end

    assert entries() == []
    refute inspect(reload(job)) =~ token
  end

  test "worker logs, exceptions and the invocation become logs", c do
    {job, key} = job!(c, "workers_trace_events")
    lines = Fixtures.logpush("workers_trace_events")

    assert %{"kind" => "data", "lines" => 3, "stored" => 6, "rejected" => 1} =
             send!("workers_trace_events", key, lines)

    rows = columns()
    assert Enum.all?(rows, &(&1.source == "cloudflare:logpush"))

    assert Enum.map(rows, & &1.service_name) |> Enum.uniq() |> Enum.sort() == [
             "image-resizer",
             "shop-api"
           ]

    assert %{severity_number: 17} = Enum.find(rows, &(&1.body =~ "TypeError: Cannot read"))
    invocation = Enum.find(rows, &(&1.body == "shop-api fetch exception"))
    attrs = Jason.decode!(invocation.attrs)
    assert attrs["cloudflare.ray_id"] == "8f3a1c2d4e5f6071"
    assert attrs["url.full"] == "https://shop.example.com/cart"
    refute inspect(rows) =~ "token=abc"

    assert %{items: 6, rejected: 1, last_error: e, last_delivery_at: %DateTime{}} = reload(job)
    assert e == "Ket left out 1 of 3 records: 1 without a usable timestamp."
  end

  test "http_requests: errors and blocks are edge rows; edge_mode all takes the rest", c do
    {job, key} = job!(c, "http_requests")
    lines = Fixtures.logpush("http_requests")
    assert %{"stored" => 3, "rejected" => 1} = send!("http_requests", key, lines)

    rows = Map.new(columns(), &{&1.edge_request_id, &1})

    assert Enum.sort(Map.keys(rows)) == [
             "8f3a1c2d4e5f6071",
             "8f3a1c2d4e5f6072",
             "8f3a1c2d4e5f6074"
           ]

    row = rows["8f3a1c2d4e5f6071"]

    assert {row.edge_kind, row.edge_only, row.path, row.edge_region} ==
             {"cloudflare", 1, "/cart", "AMS"}

    assert {row.cache_status, row.worker_script, row.status} == {"dynamic", "shop-api", 502}
    assert rows["8f3a1c2d4e5f6072"].security_action == "block"
    # the env stores no IP addresses unless it says so
    refute inspect(rows) =~ "203.0.113.77"
    assert %{items: 3, sampled: 1, rejected: 1} = reload(job)

    IngestWALMemory.reset()
    {:ok, _, _} = LogpushJobs.update(reload(job), %{edge_mode: :all})

    assert %{"stored" => 1} =
             send!("http_requests", key, [
               http("8f3a1c2d4e5f6099", %{"EdgeResponseStatus" => 200})
             ])

    # over the rate the rows are left out, and the delivery is still taken
    IngestWALMemory.reset()
    put_boot(logpush_edge_rows_per_s: 1)
    :ets.delete_all_objects(RateLimit.table())

    ray = fn i ->
      i |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(16, "0")
    end

    for n <- 1..2,
        do: send!("http_requests", key, for(i <- 1..1500, do: http(ray.(n * 10_000 + i))))

    assert length(entries()) == 1500
    assert %{limited: 1500} = reload(job)
  end

  test "firewall_events: a log each, and an edge row of a request the rule ended", c do
    {_job, key} = job!(c, "firewall_events")
    assert %{"stored" => 3} = send!("firewall_events", key, Fixtures.logpush("firewall_events"))
    assert %{otel_log: 2, edge_http_log: 1} = Enum.frequencies_by(entries(), &elem(&1, 0))

    assert [%{severity_number: 13}, %{severity_number: 9}] =
             for({:otel_log, r} <- entries(), do: r)
  end

  test "audit logs annotate the charts per group, once", c do
    {_job, key} = job!(c, "audit_logs_v2")
    lines = Fixtures.logpush("audit_logs_v2")
    assert %{"stored" => 6} = send!("audit_logs_v2", key, lines)
    list = fn -> Repo.all(Annotations.Annotation) end

    assert [
             %{kind: "deploy", source: "auto", source_ref: "cloudflare:f0a1b2c3-0001"} = deploy,
             %{kind: "infra", tags: ["cloudflare", "dns"]},
             %{kind: "infra", tags: ["cloudflare", "cache"]}
           ] = Enum.sort_by(list.(), & &1.source_ref)

    assert deploy.text =~ "worker shop-api"
    refute deploy.text =~ "dana@example.com"

    # the same records in another body: more logs, no other annotation
    send!(
      "audit_logs_v2",
      key,
      lines ++ [%{"ActionTimestamp" => 1_793_491_209, "AuditLogID" => "x"}]
    )

    assert length(list.()) == 3

    # a job may annotate nothing
    {_, key} = job!(c, "audit_logs", %{annotate: []})
    send!("audit_logs", key, Fixtures.logpush("audit_logs"))
    assert length(list.()) == 3
  end

  test "a retried body writes nothing; half stored, it writes the rest", c do
    {job, key} = job!(c, "nel_reports")
    lines = for i <- 1..4500, do: %{"Timestamp" => 1_793_491_200 + i, "Type" => "tcp.timed_out"}
    assert %{"stored" => 4500} = send!("nel_reports", key, lines)
    assert %{"stored" => 0, "lines" => 4500} = send!("nel_reports", key, lines)
    assert length(entries()) == 4500
    assert %{items: 4500, deduped: 1, requests: 2} = reload(job)

    # another job has its own memory
    {_, other} = job!(c, "nel_reports", %{name: "other"})
    assert %{"stored" => 4500} = send!("nel_reports", other, lines)

    # a body cut short after its first chunk: 503-like end, then the retry
    IngestWALMemory.reset()
    {job, key} = job!(c, "nel_reports", %{name: "third"})
    {:ok, auth} = Logpush.authenticate(key, "nel_reports", nil)
    {:ok, st} = Logpush.open(auth)
    body = Enum.map_join(lines, "\n", &Jason.encode!/1)
    {:ok, st} = Logpush.feed(st, binary_part(body, 0, div(byte_size(body), 2)))
    Logpush.close(st)
    assert length(entries()) == 2000
    assert %{"stored" => 2500} = send!("nel_reports", key, lines)
    assert length(entries()) == 4500
    assert Dedupe.seen?(job.id, "other") == false
  end

  test "a chunk stored half-way writes each log once when it is sent again", c do
    # an edge row and logs: the edge row is in, the logs are not
    {job, key} = job!(c, "firewall_events")
    lines = Fixtures.logpush("firewall_events")
    body = Enum.map_join(lines, "\n", &Jason.encode!/1)
    IngestWALMemory.fail(1)
    assert request("firewall_events", key, body).status == 503
    assert [{:edge_http_log, _}] = entries()
    assert %{items: 0, last_delivery_at: nil} = reload(job)
    IngestWALMemory.fail(false)
    assert %{"stored" => 3} = send!("firewall_events", key, lines)
    # the edge row is written again: its table replaces by ray id
    assert %{otel_log: 2, edge_http_log: 2} = Enum.frequencies_by(entries(), &elem(&1, 0))

    # logs over one WAL record: the first part is in, the second is not
    IngestWALMemory.reset()
    {job, key} = job!(c, "workers_trace_events")

    lines =
      for i <- 1..20 do
        logs = for n <- 1..1000, do: %{"Level" => "log", "Message" => ["#{i}-#{n}"]}
        %{"EventTimestampMs" => 1_793_491_200_000 + i, "ScriptName" => "w", "Logs" => logs}
      end

    body = Enum.map_join(lines, "\n", &Jason.encode!/1)
    IngestWALMemory.fail(1)
    assert request("workers_trace_events", key, body).status == 503
    stored = length(entries())
    assert stored > 0 and stored < 20_020
    IngestWALMemory.fail(false)
    assert %{"stored" => 20_020} = send!("workers_trace_events", key, lines)
    assert length(entries()) == 20_020
    bodies = for %{body: b} <- columns(), b =~ ~r/\A\d+-\d+\z/, do: b
    assert length(Enum.uniq(bodies)) == 20_000
    assert %{items: 20_020} = reload(job)
  end

  test "a script name that is no text, and more changes than KET_LOGPUSH_MAX_ANNOTATIONS", c do
    {job, key} = job!(c, "audit_logs_v2")
    [deploy | _] = Fixtures.logpush("audit_logs_v2")

    lines =
      for {name, i} <- Enum.with_index(~w(%zz %FF %00 my%20api)) do
        deploy
        |> Map.put("AuditLogID", "bad-#{i}")
        |> put_in(["Raw", "uri"], "/accounts/a/workers/scripts/" <> name)
      end

    assert %{"stored" => 4, "rejected" => 0} = send!("audit_logs_v2", key, lines)
    texts = Annotations.Annotation |> Repo.all() |> Enum.sort_by(& &1.source_ref)

    for {a, name} <- Enum.zip_with(texts, ["%zz", "%FF", "%00", "my api"], &{&1, &2}),
        do: assert(a.text =~ "worker #{name} by", a.text)

    assert length(texts) == 4
    assert reload(job).last_error == nil

    put_boot(logpush_max_annotations: 1)
    more = for i <- 1..3, do: Map.put(deploy, "AuditLogID", "more-#{i}")
    assert %{"stored" => 3} = send!("audit_logs_v2", key, more)
    assert Repo.aggregate(Annotations.Annotation, :count) == 5

    assert reload(job).last_error ==
             "2 changes got no annotation (their logs are stored): raise KET_LOGPUSH_MAX_ANNOTATIONS."
  end

  test "a WAL that sheds answers 503 before the body is read; one that fails, 503 and a retry",
       c do
    {job, key} = job!(c, "nel_reports")
    line = ~s({"Timestamp":1793491200,"Type":"dns.unreachable"})
    IngestWALMemory.set_pressure(true)
    conn = request("nel_reports", key, line)
    assert conn.status == 503
    assert get_resp_header(conn, "retry-after") == ["5"]
    # still there: nobody read it
    assert {:ok, ^line, _} = read_body(conn)
    IngestWALMemory.set_pressure(false)

    IngestWALMemory.fail(true)
    assert request("nel_reports", key, line).status == 503
    assert reload(job).last_error =~ "write limit"
    IngestWALMemory.fail(false)
    assert %{"stored" => 1} = send!("nel_reports", key, line)
  end

  test "who may send: the job's key in the header, to its dataset", c do
    {job, key} = job!(c, "nel_reports")
    line = ~s({"Timestamp":1793491200})

    assert request("nel_reports", "ket_sk_nope", line).status == 401

    in_query =
      conn(:post, "/logpush/v1/nel_reports?k=#{key}&header_Authorization=Bearer%20#{key}", line)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert in_query.status == 401

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.target.org_id, env_id: c.env, name: "sk"})
    assert request("nel_reports", sk, line).status == 401

    wrong = request("http_requests", key, line)
    assert wrong.status == 404
    assert wrong.resp_body =~ "https://ket.example.com/logpush/v1/nel_reports"
    assert reload(job).last_error =~ "belongs to a job of the dataset nel_reports"
    assert request("made_up", key, line).status == 404

    # the key opens nothing else
    otlp =
      conn(:post, "/otlp/v1/logs", ~s({"resourceLogs":[]}))
      |> put_req_header("content-type", "application/json")
      |> put_req_header("authorization", "Bearer " <> key)
      |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))

    assert otlp.status == 403

    :ok = LogpushJobs.delete(job, c.target)
    assert request("nel_reports", key, line).status == 401
    assert entries() == []
  end

  test "bad bodies: what cannot be read is counted, what is over a limit refused", c do
    {job, key} = job!(c, "nel_reports")
    good = ~s({"Timestamp":1793491200})

    body =
      Enum.join([good, "{nope", "[1]", String.duplicate("x", 1_048_577), "", good <> "\r"], "\n")

    assert %{"lines" => 5, "stored" => 2, "rejected" => 3} = send!("nel_reports", key, body)
    assert reload(job).last_error =~ "1 longer than 1 MiB"

    # a plain body, and a gzip one without its header
    assert request("nel_reports", key, ~s({"Timestamp":1793491201})).status == 200
    assert request("nel_reports", key, :zlib.gzip(~s({"Timestamp":1793491202}))).status == 200
    assert request("nel_reports", key, "").status == 200

    gz = :zlib.gzip(Enum.map_join(1..500, "\n", &~s({"Timestamp":179349#{1000 + &1}})))
    cut = request("nel_reports", key, binary_part(gz, 0, div(byte_size(gz), 2)))
    assert {cut.status, cut.resp_body =~ "ends too early"} == {400, true}
    assert request("nel_reports", key, <<0x1F, 0x8B, 0, 0, 1, 2, 3>>).status == 400
    assert request("nel_reports", key, good, [{"content-encoding", "br"}]).status == 415

    put_boot(logpush_max_lines: 1000)
    many = request("nel_reports", key, Enum.map_join(1..1001, "\n", fn _ -> good end))
    assert many.status == 413
    assert many.resp_body =~ "KET_LOGPUSH_MAX_LINES"

    put_boot(logpush_max_lines: 500_000, logpush_max_body_mb: 1)

    big =
      request("nel_reports", key, List.duplicate([good, "\n"], 60_000) |> IO.iodata_to_binary())

    assert big.status == 413
    assert big.resp_body =~ "KET_LOGPUSH_MAX_BODY_MB"

    # a bomb: 40 MB of spaces in 40 KB
    put_boot(logpush_max_body_mb: 100)
    bomb = request("nel_reports", key, :zlib.gzip(String.duplicate(" ", 40_000_000)))
    assert {bomb.status, bomb.resp_body =~ "200 times"} == {413, true}
    assert bomb.resp_body =~ "KET_LOGPUSH_MAX_RATIO"
  end

  @tag timeout: 300_000
  test "a body of 1 GB is stored in a bounded heap", c do
    put_boot(logpush_max_body_mb: 1100, logpush_max_lines: 100_000)
    {_job, key} = job!(c, "http_requests")
    {:ok, auth} = Logpush.authenticate(key, "http_requests", nil)
    pad = String.duplicate("a", 102_400)
    lines = 10_486

    line = fn i ->
      ray = i |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(16, "0")
      # one in a hundred is an error and stored
      status = if rem(i, 100) == 0, do: 500, else: 200

      ~s({"RayID":"#{ray}","EdgeStartTimestamp":1793491200,"EdgeResponseStatus":#{status},"ClientRequestUserAgent":"#{pad}"}\n)
    end

    run = fn ->
      # refc binaries count too: a kept piece of the body would show
      Process.flag(:max_heap_size, %{
        size: div(96 * 1_048_576, 8),
        kill: true,
        error_logger: false,
        include_shared_binaries: true
      })

      {:ok, st} = Logpush.open(auth)
      z = :zlib.open()
      :ok = :zlib.deflateInit(z, :none, :deflated, 31, 8, :default)

      st =
        Enum.reduce(1..lines, st, fn i, st ->
          {:ok, st} = Logpush.feed(st, IO.iodata_to_binary(:zlib.deflate(z, line.(i))))
          st
        end)

      {:ok, st} = Logpush.feed(st, IO.iodata_to_binary(:zlib.deflate(z, "", :finish)))
      true = st.bytes_out > 1_073_741_824
      exit({:done, Logpush.finish(st)})
    end

    capture_log(fn ->
      {pid, ref} = spawn_monitor(run)
      assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 280_000
      assert {:done, {:ok, %{lines: ^lines, stored: 104, rejected: 0}}} = reason
    end)

    assert length(entries()) == 104
  end

  # Doris has no server in the tests (R-25): what the batcher would load into it is its proof
  test "the Doris load of the mapped rows", c do
    {_, key} = job!(c, "http_requests")
    send!("http_requests", key, Fixtures.logpush("http_requests"))

    {_, lines} =
      Analytics.with_backend(:doris, fn -> Rows.encode(:edge_http_logs, c.env, entries()) end)

    text =
      lines
      |> String.split("\n", trim: true)
      |> Enum.map_join("\n", fn line ->
        row = Jason.decode!(line)

        for {column, i} <- Enum.with_index(Rows.columns(:edge_http_logs)),
            v = row["c#{i}"],
            v not in [nil, "", 0, "{}", "[]"] and column not in ~w(env_id ingested_at),
            into: "",
            do: "#{column}: #{Jason.encode!(v)}\n"
      end)

    Golden.text!("doris", "cloudflare", "edge_http_logs.txt", text)
  end
end
