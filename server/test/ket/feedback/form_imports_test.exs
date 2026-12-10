defmodule Ket.Feedback.FormImportsTest do
  # Form platform imports (14 Part B, #271, #272) against `Ket.Test.FakeForms` and the recorded fixtures: every
  # platform imports the form and its responses idempotently with the respondent linked from the hidden field;
  # a signed Typeform webhook, a Google Forms Pub/Sub push, a Formbricks Standard Webhooks push and a Power
  # Automate post to a form webhook each land through the inbound endpoint; LimeSurvey resumes from its cursor;
  # NPS / CSAT of imported responses equal the native ones; feedback.surveyResponse fires for live responses only.
  # The app env, Oban and the hook registry are node-global: not async.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.Feedback.{Entry, Imports, Ingest, Settings, Survey, Surveys}
  alias Ket.Feedback.Jobs.Submitted
  alias Ket.Integrations
  alias Ket.Integrations.{Forms, Integration, Run}
  alias Ket.Integrations.Kinds.Forms.FormWebhook
  alias Ket.Ops
  alias Ket.Scripts.{Dispatch, Runtime}
  alias Ket.Scripts.Dispatch.DurableBuffer
  alias Ket.Test.{ConnectorsFixture, FakeForms}
  alias Ket.Webhooks
  alias Ket.Webhooks.{Incoming, Verify}

  @moduletag :capture_log

  setup do
    fake = FakeForms.start()

    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    Application.put_env(:ket, Forms,
      base_urls: FakeForms.base_urls(fake),
      allow_hosts: ["127.0.0.1"],
      tries: 1
    )

    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))

    on_exit(fn ->
      FakeForms.stop(fake)
      Application.delete_env(:ket, Forms)
      Application.put_env(:ket, :boot, boot)
    end)

    c = ConnectorsFixture.tenancy()
    Map.merge(c, %{fake: fake, target: %{org_id: c.org, project_id: c.project, env_id: nil}})
  end

  defp platforms(fake),
    do: [
      {"typeform", %{}, %{"token" => "tf-token"}, "tf1"},
      {"google_forms", %{"client_id" => "cid"},
       %{"client_secret" => "cs", "refresh_token" => "rt"}, "gf1"},
      {"tally", %{}, %{"api_key" => "tally-key"}, "tl1"},
      {"jotform", %{}, %{"api_key" => "jot-key"}, "jf1"},
      {"surveymonkey", %{}, %{"token" => "sm-token"}, "sm1"},
      {"formbricks", %{}, %{"api_key" => "fb-key"}, "fb1"},
      {"limesurvey", %{"api_url" => fake.url <> "/limesurvey", "username" => "lime"},
       %{"password" => "lime-pass"}, "123456"},
      {"fillout", %{}, %{"api_key" => "fo-key"}, "fo1"}
    ]

  defp install!(c, kind, config, creds) do
    {:ok, i, _secret} =
      Integrations.create(
        c.target,
        %{kind: kind, name: kind, config: config, credentials: creds},
        "test"
      )

    i
  end

  defp survey!(c, key) do
    q = [%{"id" => "nps", "type" => "nps", "prompt" => "Recommend us?"}]

    {:ok, s} =
      Ops.run("surveys.create", c.admin, %{
        "project_id" => c.project,
        "key" => key,
        "name" => key,
        "questions" => q
      })

    {:ok, _} =
      Ops.run("surveys.set_state", c.admin, %{
        "env_id" => c.env,
        "survey_id" => s.id,
        "status" => "active"
      })

    s
  end

  # links survey `key` to the platform form, serves the user's token, backfills and runs the import
  defp linked!(c, {kind, config, creds, form}, key, attrs \\ %{}) do
    i = install!(c, kind, config, creds)
    s = survey!(c, key)

    {:ok, _s, _} =
      Imports.link(
        c.target,
        s.id,
        Map.merge(%{integration: i.id, form_id: form, backfill: false}, attrs),
        "test"
      )

    FakeForms.put(c.fake, :token, Imports.token(c.env, s.id, {"u", "user_42"}))
    {i, Repo.get!(Survey, s.id)}
  end

  defp import!(c, s, kind) do
    {:ok, run} = Imports.import_now(%{c.target | env_id: c.env}, s.id, kind, "test")
    :ok = Integrations.perform_run(run.id)
    Repo.get!(Run, run.id)
  end

  defp entries(s),
    do: Repo.all(from(e in Entry, where: e.survey_id == ^s.id, order_by: e.inserted_at))

  defp qid(s, type), do: Enum.find(s.external["mapping"], &(&1["type"] == type))["id"]

  test "every platform imports its form and responses idempotently, linked through the hidden field",
       c do
    for {kind, _, _, _} = p <- platforms(c.fake) do
      {_i, s} = linked!(c, p, "nps-" <> String.replace(kind, "_", "-"))
      assert qid(s, "nps"), "#{kind}: no NPS question in #{inspect(s.external["mapping"])}"
      assert qid(s, "rating"), "#{kind}: no rating question"

      assert Enum.any?(s.external["mapping"], &(&1["type"] == "skip")),
             "#{kind}: the unmappable question"

      run = import!(c, s, :backfill)
      assert run.status == :ok, "#{kind}: #{run.error}"
      assert run.stats["imported"] == 2, "#{kind}: #{inspect(run.stats)}"

      [linked, unlinked] = entries(s)
      assert linked.source == "survey"
      assert linked.app_user_id == "user_42", kind
      assert linked.metadata["answers"][qid(s, "nps")] == 9, kind
      assert linked.metadata["answers"][qid(s, "rating")] == 4, kind
      assert %{"platform" => ^kind, "backfill" => true} = linked.metadata["import"]
      refute Map.has_key?(linked.metadata["import"]["raw"] || %{}, "ket_respondent")
      assert unlinked.app_user_id == nil
      assert unlinked.metadata["import"]["unlinked_reason"] == "missing", kind
      assert unlinked.metadata["answers"][qid(s, "nps")] == 3, kind

      # a poll and a second backfill collapse onto the same rows
      assert import!(c, s, :sync).status == :ok
      assert import!(c, s, :backfill).stats["duplicates"] == 2, kind
      assert length(entries(s)) == 2, kind
    end
  end

  test "imported NPS and CSAT results equal native responses with the same answers", c do
    {_i, s} = linked!(c, hd(platforms(c.fake)), "imported")
    sat = Enum.find(s.external["mapping"], &(&1["type"] == "rating"))

    mapping =
      for e <- s.external["mapping"],
          do: if(e["ref"] == sat["ref"], do: %{e | "type" => "csat"}, else: e)

    {:ok, s, _} = Imports.update_mapping(c.target, s.id, %{mapping: mapping})
    import!(c, s, :backfill)

    native = survey!(c, "native")
    {:ok, {_, native}} = Surveys.update(c.project, native.id, %{questions: s.questions})

    for {n, sat_v} <- [{9, 4}, {3, 2}] do
      answers = %{qid(s, "nps") => n, qid(s, "csat") => sat_v}

      f = %{
        id: Ecto.UUID.generate(),
        source: "survey",
        metadata: %{"survey_id" => native.id, "answers" => answers}
      }

      assert {:ok, %{duplicate: false}} = Ingest.create(c.env, f)
    end

    strip = fn r ->
      for q <- r.questions, q.type in ~w(nps csat), do: Map.drop(q, [:id, :prompt])
    end

    imported = Surveys.results(c.env, Repo.get!(Survey, s.id))
    assert imported.responses == 2
    assert strip.(imported) == strip.(Surveys.results(c.env, native))
  end

  test "a signed Typeform webhook lands one response linked to its user; a bad signature is refused",
       c do
    {i, s} = linked!(c, hd(platforms(c.fake)), "tf-hook")
    assert %{"status" => "registered"} = s.external["push"]

    assert Enum.any?(
             FakeForms.log(c.fake),
             &match?({"PUT", "/typeform/forms/tf1/webhooks/ket-" <> _, _, _}, &1)
           )

    item =
      FakeForms.fixture("typeform")["responses"]
      |> hd()
      |> Map.merge(%{
        "token" => "tr9",
        "response_id" => "tr9",
        "submitted_at" => "2026-12-02T09:00:00Z"
      })
      |> put_in(["hidden", "ket_respondent"], Imports.token(c.env, s.id, {"u", "user_7"}))

    body =
      Jason.encode!(%{
        "event_type" => "form_response",
        "form_response" => Map.put(item, "form_id", "tf1")
      })

    e = Repo.get!(Incoming, Repo.get!(Integration, i.id).whk_id)
    sig = "sha256=" <> Base.encode64(:crypto.mac(:hmac, :sha256, e.secret, body))

    assert {:error, _} =
             Webhooks.receive_incoming(e, [{"typeform-signature", "sha256=AAAA"}], body)

    assert {:ok, args, _} = Webhooks.receive_incoming(e, [{"typeform-signature", sig}], body)
    assert :ok = receive!(i, args)

    assert [row] = entries(s)
    assert row.source == "survey"
    assert row.app_user_id == "user_7"
    assert %{"platform" => "typeform", "response_id" => "tr9"} = row.metadata["import"]
    refute Map.has_key?(row.metadata["import"], "backfill")
  end

  defp key_url(e), do: Webhooks.incoming_url(e) <> "?" <> URI.encode_query(%{"key" => e.secret})

  defp receive!(i, args),
    do:
      args
      |> Map.put(:int, i.id)
      |> Jason.encode!()
      |> Jason.decode!()
      |> Integrations.perform_receive()

  test "a Google Forms Pub/Sub push polls the form; the URL key is checked", c do
    {i, s} = linked!(c, Enum.at(platforms(c.fake), 1), "gf-push")
    e = Repo.get!(Incoming, Repo.get!(Integration, i.id).whk_id)
    url = Webhooks.incoming_url(e)

    msg = %{
      "attributes" => %{"eventType" => "RESPONSES", "formId" => "gf1", "watchId" => "w-responses"}
    }

    body =
      Jason.encode!(%{
        "message" => Map.put(msg, "messageId", "1"),
        "subscription" => "projects/p/subscriptions/s"
      })

    assert {:error, _} = Webhooks.receive_incoming(e, [], body, url: url <> "?key=wrong")

    assert {:ok, args, _} =
             Webhooks.receive_incoming(e, [], body,
               url: url <> "?" <> URI.encode_query(%{"key" => e.secret})
             )

    assert :ok = receive!(i, args)

    assert [linked, _] = entries(s)
    assert linked.app_user_id == "user_42"
    assert linked.metadata["import"]["platform"] == "google_forms"
  end

  test "Formbricks adopts the platform's signing secret and takes Standard Webhooks pushes", c do
    secret = "whsec_" <> Base.encode64(:crypto.strong_rand_bytes(32))
    FakeForms.put(c.fake, :formbricks_secret, secret)
    {i, s} = linked!(c, Enum.at(platforms(c.fake), 5), "fb-push")
    e = Repo.get!(Incoming, Repo.get!(Integration, i.id).whk_id)
    assert e.secret == secret

    r = FakeForms.fixture("formbricks")["responses"] |> hd() |> Map.put("id", "fr9")
    body = Jason.encode!(%{"event" => "responseFinished", "data" => r})
    {id, ts} = {"msg_1", Integer.to_string(System.os_time(:second))}
    "whsec_" <> key = secret

    sig =
      "v1," <>
        Base.encode64(:crypto.mac(:hmac, :sha256, Base.decode64!(key), "#{id}.#{ts}.#{body}"))

    headers = [{"webhook-id", id}, {"webhook-timestamp", ts}, {"webhook-signature", sig}]

    assert {:ok, args, _} = Webhooks.receive_incoming(e, headers, body)
    assert :ok = receive!(i, args)
    assert [row] = entries(s)
    assert row.metadata["import"]["response_id"] == "fr9"
  end

  test "Jotform and Fillout pushes name a submission that Ket re-fetches", c do
    {i, s} = linked!(c, Enum.at(platforms(c.fake), 3), "jot-push")
    e = Repo.get!(Incoming, Repo.get!(Integration, i.id).whk_id)
    body = "formID=jf1&submissionID=js1&rawRequest=%7B%7D"
    {:ok, args, _} = Webhooks.receive_incoming(e, [], body, url: key_url(e))
    assert :ok = receive!(i, args)
    assert [%{app_user_id: "user_42"}] = entries(s)

    {i, s} = linked!(c, List.last(platforms(c.fake)), "fillout-push")
    e = Repo.get!(Incoming, Repo.get!(Integration, i.id).whk_id)
    body = Jason.encode!(%{"formId" => "fo1", "submission" => %{"submissionId" => "fs2"}})
    {:ok, args, _} = Webhooks.receive_incoming(e, [], body, url: key_url(e))
    assert :ok = receive!(i, args)
    assert [%{app_user_id: nil}] = entries(s)
  end

  test "LimeSurvey resumes from the last response id", c do
    {_i, s} = linked!(c, Enum.at(platforms(c.fake), 6), "lime")
    assert import!(c, s, :sync).stats["imported"] == 2

    r3 =
      FakeForms.fixture("limesurvey")["responses"]
      |> hd()
      |> Map.merge(%{"id" => 3, "nps" => "10", "ketuser" => ""})

    FakeForms.add(c.fake, "limesurvey", r3)
    assert import!(c, s, :sync).stats["imported"] == 1

    froms =
      for {"POST", _, _, b} <- FakeForms.log(c.fake),
          %{"method" => "export_responses", "params" => p} <- [Jason.decode!(b)],
          do: Enum.at(p, 7)

    assert froms == [nil, 3]
    assert length(entries(s)) == 3
  end

  test "a Power Automate post to a form webhook maps through its paths", c do
    config = %{
      "form_id" => "msforms-nps",
      "title" => "Microsoft Forms NPS",
      "url" => "https://forms.office.com/r/abc",
      "questions" => [
        %{"ref" => "r1", "title" => "How likely are you to recommend us?", "type" => "nps"},
        %{"ref" => "r2", "title" => "Why?", "type" => "open_text"}
      ],
      "id_path" => "responder.id",
      "submitted_at_path" => "submitDate",
      "answers_path" => "answers",
      "respondent_path" => "ket"
    }

    i = install!(c, "form_webhook", config, %{})
    s = survey!(c, "ms-nps")

    {:ok, s, _} =
      Imports.link(
        c.target,
        s.id,
        %{integration: i.id, form_id: "msforms-nps", backfill: false},
        "test"
      )

    assert s.external["push"]["status"] == "manual"

    body =
      Jason.encode!(%{
        "responder" => %{"id" => "42"},
        "submitDate" => "2026-12-03T08:00:00Z",
        "answers" => [
          %{"question" => "r1", "answer" => "10"},
          %{"question" => "r2", "answer" => "Great"}
        ],
        "ket" => Imports.token(c.env, s.id, {"a", "anon_1"})
      })

    e = Repo.get!(Incoming, Repo.get!(Integration, i.id).whk_id)
    assert e.scheme == :url_secret
    {:ok, args, _} = Webhooks.receive_incoming(e, [], body, url: key_url(e))
    assert :ok = receive!(i, args)

    assert [row] = entries(s)
    assert row.anonymous_id == "anon_1"
    assert row.metadata["answers"] == %{qid(s, "nps") => 10, qid(s, "open_text") => "Great"}
    assert FormWebhook.at(%{"a" => [%{"b" => 1}]}, "a.0.b") == 1
  end

  test "the form_webhook verification scheme comes from its config", c do
    q = [%{"ref" => "r1", "type" => "nps"}]
    i = install!(c, "form_webhook", %{"scheme" => "bearer", "questions" => q}, %{})
    assert Repo.get!(Incoming, i.whk_id).scheme == :bearer
  end

  test "Tally, SurveyMonkey and url_secret signatures", _c do
    now = System.os_time(:second)
    secret = "tally-signing-secret-1234"
    e = %Incoming{id: "whk_t", scheme: :tally, secret: secret}
    # Tally signs JSON.stringify of the parsed body: key order kept, no spaces
    pretty = ~s({"eventId": "e1",  "data": {"b": 1, "a": [1, 2]}})
    compact = ~s({"eventId":"e1","data":{"b":1,"a":[1,2]}})
    sig = Base.encode64(:crypto.mac(:hmac, :sha256, secret, compact))
    assert {:ok, _} = Verify.check(e, %{"tally-signature" => sig}, pretty, now)
    assert {:ok, _} = Verify.check(e, %{"tally-signature" => sig}, compact, now)
    assert {:error, _} = Verify.check(e, %{"tally-signature" => sig}, ~s({"eventId":"e2"}), now)

    sm = %Incoming{id: "whk_s", scheme: :surveymonkey, secret: "cid&client-secret-xyz"}
    body = ~s({"event_type":"response_completed"})
    sig = Base.encode64(:crypto.mac(:hmac, :sha, "cid&client-secret-xyz", body))
    assert {:ok, _} = Verify.check(sm, %{"sm-signature" => sig}, body, now)
    assert {:error, _} = Verify.check(sm, %{"sm-signature" => sig}, body <> "x", now)

    us = %Incoming{id: "whk_u", scheme: :url_secret, secret: "url-secret-abcdef"}

    assert {:ok, _} =
             Verify.check(us, %{}, "{}", now,
               url: "https://k/i/v1/hooks/whk_u?key=url-secret-abcdef"
             )

    assert {:error, _} = Verify.check(us, %{}, "{}", now, url: "https://k/i/v1/hooks/whk_u")
  end

  test "feedback.surveyResponse fires for a live imported response, not for a backfilled one",
       c do
    start_supervised!(Runtime.Watchdog)
    start_supervised!({Dispatch, workerd_procs: 1, scripts_max_inflight: 1})

    handler = %{
      script: "a",
      script_id: "scr_a",
      priority: 0,
      durable: true,
      stable: %{
        deployment_id: "dpl_a",
        version_key: "scv_ok:a",
        scv_id: "scv_a",
        capabilities: []
      }
    }

    :ok =
      Dispatch.install(c.env, %{
        version: 1,
        project_id: c.project,
        org_id: c.org,
        hooks: %{"feedback.surveyResponse.background" => [handler]}
      })

    {i, s} = linked!(c, Enum.at(platforms(c.fake), 2), "tally-hook")
    import!(c, s, :backfill)

    hook_jobs = fn ->
      DurableBuffer.flush()
      Repo.all(from(j in Oban.Job, where: j.worker == "Ket.Scripts.Jobs.Invoke", select: j.args))
    end

    for row <- entries(s),
        do: Oban.Testing.perform_job(Submitted, %{"id" => row.id}, repo: Repo.impl())

    assert hook_jobs.() == []

    # a live webhook response
    body = Jason.encode!(FakeForms.fixture("tally")["webhook"])
    body = String.replace(body, "__RESPONDENT__", Imports.token(c.env, s.id, {"u", "user_9"}))
    e = Repo.get!(Incoming, Repo.get!(Integration, i.id).whk_id)
    sig = Base.encode64(:crypto.mac(:hmac, :sha256, e.secret, body))
    {:ok, args, _} = Webhooks.receive_incoming(e, [{"tally-signature", sig}], body)
    assert :ok = receive!(i, args)

    live = Enum.find(entries(s), &(&1.app_user_id == "user_9"))
    Oban.Testing.perform_job(Submitted, %{"id" => live.id}, repo: Repo.impl())
    assert [%{"hook" => "feedback.surveyResponse.background"}] = hook_jobs.()

    assert Submitted.survey_ctx(live, Settings.for_env(c.env))["answers"][
             qid(s, "nps")
           ] == 10
  end

  test "surveys.link builds a per-user link whose token names the user; forms Ops read the platform",
       c do
    {_i, s} = linked!(c, hd(platforms(c.fake)), "tf-link")

    assert {:ok, %{url: url}} =
             Ops.run("surveys.link", c.admin, %{
               "env_id" => c.env,
               "survey_id" => "tf-link",
               "app_user_id" => "u1"
             })

    assert ["https://acme.typeform.com/to/tf1", frag] = String.split(url, "#")

    assert {:ok, {"u", "u1"}} =
             Imports.verify_token(c.env, s.id, URI.decode_query(frag)["ket_respondent"])

    assert :error =
             Imports.verify_token(c.staging, s.id, URI.decode_query(frag)["ket_respondent"])

    assert {:ok, %{forms: [%{"id" => "tf1"}]}} =
             Ops.run("forms.list", c.admin, %{
               "project_id" => c.project,
               "integration" => "typeform"
             })

    assert {:ok, %{mapping: [_ | _], respondent: %{"param" => "ket_respondent"}}} =
             Ops.run("forms.preview_mapping", c.admin, %{
               "project_id" => c.project,
               "integration" => "typeform",
               "form_id" => "tf1"
             })

    assert {:ok, %{runs: []}} =
             Ops.run("surveys.import_runs", c.admin, %{"project_id" => c.project, "id" => s.id})

    assert {:ok, %{external: nil}} =
             Ops.run("surveys.unlink_form", c.admin, %{"project_id" => c.project, "id" => s.id})
  end

  test "mapping validation", c do
    {_i, s} = linked!(c, hd(platforms(c.fake)), "tf-map")
    [first, second | _] = s.external["mapping"]

    bad = [
      {[%{"ref" => "nope", "type" => "nps"}], "nope"},
      {[%{first | "id" => "same"}, %{second | "id" => "same", "type" => "open_text"}], "unique"},
      {[%{first | "type" => "respondent"}, %{second | "type" => "respondent"}], "respondent"},
      {[%{first | "type" => "ces"}], "CES"},
      {[%{first | "type" => "wat"}], "wat"}
    ]

    for {mapping, word} <- bad do
      assert {:error, %{code: :invalid_input, message: m}} =
               Imports.update_mapping(c.target, s.id, %{mapping: mapping})

      assert m =~ word, "#{word}: #{m}"
    end
  end
end
