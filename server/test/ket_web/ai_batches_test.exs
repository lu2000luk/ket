Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIBatchesTest do
  # The Files and Batch APIs (04 §25.6, #166) over a real listener against bench/mock-provider's batch mode: file
  # upload, listing, content, visibility and retention; native batches (OpenAI Batch, Anthropic Message Batches,
  # Gemini batch mode), emulated batches, cancel and expiry, one request event per item, and the ai_files.* /
  # ai_batches.* Ops. Batches are advanced by calling `Ket.AI.Batches.step/2` (the Oban worker's body).
  # Shares the key cache and the AI snapshot: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Keys, Ops, Repo, Tenancy}
  alias Ket.AI.{Batches, Files, Providers}
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:ket, Ket.AI)
    storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    Application.put_env(:ket, Ket.Storage, root: dir)

    test_pid = self()
    handler = "ai-batches-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward_event/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)

      if storage,
        do: Application.put_env(:ket, Ket.Storage, storage),
        else: Application.delete_env(:ket, Ket.Storage)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: org.id, env_id: env.id, name: "sk"})
    {:ok, vk, vk_key} = Keys.issue(%{kind: :vk, org_id: org.id, env_id: env.id, name: "vk"})
    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base, settings} <- [
            {"oai", :openai, up <> "/v1", %{"supports_batch" => true}},
            {"oor", :openrouter, up <> "/api/v1", %{}},
            {"ant", :anthropic, up, %{}},
            {"gem", :google, up, %{}}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{
              slug: slug,
              api_type: type,
              base_url: base,
              settings: settings,
              api_key: "up-#{slug}"
            },
            "t"
          )

        {slug, row.id}
      end

    for {slug, model} <- [
          {"oai", "gpt-5-mini"},
          {"oor", "openai/gpt-4o-mini"},
          {"ant", "claude-haiku-4-5"},
          {"gem", "gemini-2.5-flash"}
        ],
        do: {:ok, _} = Providers.set_direct(env.id, providers[slug], model, true, :cancel)

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    mem = Repo.insert!(%Member{email: "a@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    %{
      env: env.id,
      org_id: org.id,
      prj_id: prj.id,
      port: port,
      providers: providers,
      sk: sk,
      vk: vk,
      vk_id: vk_key.id,
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    }
  end

  @doc false
  def forward_event(_event, measurements, meta, pid), do: send(pid, {:ai, measurements, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp request(c, method, path, body \\ nil, opts \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)
    {ctype, body} = opts[:raw] || {"application/json", body && JSON.encode!(body)}

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        method,
        path,
        [{"content-type", ctype}, {"authorization", "Bearer " <> (opts[:key] || c.sk)}],
        body
      )

    collect(conn, ref, %{status: nil, headers: [], body: ""})
  end

  defp collect(conn, ref, acc) do
    {:ok, conn, responses} = Mint.HTTP.recv(conn, 0, 10_000)

    {acc, done} =
      Enum.reduce(responses, {acc, false}, fn
        {:status, ^ref, s}, {a, d} -> {%{a | status: s}, d}
        {:headers, ^ref, h}, {a, d} -> {%{a | headers: a.headers ++ h}, d}
        {:data, ^ref, b}, {a, d} -> {%{a | body: a.body <> b}, d}
        {:done, ^ref}, {a, _} -> {a, true}
        _, x -> x
      end)

    if done do
      Mint.HTTP.close(conn)

      json =
        case JSON.decode(acc.body) do
          {:ok, j} -> j
          _ -> nil
        end

      Map.put(acc, :json, json)
    else
      collect(conn, ref, acc)
    end
  end

  defp upload(c, data, purpose \\ "batch", key \\ nil, extra \\ []) do
    b = "testboundary42"

    fields =
      for {k, v} <- [{"purpose", purpose} | extra],
          do: "--#{b}\r\ncontent-disposition: form-data; name=\"#{k}\"\r\n\r\n#{v}\r\n"

    body =
      IO.iodata_to_binary([
        fields,
        "--#{b}\r\ncontent-disposition: form-data; name=\"file\"; filename=\"in.jsonl\"\r\n",
        "content-type: application/jsonl\r\n\r\n",
        data,
        "\r\n--#{b}--\r\n"
      ])

    request(c, "POST", "/ai/v1/files", nil,
      raw: {"multipart/form-data; boundary=#{b}", body},
      key: key
    )
  end

  defp jsonl(lines), do: Enum.map_join(lines, "\n", &JSON.encode!/1)

  defp chat_lines(n, model, extra \\ fn _ -> %{} end) do
    for i <- 1..n,
        do: %{
          "custom_id" => "req-#{i}",
          "method" => "POST",
          "url" => "/v1/chat/completions",
          "body" =>
            Map.merge(
              %{"model" => model, "messages" => [%{"role" => "user", "content" => "hi #{i}"}]},
              extra.(i)
            )
        }
  end

  defp submit(c, lines, endpoint \\ "/v1/chat/completions", extra \\ %{}) do
    f = upload(c, jsonl(lines))
    assert f.status == 200, f.body

    r =
      request(
        c,
        "POST",
        "/ai/v1/batches",
        Map.merge(
          %{
            "input_file_id" => f.json["id"],
            "endpoint" => endpoint,
            "completion_window" => "24h"
          },
          extra
        )
      )

    assert r.status == 200, r.body
    r.json
  end

  defp run(id, opts \\ [], n \\ 0) do
    case Batches.step(id, opts) do
      :done -> n + 1
      {:again, _} when n < 20 -> run(id, opts, n + 1)
    end
  end

  defp events(n), do: for(_ <- 1..n//1, do: event())

  defp event do
    assert_receive {:ai, _m, meta}, 10_000
    meta
  end

  defp output(c, file_id) do
    r = request(c, "GET", "/ai/v1/files/#{file_id}/content")
    assert r.status == 200
    for l <- String.split(r.body, "\n"), l != "", do: JSON.decode!(l)
  end

  defp paths do
    receive do
      {:mock_request, r} -> [{r.method, r.path} | paths()]
    after
      0 -> []
    end
  end

  # --- Files API ----------------------------------------------------------------------------------------------------

  test "files: upload, list, get, content, delete, visibility per key", c do
    data = jsonl(chat_lines(2, "oai/gpt-5-mini"))
    r = upload(c, data)
    assert r.status == 200, r.body
    assert %{"object" => "file", "purpose" => "batch", "status" => "processed"} = r.json
    assert r.json["bytes"] == byte_size(data)
    id = r.json["id"]
    assert "file_" <> _ = id

    assert %{"object" => "list", "data" => [%{"id" => ^id}], "has_more" => false} =
             request(c, "GET", "/ai/v1/files?purpose=batch").json

    assert request(c, "GET", "/ai/v1/files?purpose=vision").json["data"] == []
    assert request(c, "GET", "/ai/v1/files/#{id}").json["id"] == id
    content = request(c, "GET", "/ai/v1/files/#{id}/content")
    assert content.body == data
    assert {"x-content-type-options", "nosniff"} in content.headers
    assert {"content-disposition", "attachment"} in content.headers

    # a vk key sees only its own files
    assert request(c, "GET", "/ai/v1/files/#{id}", nil, key: c.vk).status == 404
    assert request(c, "GET", "/ai/v1/files", nil, key: c.vk).json["data"] == []
    mine = upload(c, "hello", "user_data", c.vk).json["id"]
    assert [%{"id" => ^mine}] = request(c, "GET", "/ai/v1/files", nil, key: c.vk).json["data"]

    assert %{"deleted" => true} = request(c, "DELETE", "/ai/v1/files/#{id}").json
    assert request(c, "GET", "/ai/v1/files/#{id}").status == 404
  end

  test "files: batch files are validated; purposes and expiry are checked; expired files are pruned",
       c do
    r =
      upload(
        c,
        ~s({"custom_id":"a","method":"POST","url":"/v1/chat/completions","body":{}}\nnot json)
      )

    assert {r.status, r.json["error"]["code"]} == {400, "invalid_input"}
    assert r.json["error"]["message"] =~ "line 2"

    dup = jsonl(chat_lines(1, "m") ++ chat_lines(1, "m"))
    assert upload(c, dup).json["error"]["message"] =~ "not unique"
    assert upload(c, "x", "batch_output").status == 400
    assert upload(c, "", "user_data").status == 400

    r =
      upload(c, "x", "user_data", nil, [
        {"expires_after[anchor]", "created_at"},
        {"expires_after[seconds]", "3600"}
      ])

    assert r.status == 200, r.body
    assert (r.json["expires_at"] - r.json["created_at"]) in 3599..3601

    assert {:ok, 0} = Files.prune()
    assert {:ok, 1} = Files.prune(now: DateTime.add(DateTime.utc_now(), 7200, :second))
    assert request(c, "GET", "/ai/v1/files/#{r.json["id"]}").status == 404
  end

  # --- native batches -----------------------------------------------------------------------------------------------

  test "OpenAI native batch: files + batches upstream, output and error files, one event per item",
       c do
    Ket.Test.AIRecorded.attach()

    lines =
      chat_lines(2, "oai/gpt-5-mini", fn i ->
        if i == 2, do: %{"mock_status" => 500}, else: %{}
      end)

    b = submit(c, lines, "/v1/chat/completions", %{"metadata" => %{"job" => "nightly"}})

    assert %{"object" => "batch", "status" => "in_progress", "model" => "oai/gpt-5-mini"} = b
    assert b["ket"]["mode"] == "native"
    assert b["request_counts"] == %{"total" => 2, "completed" => 0, "failed" => 0}
    assert b["metadata"] == %{"job" => "nightly"}
    assert [{"POST", "/v1/files"}, {"POST", "/v1/batches"}] = paths()

    assert run(b["id"]) == 2
    b = request(c, "GET", "/ai/v1/batches/#{b["id"]}").json

    assert %{
             "status" => "completed",
             "request_counts" => %{"total" => 2, "completed" => 1, "failed" => 1}
           } = b

    assert is_integer(b["completed_at"]) and b["usage"]["input_tokens"] > 0

    assert [%{"custom_id" => "req-1", "response" => %{"status_code" => 200, "body" => body}}] =
             output(c, b["output_file_id"])

    assert body["object"] == "chat.completion"

    assert [%{"custom_id" => "req-2", "response" => %{"status_code" => 500}}] =
             output(c, b["error_file_id"])

    metas = events(2)
    assert Enum.all?(metas, &(&1.batch_id == b["id"] and &1.batch_mode == :native))
    assert metas |> Enum.map(& &1.custom_id) |> Enum.sort() == ["req-1", "req-2"]
    ok = Enum.find(metas, &(&1.custom_id == "req-1"))
    assert %{status: :ok, model_kind: :chat, upstream_model: "gpt-5-mini"} = ok
    assert ok.usage.input > 0 and ok.usage.output == 5

    assert %{status: :upstream_error, http_status: 500} =
             Enum.find(metas, &(&1.custom_id == "req-2"))

    # one request row per item, counted once; the submit and file uploads are no rows
    rows = [Ket.Test.AIRecorded.recorded_once(nil), Ket.Test.AIRecorded.recorded_once(nil)]
    assert rows |> Enum.map(& &1.properties["custom_id"]) |> Enum.sort() == ["req-1", "req-2"]
    assert Enum.all?(rows, &(&1.properties["batch_id"] == b["id"] and &1.origin == :app))
    assert Ket.Test.AIRecorded.env_requests(c.env) == 2

    assert Batches.step(b["id"]) == :done
  end

  test "Anthropic Message Batches and Gemini batch mode", c do
    an =
      for i <- 1..2,
          do: %{
            "custom_id" => "a#{i}",
            "method" => "POST",
            "url" => "/v1/messages",
            "body" => %{
              "model" => "ant/claude-haiku-4-5",
              "max_tokens" => 64,
              "messages" => [%{"role" => "user", "content" => "hi"}]
            }
          }

    b = submit(c, an, "/v1/messages")
    assert b["ket"]["mode"] == "native"
    assert [{"POST", "/v1/messages/batches"}] = paths()
    run(b["id"])
    b = request(c, "GET", "/ai/v1/batches/#{b["id"]}").json
    assert %{"status" => "completed", "request_counts" => %{"completed" => 2}} = b
    assert Enum.map(output(c, b["output_file_id"]), & &1["custom_id"]) == ["a1", "a2"]
    assert Enum.all?(events(2), &(&1.ingress_format == :an_msg and &1.usage.output == 5))
    paths()

    gm =
      for i <- 1..2,
          do: %{
            "custom_id" => "g#{i}",
            "method" => "POST",
            "url" => "/v1beta/generateContent",
            "body" => %{"contents" => [%{"role" => "user", "parts" => [%{"text" => "hi"}]}]}
          }

    b = submit(c, gm, "/v1beta/generateContent", %{"model" => "gem/gemini-2.5-flash"})
    assert b["ket"]["mode"] == "native"
    assert [{"POST", "/v1beta/models/gemini-2.5-flash:batchGenerateContent"}] = paths()
    run(b["id"])
    b = request(c, "GET", "/ai/v1/batches/#{b["id"]}").json
    assert %{"status" => "completed", "request_counts" => %{"completed" => 2}} = b
    [first | _] = output(c, b["output_file_id"])
    assert first["custom_id"] == "g1"
    assert first["response"]["body"]["candidates"] != nil
    assert Enum.all?(events(2), &(&1.ingress_format == :gm_gen))
  end

  # --- emulated batches ---------------------------------------------------------------------------------------------

  test "emulated batch: items run 25 per step through the adapter; failures go to the error file",
       c do
    lines =
      chat_lines(30, "oor/openai/gpt-4o-mini", fn i ->
        if i == 30, do: %{"mock_status" => 400}, else: %{"stream" => true}
      end)

    b = submit(c, lines)
    assert b["ket"]["mode"] == "emulated"
    assert paths() == []

    assert {:again, 1} = Batches.step(b["id"])
    assert length(paths()) == 25

    assert request(c, "GET", "/ai/v1/batches/#{b["id"]}").json["request_counts"]["completed"] ==
             25

    assert :done = Batches.step(b["id"])
    b = request(c, "GET", "/ai/v1/batches/#{b["id"]}").json
    assert %{"status" => "completed", "request_counts" => %{"completed" => 29, "failed" => 1}} = b
    assert length(output(c, b["output_file_id"])) == 29

    assert [%{"custom_id" => "req-30", "response" => %{"status_code" => 400}}] =
             output(c, b["error_file_id"])

    metas = events(30)
    assert Enum.all?(metas, &(&1.batch_mode == :emulated and &1.stream == false))
  end

  test "cancel ends a batch with the items that finished; expiry ends it expired", c do
    b = submit(c, chat_lines(30, "oor/openai/gpt-4o-mini"))
    {:again, _} = Batches.step(b["id"])

    r = request(c, "POST", "/ai/v1/batches/#{b["id"]}/cancel")
    assert %{"status" => "cancelling"} = r.json
    assert :done = Batches.step(b["id"])
    b = request(c, "GET", "/ai/v1/batches/#{b["id"]}").json
    assert %{"status" => "cancelled", "request_counts" => %{"completed" => 25}} = b
    assert is_integer(b["cancelled_at"])
    events(25)

    b2 = submit(c, chat_lines(2, "oai/gpt-5-mini"))
    later = System.os_time(:second) + 86_400 + 60
    run(b2["id"], now: later)
    assert %{"status" => "expired"} = request(c, "GET", "/ai/v1/batches/#{b2["id"]}").json
  end

  test "batch validation and listing", c do
    f = upload(c, jsonl(chat_lines(1, "oai/gpt-5-mini"))).json["id"]

    post =
      &request(
        c,
        "POST",
        "/ai/v1/batches",
        Map.merge(%{"input_file_id" => f, "completion_window" => "24h"}, &1)
      )

    assert post.(%{"endpoint" => "/v1/nope"}).json["error"]["message"] =~ "endpoint"
    assert post.(%{"endpoint" => "/v1/embeddings"}).json["error"]["message"] =~ "url must be"

    assert post.(%{"endpoint" => "/v1/chat/completions", "completion_window" => "1h"}).status ==
             400

    mixed =
      upload(
        c,
        jsonl(chat_lines(1, "oai/gpt-5-mini") ++ [%{hd(chat_lines(1, "x")) | "custom_id" => "z"}])
      )

    r =
      request(c, "POST", "/ai/v1/batches", %{
        "input_file_id" => mixed.json["id"],
        "endpoint" => "/v1/chat/completions",
        "completion_window" => "24h"
      })

    assert r.json["error"]["message"] =~ "same model"

    other = upload(c, "x", "user_data").json["id"]

    assert post.(%{"input_file_id" => other, "endpoint" => "/v1/chat/completions"}).json["error"][
             "message"
           ] =~ "purpose batch"

    ok = post.(%{"endpoint" => "/v1/chat/completions"}).json

    assert %{"data" => [%{"id" => id}], "has_more" => false} =
             request(c, "GET", "/ai/v1/batches").json

    assert id == ok["id"]
    assert request(c, "GET", "/ai/v1/batches/#{id}", nil, key: c.vk).status == 404
    assert request(c, "GET", "/ai/v1/batches", nil, key: c.vk).json["data"] == []
  end

  # --- review fixes -------------------------------------------------------------------------------------------------

  test "batch output over the upload cap is still written; the batch completes with it", c do
    b = submit(c, chat_lines(2, "oor/openai/gpt-4o-mini"))

    Application.put_env(:ket, Ket.AI,
      allow_hosts: ["127.0.0.1"],
      keepalive_ms: 50,
      max_file_bytes: 10
    )

    assert :done = Batches.step(b["id"])
    b = request(c, "GET", "/ai/v1/batches/#{b["id"]}").json
    assert %{"status" => "completed", "request_counts" => %{"completed" => 2}} = b
    assert length(output(c, b["output_file_id"])) == 2
    events(2)
  end

  test "a running batch's input is kept: no delete, no prune; unreadable input fails the batch",
       c do
    f =
      upload(c, jsonl(chat_lines(30, "oor/openai/gpt-4o-mini")), "batch", nil, [
        {"expires_after[anchor]", "created_at"},
        {"expires_after[seconds]", "3600"}
      ]).json["id"]

    b =
      request(c, "POST", "/ai/v1/batches", %{
        "input_file_id" => f,
        "endpoint" => "/v1/chat/completions",
        "completion_window" => "24h"
      }).json

    assert request(c, "DELETE", "/ai/v1/files/#{f}").status == 409
    assert {:ok, 0} = Files.prune(now: DateTime.add(DateTime.utc_now(), 7200, :second))

    {:again, _} = Batches.step(b["id"])
    Ket.Storage.delete(Repo.get(Ket.AI.StoredFile, f).storage_key)
    assert :done = Batches.step(b["id"])

    assert %{"status" => "failed", "errors" => %{"data" => [%{"code" => "input_file_gone"}]}} =
             request(c, "GET", "/ai/v1/batches/#{b["id"]}").json

    assert request(c, "DELETE", "/ai/v1/files/#{f}").status == 200
  end

  test "a batch that has not ended 6 hours past its window fails", c do
    b = submit(c, chat_lines(1, "oai/gpt-5-mini"))
    later = System.os_time(:second) + 86_400 + 6 * 3_600 + 60
    assert :done = Batches.step(b["id"], now: later)

    assert %{"status" => "failed", "errors" => %{"data" => [%{"code" => "not_ended"}]}} =
             request(c, "GET", "/ai/v1/batches/#{b["id"]}").json
  end

  test "an explicit batch model must agree with the lines' models", c do
    f = upload(c, jsonl(chat_lines(1, "oai/gpt-5-mini"))).json["id"]

    r =
      request(c, "POST", "/ai/v1/batches", %{
        "input_file_id" => f,
        "endpoint" => "/v1/chat/completions",
        "completion_window" => "24h",
        "model" => "oor/openai/gpt-4o-mini"
      })

    assert r.status == 400
    assert r.json["error"]["message"] =~ "another model"
  end

  test "vk keys: capped open batches and file bytes, uploads expire by default", c do
    Application.put_env(:ket, Ket.AI,
      allow_hosts: ["127.0.0.1"],
      keepalive_ms: 50,
      vk_max_open_batches: 1,
      vk_max_file_bytes: 10
    )

    r = upload(c, "hello", "user_data", c.vk)
    assert r.status == 200
    assert is_integer(r.json["expires_at"])
    file_id = r.json["id"]
    r = upload(c, "hello!", "user_data", c.vk)
    assert {r.status, r.json["error"]["code"]} == {429, "rate_limited"}

    Repo.insert!(%Ket.AI.Batch{
      id: Ket.ID.generate("batch"),
      org_id: c.org_id,
      project_id: c.prj_id,
      env_id: c.env,
      key_id: c.vk_id,
      owner: "vk",
      provider_id: c.providers["oai"],
      model: "oai/gpt-5-mini",
      upstream_model: "gpt-5-mini",
      endpoint: "/v1/chat/completions",
      mode: :native,
      status: :in_progress,
      input_file_id: file_id,
      completion_window: "24h",
      expires_at: DateTime.add(DateTime.utc_now(), 86_400, :second)
    })

    r =
      request(c, "POST", "/ai/v1/batches", %{"input_file_id" => "file_x"}, key: c.vk)

    assert {r.status, r.json["error"]["code"]} == {429, "rate_limited"}
  end

  test "malformed query params and a non-multipart upload are 400 invalid_input", c do
    for path <- ["/ai/v1/files?limit[]=1", "/ai/v1/files?purpose[]=x", "/ai/v1/batches?after[]=x"] do
      r = request(c, "GET", path)
      assert {r.status, r.json["error"]["code"]} == {400, "invalid_input"}, path
    end

    r = request(c, "POST", "/ai/v1/files", %{"purpose" => "batch"})
    assert {r.status, r.json["error"]["code"]} == {400, "invalid_input"}
  end

  # --- Ops ----------------------------------------------------------------------------------------------------------

  test "ai_files.* and ai_batches.* Ops", c do
    content = jsonl(chat_lines(1, "oai/gpt-5-mini"))

    assert {:ok, %{"id" => file_id, "purpose" => "batch"}} =
             Ops.run("ai_files.create", c.admin, %{
               "env_id" => c.env,
               "filename" => "in.jsonl",
               "purpose" => "batch",
               "content" => Base.encode64(content),
               "encoding" => "base64"
             })

    assert {:ok, %{files: [%{"id" => ^file_id}], next: nil}} =
             Ops.run("ai_files.list", c.admin, %{"env_id" => c.env})

    assert {:ok, %{"id" => batch_id, "status" => "in_progress"}} =
             Ops.run("ai_batches.create", c.admin, %{
               "env_id" => c.env,
               "input_file_id" => file_id,
               "endpoint" => "/v1/chat/completions"
             })

    assert {:ok, %{batches: [%{"id" => ^batch_id}]}} =
             Ops.run("ai_batches.list", c.admin, %{"env_id" => c.env, "status" => "in_progress"})

    assert {:ok, %{"status" => "cancelling"}} =
             Ops.run("ai_batches.cancel", c.admin, %{"env_id" => c.env, "batch_id" => batch_id})

    run(batch_id)

    assert {:ok, %{"status" => "cancelled"}} =
             Ops.run("ai_batches.get", c.admin, %{"env_id" => c.env, "batch_id" => batch_id})

    assert {:ok, %{"id" => ^file_id}} =
             Ops.run("ai_files.delete", c.admin, %{"env_id" => c.env, "file_id" => file_id})

    assert {:error, %{code: :not_found}} =
             Ops.run("ai_files.get", c.admin, %{"env_id" => c.env, "file_id" => file_id})
  end
end
