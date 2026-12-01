Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule KetWeb.AIVideosTest do
  # Video generation as async jobs (04 §24.4, #142) over a real listener against bench/mock-provider's job mode:
  # submit, poll to every terminal state, content (proxied and stored, with Range), cancel, expiry, the budget
  # reservation and its release, the single request row at the terminal state, signed callbacks with retries, resume
  # on another node, the ai_jobs.* Ops. Oban runs in manual testing mode; jobs are performed by the test. Shares the
  # key cache, the AI snapshot and the named Oban instance: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query

  alias Ket.{Actor, Keys, Ops, Repo, Secrets, Tenancy}
  alias Ket.AI.{Aliases, Budgets, Catalog, Job, Providers, Relay, Snapshot, Spend, Videos}
  alias Ket.AI.Jobs.{Video, VideoCallback}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.AIRecorded

  @moduletag :tmp_dir
  @fixture Path.expand("../../../bench/fixtures/ai/videos/poll_shapes.json", __DIR__)

  defmodule Hook do
    @moduledoc false
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    # answers with the next scripted status (then 200) and reports every delivery to the test
    @impl true
    def call(conn, %{test: test, script: script}) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      status =
        Agent.get_and_update(script, fn
          [s | rest] -> {s, rest}
          [] -> {200, []}
        end)

      send(test, {:hook, Map.new(conn.req_headers), body})
      Plug.Conn.send_resp(conn, status, "ok")
    end
  end

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:ket, Ket.AI)
    storage = Application.get_env(:ket, Ket.Storage)

    Application.put_env(:ket, Ket.AI,
      allow_hosts: ["127.0.0.1"],
      callback_allow_hosts: ["127.0.0.1"],
      keepalive_ms: 50
    )

    Application.put_env(:ket, Ket.Storage, root: dir)

    test_pid = self()
    handler = "ai-videos-test-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [[:ket, :ai, :request], [:ket, :ai, :budget, :reserve], [:ket, :ai, :budget, :release]],
      &__MODULE__.forward_event/4,
      test_pid
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      restore(Ket.AI, previous)
      restore(Ket.Storage, storage)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    script = start_supervised!({Agent, fn -> [] end})

    hook =
      start_supervised!(
        {Bandit,
         plug: {Hook, %{test: test_pid, script: script}},
         port: 0,
         ip: :loopback,
         startup_log: false},
        id: :hook
      )

    {:ok, {_, hook_port}} = ThousandIsland.listener_info(hook)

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
    # a vk key may use only the aliases its settings list (#82)
    {:ok, vk, _, _} =
      Budgets.create_virtual_key(
        env,
        org.id,
        %{name: "vk", allowed_aliases: ["video"]},
        nil
      )

    {:ok, vk2, _} = Keys.issue(%{kind: :vk, org_id: org.id, env_id: env.id, name: "vk2"})
    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base, settings, headers} <- [
            {"or", :openrouter, up <> "/api/v1", %{}, %{}},
            {"oai", :openai, up <> "/v1", %{"supports_video" => true},
             %{"x-mock-video-shape" => "openai"}},
            {"oai0", :openai, up <> "/v1", %{}, %{}},
            {"ant", :anthropic, up, %{}, %{}}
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
              headers: headers,
              api_key: "up-#{slug}"
            },
            "t"
          )

        {slug, row.id}
      end

    bandit =
      start_supervised!(
        {Bandit,
         plug: KetWeb.PathDispatch,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]},
        id: :ket
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)

    mem = Repo.insert!(%Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})

    %{
      env: env,
      org: org.id,
      prj: prj.id,
      target: target,
      port: port,
      providers: providers,
      sk: sk,
      vk: vk,
      vk2: vk2,
      script: script,
      hook: "http://127.0.0.1:#{hook_port}/hook",
      admin: %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-1"}
    }
  end

  defp restore(key, nil), do: Application.delete_env(:ket, key)
  defp restore(key, value), do: Application.put_env(:ket, key, value)

  @doc false
  def forward_event([:ket, :ai, :request], measurements, meta, pid),
    do: send(pid, {:ai, measurements, meta})

  def forward_event([:ket, :ai, :budget, what], measurements, meta, pid),
    do: send(pid, {:budget, what, measurements, meta})

  # --- helpers ------------------------------------------------------------------------------------------------------

  defp request(c, method, path, body, key, headers \\ []) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", c.port, mode: :passive)

    {:ok, conn, ref} =
      Mint.HTTP.request(
        conn,
        method,
        path,
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> key} | headers],
        if(body, do: JSON.encode!(body))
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

  defp video(c, model, extra \\ %{}, key \\ nil),
    do:
      request(
        c,
        "POST",
        "/ai/v1/videos",
        Map.merge(%{"model" => model, "prompt" => "a fox"}, extra),
        key || c.sk
      )

  defp allow(c, slug, model),
    do: {:ok, _} = Providers.set_direct(c.env.id, c.providers[slug], model, true, :cancel)

  defp price(c, slug, model, data),
    do:
      {:ok, _} = Catalog.override(c.prj, c.providers[slug], model, Map.put(data, "kind", "video"))

  defp knobs(c, slug, headers),
    do: {:ok, _, _} = Providers.update(c.target, c.providers[slug], %{headers: headers}, "t")

  defp perform(id), do: Oban.Testing.perform_job(Video, %{"id" => id}, repo: Repo.impl())

  defp jobs(worker),
    do: Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(worker), order_by: j.id))

  # every request the mock saw so far (each call above is synchronous)
  defp upstreams(acc \\ []) do
    receive do
      {:mock_request, r} -> upstreams([r | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp event do
    assert_receive {:ai, _m, meta}, 5_000
    meta
  end

  defp header(r, name), do: for({^name, v} <- r.headers, do: v) |> List.first()

  defp uid(rid), do: Repo.get!(Job, rid).upstream_job_id

  # --- lifecycle ----------------------------------------------------------------------------------------------------

  test "submit, poll to completed, content: one request row at the end, the reservation released",
       c do
    AIRecorded.attach()
    allow(c, "or", "veo")

    price(c, "or", "veo", %{
      "price_video_second" => 100_000,
      "unit_prices" => %{"video_second" => %{"1080p" => 300_000}}
    })

    r = video(c, "or/veo", %{"duration" => 6, "resolution" => "1080p"})
    assert r.status == 202, r.body
    rid = r.json["id"]

    assert %{"object" => "video.job", "status" => "queued", "model" => "or/veo"} = r.json
    assert r.json["polling_url"] == "/ai/v1/videos/#{rid}"
    assert header(r, "ket-request-id") == rid
    assert header(r, "ket-upstream-model") == "veo"

    assert [%{method: "POST", path: "/api/v1/videos", body: body}] = upstreams()

    assert JSON.decode!(body) == %{
             "model" => "veo",
             "prompt" => "a fox",
             "duration" => 6,
             "resolution" => "1080p"
           }

    # duration × unit_prices.video_second["1080p"] is held while the job runs
    assert_receive {:budget, :reserve, %{micros: 1_800_000}, %{request_id: ^rid}}
    assert Videos.reserved(c.env.id) == 1_800_000
    refute_received {:ai, _, _}
    assert [%{args: %{"id" => ^rid}}] = jobs(Video)

    g = request(c, "GET", "/ai/v1/videos/#{rid}", nil, c.sk)
    assert %{"status" => "queued", "outputs" => []} = g.json

    assert {:snooze, 2} = perform(rid)
    uid = uid(rid)
    assert [%{method: "GET", path: path}] = upstreams()
    assert path == "/api/v1/videos/#{uid}"
    assert %Job{status: :in_progress, polls: 1, progress: 50} = Repo.get!(Job, rid)

    assert :ok = perform(rid)
    upstreams()

    meta = event()

    assert %{
             request_id: ^rid,
             model_kind: :video,
             status: :ok,
             job_status: :completed,
             usage: %{video_seconds: 6},
             usage_estimated: false,
             cost_micros: 100_000,
             cost_variant: "1080p",
             ts: %DateTime{},
             provider_id: provider_id
           } = meta

    assert provider_id == c.providers["or"]
    assert [%{index: 0, mime: "video/mp4"}] = meta.outputs
    # the job's one row (the submit wrote none), counted once at its final cost
    assert AIRecorded.recorded_once(nil).request_id == rid
    assert %{requests: 1, cost_micros: 100_000} = Spend.current(c.env.id, :env, nil).day
    assert_receive {:budget, :release, %{micros: 1_800_000}, %{request_id: ^rid}}
    assert Videos.reserved(c.env.id) == 0

    g = request(c, "GET", "/ai/v1/videos/#{rid}", nil, c.sk)

    assert %{
             "status" => "completed",
             "progress" => 100,
             "usage" => %{"video_seconds" => 6, "cost" => 0.1, "cost_micros" => 100_000},
             "outputs" => [
               %{"index" => 0, "mime" => "video/mp4", "stored" => false, "url" => content}
             ]
           } = g.json

    assert content == "/ai/v1/videos/#{rid}/content?index=0"
    refute Map.has_key?(g.json, "error")

    # proxied from the provider with Ket's provider key
    ct = request(c, "GET", content, nil, c.sk)
    assert ct.status == 200
    assert ct.body == KetMock.Provider.video_bytes()
    assert header(ct, "content-type") == "video/mp4"
    assert [%{path: cpath, headers: uh}] = upstreams()
    assert cpath == "/videos/#{uid}/content"
    assert {"authorization", "Bearer up-or"} in uh

    ct = request(c, "GET", content, nil, c.sk, [{"range", "bytes=0-15"}])
    assert ct.status == 206
    assert header(ct, "content-range") == "bytes 0-15/64"
    assert ct.body == binary_part(KetMock.Provider.video_bytes(), 0, 16)
    assert [%{headers: uh}] = upstreams()
    assert {"range", "bytes=0-15"} in uh

    # a late poll of a finished job changes nothing
    assert :ok = perform(rid)
    assert upstreams() == []
    refute_received {:ai, _, _}
    refute_received {:ai_recorded, _, _}
  end

  test "an openai-type server: seconds and size filled in, catalog-priced usage, the default content route",
       c do
    allow(c, "oai", "sora-x")
    price(c, "oai", "sora-x", %{"price_video_second" => 100_000})

    r = video(c, "oai/sora-x", %{"duration" => 4, "resolution" => "1280x720"})
    assert r.status == 202, r.body
    rid = r.json["id"]
    assert [%{path: "/v1/videos", body: body}] = upstreams()

    assert %{"model" => "sora-x", "seconds" => "4", "size" => "1280x720", "duration" => 4} =
             JSON.decode!(body)

    assert_receive {:budget, :reserve, %{micros: 400_000}, _}
    assert {:snooze, 2} = perform(rid)
    assert :ok = perform(rid)
    upstreams()

    assert %{usage: %{video_seconds: 4}, usage_estimated: false, cost_micros: 400_000} = event()

    ct = request(c, "GET", "/ai/v1/videos/#{rid}/content", nil, c.sk)
    assert ct.status == 200
    assert [%{path: path, query: "index=0"}] = upstreams()
    assert path == "/v1/videos/#{uid(rid)}/content"
  end

  test "a failed job: the error, no cost, the reservation released, a signed callback with retries",
       c do
    knobs(c, "or", %{"x-mock-video-fail" => "1"})
    allow(c, "or", "veo")
    price(c, "or", "veo", %{"price_video_second" => 100_000})

    r = video(c, "or/veo", %{"callback_url" => c.hook})
    assert r.status == 202, r.body
    rid = r.json["id"]
    assert [%{body: body}] = upstreams()
    refute Map.has_key?(JSON.decode!(body), "callback_url")
    assert Repo.get!(Job, rid).callback_url == c.hook
    assert_receive {:budget, :reserve, %{micros: 800_000}, _}

    assert {:snooze, _} = perform(rid)
    assert :ok = perform(rid)

    assert %{status: :upstream_error, job_status: :failed, error: "mock_failure", cost_micros: 0} =
             event()

    assert_receive {:budget, :release, %{micros: 800_000}, _}

    g = request(c, "GET", "/ai/v1/videos/#{rid}", nil, c.sk)
    assert %{"status" => "failed", "error" => %{"code" => "mock_failure"}} = g.json
    assert request(c, "GET", "/ai/v1/videos/#{rid}/content", nil, c.sk).status == 409

    assert [cb] = jobs(VideoCallback)
    Agent.update(c.script, fn _ -> [500] end)

    assert {:error, "callback answered 500"} =
             Oban.Testing.perform_job(VideoCallback, cb.args, repo: Repo.impl())

    assert_receive {:hook, _, _}
    assert :ok = Oban.Testing.perform_job(VideoCallback, cb.args, repo: Repo.impl())
    assert_receive {:hook, h, raw}

    assert h["ket-idempotency-key"] == "#{rid}:failed"
    assert {:ok, secret} = Secrets.value(c.prj, c.env.id, Videos.secret_name())
    assert ["t=" <> ts, "v1=" <> sig] = String.split(h["ket-signature"], ",")
    mac = :crypto.mac(:hmac, :sha256, secret, ts <> "." <> raw) |> Base.encode16(case: :lower)
    assert sig == mac

    assert %{
             "type" => "video.generation.failed",
             "data" => %{
               "id" => ^rid,
               "status" => "failed",
               "error" => %{"code" => "mock_failure"}
             }
           } = JSON.decode!(raw)

    # the secret is made once and reused
    assert {:ok, ^secret} = Videos.callback_secret(c.org, c.prj, c.env.id)
    assert VideoCallback.schedule() |> length() == 5
  end

  test "DELETE cancels at the provider; vk keys see their own jobs and need callback hosts; expiry",
       c do
    {:ok, _} = Aliases.create(c.prj, %{slug: "video", kind: "video"})

    {:ok, _} =
      Aliases.set_targets(c.env.id, "video", %{
        targets: [%{provider_id: c.providers["or"], upstream_model: "veo"}]
      })

    r = video(c, "video", %{}, c.vk)
    assert r.status == 202, r.body
    rid = r.json["id"]
    assert r.json["model"] == "video"
    upstreams()

    assert request(c, "GET", "/ai/v1/videos/#{rid}", nil, c.vk2).status == 404
    assert request(c, "GET", "/ai/v1/videos/#{rid}", nil, c.sk).status == 200
    assert request(c, "GET", "/ai/v1/videos", nil, c.vk2).json["data"] == []
    assert [%{"id" => ^rid}] = request(c, "GET", "/ai/v1/videos", nil, c.vk).json["data"]
    assert request(c, "DELETE", "/ai/v1/videos/#{rid}", nil, c.vk2).status == 404

    d = request(c, "DELETE", "/ai/v1/videos/#{rid}", nil, c.vk)
    assert d.status == 200
    assert %{"status" => "cancelled", "deleted" => true} = d.json
    assert [%{method: "DELETE", path: path}] = upstreams()
    assert path == "/api/v1/videos/#{uid(rid)}"
    assert %{status: :cancelled, job_status: :cancelled, cost_micros: 0} = event()
    assert_receive {:budget, :release, _, %{request_id: ^rid}}
    assert request(c, "GET", "/ai/v1/videos/#{rid}/content", nil, c.vk).status == 409
    assert :ok = perform(rid)

    # a vk key names a callback only on its callback_hosts (none in its settings here)
    r = video(c, "video", %{"callback_url" => "https://hooks.example.com/x"}, c.vk)
    assert r.status == 400
    assert r.json["error"]["message"] =~ "callback_hosts"
    assert upstreams() == []
    assert Videos.host_allowed?(["*.example.com"], "https://hooks.example.com/x")
    refute Videos.host_allowed?(["*.example.com"], "http://hooks.example.com/x")
    refute Videos.host_allowed?(["example.com"], "https://evil.com/x")
    assert Videos.host_allowed?(["Example.com"], "https://EXAMPLE.com/x")

    assert :ok =
             Videos.callback_ok(
               %{"callback_url" => "https://a.example.com/h"},
               %{kind: :vk, key_id: "k"},
               %{
                 limits: %{vks: %{"k" => %{callback_hosts: ["*.example.com"]}}}
               }
             )

    # past expires_at the provider job is cancelled and the job ends expired
    knobs(c, "or", %{"x-mock-video-hang" => "1"})
    allow(c, "or", "veo")
    r = video(c, "or/veo")
    rid = r.json["id"]
    assert {:snooze, 2} = perform(rid)
    assert {:snooze, 4} = perform(rid)
    assert Repo.get!(Job, rid).status == :in_progress
    upstreams()

    Repo.update_all(from(j in Job, where: j.id == ^rid),
      set: [expires_at: DateTime.add(DateTime.utc_now(), -1, :second)]
    )

    assert :ok = perform(rid)
    assert [%{method: "DELETE"}] = upstreams()
    assert %{status: :expired, job_status: :expired, error: "expired"} = event()

    assert %{"status" => "expired", "error" => %{"code" => "expired"}} =
             request(c, "GET", "/ai/v1/videos/#{rid}", nil, c.sk).json
  end

  test "media storage: content from the stored copy with Range, DELETE removes it; an expired provider copy is 410",
       c do
    {:ok, _} = Tenancy.update_environment(c.env, %{settings: %{"ai" => %{"store_media" => true}}})
    Snapshot.flush(c.env.id, nil)
    allow(c, "or", "veo")

    rid = video(c, "or/veo").json["id"]
    assert {:snooze, _} = perform(rid)
    assert :ok = perform(rid)
    assert [_submit, _poll, _poll2, %{path: "/videos/" <> _}] = upstreams()

    meta = event()
    assert [%{index: 0, mime: "video/mp4", bytes: 64, ref: ref}] = meta.outputs
    assert meta.media_bytes_out == 64
    assert {:ok, bytes} = Ket.Storage.get(ref)
    assert bytes == KetMock.Provider.video_bytes()

    content = "/ai/v1/videos/#{rid}/content"
    ct = request(c, "GET", content, nil, c.sk)
    assert ct.status == 200
    assert ct.body == bytes
    assert header(ct, "accept-ranges") == "bytes"
    assert upstreams() == []

    ct = request(c, "GET", content, nil, c.sk, [{"range", "bytes=60-"}])
    assert ct.status == 206
    assert header(ct, "content-range") == "bytes 60-63/64"
    assert ct.body == binary_part(bytes, 60, 4)

    assert request(c, "GET", content, nil, c.sk, [{"range", "bytes=-8"}]).body ==
             binary_part(bytes, 56, 8)

    assert request(c, "GET", content, nil, c.sk, [{"range", "bytes=70-"}]).status == 416

    # the media outputs route reads the same manifest
    o = request(c, "GET", "/ai/v1/outputs/#{rid}/0", nil, c.sk)
    assert o.status == 200 and o.body == bytes

    d = request(c, "DELETE", "/ai/v1/videos/#{rid}", nil, c.sk)

    assert %{"status" => "completed", "deleted" => true, "outputs" => [%{"stored" => false}]} =
             d.json

    assert {:error, _} = Ket.Storage.get(ref)
    refute_received {:ai, _, _}

    # nothing stored now: proxied from the provider again
    assert request(c, "GET", content, nil, c.sk).status == 200
    assert [_] = upstreams()

    # nothing stored and the provider's copy gone
    {:ok, _} =
      Tenancy.update_environment(Tenancy.get_environment(c.env.id), %{
        settings: %{"ai" => %{"store_media" => false}}
      })

    Snapshot.flush(c.env.id, nil)
    knobs(c, "or", %{"x-mock-video-gone" => "1"})
    allow(c, "or", "veo")
    rid = video(c, "or/veo").json["id"]
    perform(rid)
    assert :ok = perform(rid)
    event()
    ct = request(c, "GET", "/ai/v1/videos/#{rid}/content", nil, c.sk)
    assert ct.status == 410
    assert ct.json["error"]["code"] == "output_expired"
  end

  test "a job resumes on another node: the sweep re-enqueues a late poll once, the terminal state settles once",
       c do
    {:ok, _} =
      Tenancy.update_environment(c.env, %{settings: %{"ai" => %{"video_job_ttl_min" => 5}}})

    Snapshot.flush(c.env.id, nil)
    allow(c, "or", "veo")
    rid = video(c, "or/veo").json["id"]
    upstreams()

    j = Repo.get!(Job, rid)
    assert DateTime.diff(j.expires_at, j.inserted_at) in 299..301

    # the node that held the poll is gone, and its Oban row with it
    Repo.delete_all(from(o in Oban.Job))
    assert {:ok, 0} = Videos.sweep()

    Repo.update_all(from(x in Job, where: x.id == ^rid),
      set: [next_poll_at: DateTime.add(DateTime.utc_now(), -300, :second)]
    )

    assert {:ok, 1} = Videos.sweep()
    assert {:ok, 1} = Videos.sweep()
    assert [%{args: %{"id" => ^rid}}] = jobs(Video)

    # a cold snapshot on the new node
    Snapshot.flush(c.env.id, nil)
    assert {:snooze, _} = perform(rid)
    assert :ok = perform(rid)
    assert %{request_id: ^rid, job_status: :completed} = event()
    assert :ok = perform(rid)
    refute_received {:ai, _, _}
    assert {:ok, 0} = Videos.sweep()
  end

  # --- validation, kinds, Ops ---------------------------------------------------------------------------------------

  test "request validation, kinds and unknown jobs", c do
    allow(c, "or", "veo")

    for extra <- [
          %{"prompt" => ""},
          %{"duration" => 0},
          %{"duration" => 601},
          %{"duration" => "8"},
          %{"generate_audio" => "yes"},
          %{"callback_url" => "ftp://x"},
          %{"image" => 3},
          %{"resolution" => 720}
        ] do
      r = video(c, "or/veo", extra)
      assert r.status == 400, inspect(extra)
      assert r.json["error"]["code"] == "invalid_input", inspect(extra)
    end

    assert upstreams() == []

    for {slug, model} <- [{"ant", "claude-x"}, {"oai0", "sora-x"}] do
      allow(c, slug, model)
      r = video(c, "#{slug}/#{model}")
      assert r.status == 400
      assert r.json["error"]["code"] == "unsupported_feature"
    end

    allow(c, "or", "openai/gpt-4o-mini")
    r = video(c, "or/openai/gpt-4o-mini")
    assert r.status == 400
    assert r.json["error"]["message"] =~ "chat model"

    for id <- ["air_nope", Ket.ID.generate("air")] do
      r = request(c, "GET", "/ai/v1/videos/#{id}", nil, c.sk)
      assert r.status == 404
      assert r.json["error"]["code"] == "not_found"
    end

    # a provider error before acceptance is answered at once: no job
    knobs(c, "or", %{"x-mock-status" => "400"})
    r = video(c, "or/veo")
    assert r.status == 400
    assert %{status: :upstream_error, model_kind: :video} = event()
    assert Repo.all(Job) == []
  end

  test "ai_jobs.list, ai_jobs.get and ai_jobs.cancel", c do
    knobs(c, "or", %{"x-mock-video-hang" => "1"})
    allow(c, "or", "veo")
    rid = video(c, "or/veo", %{"duration" => 5}).json["id"]
    upstreams()

    assert {:ok, %{jobs: [%{id: ^rid, status: "queued", params: params}], next: nil}} =
             Ops.run("ai_jobs.list", c.admin, %{"env_id" => c.env.id})

    assert params == %{"prompt" => "a fox", "duration" => 5}

    assert {:ok, %{jobs: []}} =
             Ops.run("ai_jobs.list", c.admin, %{"env_id" => c.env.id, "status" => "completed"})

    assert {:ok, %{id: ^rid, kind: "video", key_kind: "sk"}} =
             Ops.run("ai_jobs.get", c.admin, %{"env_id" => c.env.id, "id" => rid})

    assert {:ok, %{status: "cancelled"}} =
             Ops.run("ai_jobs.cancel", c.admin, %{"env_id" => c.env.id, "id" => rid})

    assert [%{method: "DELETE"}] = upstreams()
    assert %{job_status: :cancelled} = event()

    assert {:error, %{code: :not_found}} =
             Ops.run("ai_jobs.get", c.admin, %{
               "env_id" => c.env.id,
               "id" => Ket.ID.generate("air")
             })
  end

  # --- review fixes (#142) --------------------------------------------------------------------------------------------

  defp provider(c, slug),
    do:
      c.env.id
      |> Snapshot.get()
      |> Map.get(:providers)
      |> Map.values()
      |> Enum.find(&(&1.id == c.providers[slug]))

  test "content requests: the provider key only to the base URL's origin, other URLs barred from private networks",
       c do
    p = provider(c, "or")
    j = %Job{upstream_job_id: "u1"}
    port = URI.parse(p.base_url).port

    own = Videos.content_request(p, j, %{"index" => 0, "url" => "/api/v1/videos/u1/content"})
    assert {"authorization", "Bearer up-or"} in own.headers
    assert own.allow_private

    for url <- [
          "https://127.0.0.1:#{port}/x",
          "http://127.0.0.1:1/x",
          "http://10.0.0.5:8080/internal"
        ] do
      r = Videos.content_request(p, j, %{"index" => 0, "url" => url})
      assert r.headers == [] and r.allow_private == false, url
    end

    r = Videos.content_request(p, j, %{"index" => 0, "url" => "http://10.0.0.5:8080/internal"})
    assert {:error, {:blocked, _}} = Relay.open(r, ttfb_ms: 1_000)
  end

  test "outputs capped at 10; stored params redacted and bounded; OpenAI seconds/size from the priced fields" do
    urls = for i <- 1..50, do: "https://cdn.example/#{i}"
    assert length(Videos.parse(%{"status" => "completed", "unsigned_urls" => urls}).outputs) == 10

    assert length(
             Videos.parse(%{
               "status" => "completed",
               "outputs" => Enum.map(urls, &%{"url" => &1})
             }).outputs
           ) == 10

    p =
      Videos.params(%{
        "model" => "m",
        "prompt" => String.duplicate("€", 1000),
        "duration" => 4,
        "extra" => ["data:image/png;base64,AAAA"],
        "image" => "data:x"
      })

    assert byte_size(p["prompt"]) == 1998 and String.valid?(p["prompt"])
    assert p["extra"] == [%{"$media" => %{"bytes" => 26}}]
    assert p["image"] == %{"$media" => %{"bytes" => 6}}
    refute Map.has_key?(p, "model")

    big =
      for i <- 1..20,
          into: %{"duration" => 4, "resolution" => "720p"},
          do: {"k#{i}", String.duplicate("x", 1500)}

    assert Videos.params(big) == %{"duration" => 4, "resolution" => "720p", "$truncated" => true}

    alias Ket.AI.Adapter.OpenAI

    assert %{"seconds" => "1", "size" => "1280x720"} =
             OpenAI.video_body(%{
               "duration" => 1,
               "resolution" => "1280x720",
               "seconds" => "60",
               "size" => "1920x1080"
             })

    assert %{"seconds" => "8"} = OpenAI.video_body(%{"seconds" => "60"})
    assert %{"seconds" => "5"} = OpenAI.video_body(%{"duration" => 4.5})

    # OpenAI prices the size it renders; others the resolution
    data = %{
      "price_video_second" => 1,
      "unit_prices" => %{"video_second" => %{"1920x1080" => 500}}
    }

    body = %{"size" => "1920x1080", "resolution" => "720p"}
    assert Videos.estimate(data, body, 2, :openai) == 1000
    assert Videos.estimate(data, body, 2, :openrouter) == 2
  end

  test "a poll that loses the race to DELETE leaves no stored copy behind", c do
    {:ok, _} = Tenancy.update_environment(c.env, %{settings: %{"ai" => %{"store_media" => true}}})
    Snapshot.flush(c.env.id, nil)
    allow(c, "or", "veo")

    rid = video(c, "or/veo").json["id"]
    open = Repo.get!(Job, rid)
    assert {:snooze, _} = perform(rid)
    assert :ok = perform(rid)
    assert [%{ref: ref}] = event().outputs

    assert request(c, "DELETE", "/ai/v1/videos/#{rid}", nil, c.sk).status == 200
    assert {:error, _} = Ket.Storage.get(ref)
    upstreams()

    # a second poller that read the job while it was open stores the outputs again, then finds it settled
    assert {:ok, %Job{status: :completed}} =
             Videos.finish(open, :completed, %{outputs: []}, provider(c, "or"))

    assert [%{path: "/api/v1/videos/" <> _}] = upstreams()
    assert {:error, _} = Ket.Storage.get(ref)
    assert request(c, "GET", "/ai/v1/outputs/#{rid}/0", nil, c.sk).status == 404
    refute_received {:ai, _, _}
  end

  test "provider answers of every shape parse the same way (handwritten fixtures)" do
    for %{"name" => name, "body" => body, "expect" => e} <-
          @fixture |> File.read!() |> JSON.decode!() |> Map.fetch!("cases") do
      f = Videos.parse(body)
      assert to_string(f.status || "") == to_string(e["status"] || ""), name
      assert f.progress == e["progress"], name
      assert f.outputs == e["outputs"], name
      assert f.usage.video_seconds == e["video_seconds"], name
      assert f.usage.upstream_cost_micros == e["cost_micros"], name
      assert f.error == e["error"], name
    end

    assert KetWeb.AI.Videos.range("bytes=0-9", 64) == {:ok, 0, 10}
    assert KetWeb.AI.Videos.range("bytes=10-999", 64) == {:ok, 10, 54}
    assert KetWeb.AI.Videos.range("bytes=-100", 64) == {:ok, 0, 64}
    assert KetWeb.AI.Videos.range("bytes=0-1,4-5", 64) == :none
    assert KetWeb.AI.Videos.range("items=0-1", 64) == :none
    assert KetWeb.AI.Videos.range("bytes=9-3", 64) == :invalid
    assert KetWeb.AI.Videos.range("bytes=64-", 64) == :invalid
    assert KetWeb.AI.Videos.range(nil, 64) == :none
  end
end
