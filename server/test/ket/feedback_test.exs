defmodule Ket.FeedbackTest do
  # Feedback (06 §3): the envelope path (ket.feedback with a screenshot, Sentry feedback and user_report, crash dialog
  # links, consent, rate limits), the configurable sentiment options and their submit-time snapshot (06 §3.6), the
  # widget config route, the inbox Ops, estimated feedback and the after-write job against a fresh ClickHouse
  # database. Shares the edge ETS tables, the in-memory WAL and app env: not async.
  use Ket.AnalyticsCase, repo: true

  import Ecto.Query, only: [from: 2]
  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Error, IngestWALMemory, Keys, Ops, Tenancy}
  alias Ket.Compliance.{Subject, Suppression}
  alias Ket.Crashes.Spool
  alias Ket.Feedback.{Entry, Inbox, Sentiment, Settings}
  alias Ket.Feedback.Jobs.Submitted
  alias Ket.Ingest.RateLimit
  alias Ket.QueryFixture, as: F
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir
  @moduletag :capture_log
  @png <<0x89, "PNG", 13, 10, 26, 10, 0, 0, 0, 13, "IHDR">>
  @crash_id "9ec79c33-ec99-42ab-8353-589fcb2e04dc"

  setup_all do
    fx = F.setup_db()
    on_exit(fn -> F.drop(fx) end)
    %{fx: fx}
  end

  setup %{tmp_dir: dir, fx: fx} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, consent ->
      {:ok, e} =
        Tenancy.create_environment(%{
          project_id: prj.id,
          slug: slug,
          name: slug,
          kind: :production,
          settings: %{"consent" => consent}
        })

      {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: org.id, env_id: e.id, name: "pk"})
      {e, pk}
    end

    {prod, pk} = env.("prod", %{"enforcement" => "trust_sdk"})
    {eu, pk_eu} = env.("eu", %{"mode" => "opt_in"})
    owner = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: owner.id, role: "owner"})

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    IngestWALMemory.reset()
    :ets.delete_all_objects(RateLimit.table())
    :ets.delete_all_objects(:ket_ingest_dedup)
    old_ingest = Application.get_env(:ket, :ingest)
    old_storage = Application.get_env(:ket, Ket.Storage)
    Application.put_env(:ket, :ingest, Keyword.put(old_ingest, :wal_dir, Path.join(dir, "wal")))
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    Application.put_env(:ket, Ket.Feedback, conn: fx.w, database: fx.db)
    Spool.reset()

    on_exit(fn ->
      Application.put_env(:ket, :ingest, old_ingest)

      if old_storage,
        do: Application.put_env(:ket, Ket.Storage, old_storage),
        else: Application.delete_env(:ket, Ket.Storage)

      Application.delete_env(:ket, Ket.Feedback)
      Spool.reset()
    end)

    %{
      prj: prj,
      env: prod,
      pk: pk,
      eu: eu,
      pk_eu: pk_eu,
      owner: %Actor{kind: :member, id: owner.id, org_id: org.id, request_id: "r1"}
    }
  end

  defp post(path, body, headers) do
    headers
    |> Enum.reduce(conn(:post, path, body), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp get(path, headers) do
    headers
    |> Enum.reduce(conn(:get, path), fn {k, v}, c -> put_req_header(c, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp envelope(items, header \\ ~s({"sent_at":"2026-11-21T10:00:00Z"})),
    do: Enum.join([header | List.flatten(items)], "\n")

  defp item(type, json) do
    payload = Jason.encode!(json)
    [~s({"type":"#{type}","length":#{byte_size(payload)}}), payload]
  end

  defp attachment(name, content_type, data) do
    h = %{type: "attachment", length: byte_size(data), filename: name, content_type: content_type}
    [Jason.encode!(h), data]
  end

  defp send_feedback(c, fb, extra \\ [], pk \\ nil) do
    post("/i/v1/envelope", envelope([item("ket.feedback", fb) | extra]), [
      {"authorization", "Bearer " <> (pk || c.pk)}
    ])
  end

  defp body(conn), do: Jason.decode!(conn.resp_body)
  defp row(id), do: Repo.get!(Entry, id)

  defp fb(over \\ %{}) do
    Map.merge(
      %{
        "feedback_id" => Ecto.UUID.generate(),
        "kind" => "bug",
        "sentiment" => "negative",
        "message" => "Coupon field does nothing",
        "user" => %{
          "app_user_id" => "u_1",
          "anonymous_id" => "a_#{System.unique_integer([:positive])}"
        },
        "source" => "widget"
      },
      over
    )
  end

  defp jobs(worker),
    do: Repo.all(from(j in Oban.Job, where: j.worker == ^worker, order_by: j.id))

  describe "the envelope path" do
    test "a widget item with a screenshot keeps its frozen sentiment through option and row edits",
         c do
      item =
        fb(%{
          "email" => "x@y.z",
          "url" => "https://app.example.com/checkout",
          "screenshot_attachment" => "shot.png",
          "metadata" => %{"plan" => "free"},
          "release" => "web@1.4.2"
        })

      conn = send_feedback(c, item, [attachment("shot.png", "image/png", @png)])
      assert conn.status == 200
      assert %{"accepted" => 0, "feedback" => [%{"id" => id, "duplicate" => false}]} = body(conn)

      e = row(id)

      assert {e.sentiment_value, e.sentiment_label, e.sentiment_score, e.kind, e.source} ==
               {"negative", "Negative", 0.0, "bug", "widget"}

      assert e.metadata == %{"plan" => "free", "$release" => "web@1.4.2"}
      assert e.app_user_id == "u_1" and e.user_id =~ "usr_" and e.identity_verified == false
      # the email is encrypted at rest and decrypted only for pii readers
      assert is_binary(e.contact_email) and e.contact_email != "x@y.z"
      assert Inbox.render(e, mask_pii: false).email == "x@y.z"
      assert Inbox.render(e).email == nil
      assert String.ends_with?(e.screenshot_key, ".png")
      assert Ket.Storage.get(e.screenshot_key) == {:ok, @png}
      # the spooled attachment is gone, no crash was appended, one after-write job is queued
      assert File.ls(Spool.dir()) in [{:ok, []}, {:error, :enoent}]
      assert IngestWALMemory.appended() == []
      assert [%{args: %{"id" => ^id}}] = jobs("Ket.Feedback.Jobs.Submitted")

      # a retry of the same feedback_id is a duplicate
      assert %{"feedback" => [%{"duplicate" => true}]} = body(send_feedback(c, item))

      # the owner renames and re-scores `negative` and removes `neutral`: stored rows keep their snapshot
      {:ok, _} =
        Ops.run("feedback_settings.update", c.owner, %{
          "project_id" => c.prj.id,
          "sentiment_options" => [
            %{"value" => "negative", "label" => "Awful", "score" => 0.2},
            %{"value" => "positive", "label" => "Great", "icon" => "👍", "score" => 1.0}
          ]
        })

      {:ok, _} =
        Ops.run("feedback.update", c.owner, %{
          "env_id" => c.env.id,
          "id" => id,
          "status" => "triaged",
          "tags" => ["checkout"]
        })

      e = row(id)

      assert {e.sentiment_value, e.sentiment_label, e.sentiment_score, e.status, e.tags} ==
               {"negative", "Negative", 0.0, "triaged", ["checkout"]}

      # new submissions snapshot the new option
      %{"feedback" => [%{"id" => id2}]} = body(send_feedback(c, fb()))
      assert {row(id2).sentiment_label, row(id2).sentiment_score} == {"Awful", 0.2}

      # a value removed within 24 h is still accepted; an unknown one is refused
      %{"feedback" => [%{"id" => id3}]} = body(send_feedback(c, fb(%{"sentiment" => "neutral"})))
      assert {row(id3).sentiment_value, row(id3).sentiment_score} == {"neutral", 0.5}

      conn = send_feedback(c, fb(%{"sentiment" => "meh"}))
      assert conn.status == 400
      assert body(conn)["code"] == "invalid_input"
    end

    test "validation: kinds, ratings, sources and metadata", c do
      for over <- [
            %{"kind" => "rant"},
            %{"rating" => 11, "rating_scale" => 10},
            %{"rating" => 1.5},
            %{"source" => "estimated"},
            %{"source" => "nowhere"},
            %{"metadata" => %{"x" => String.duplicate("a", 5000)}}
          ] do
        conn = send_feedback(c, fb(over))
        assert conn.status == 400, inspect(over)
        assert body(conn)["code"] == "invalid_input"
      end

      %{"feedback" => [%{"id" => id}]} =
        body(send_feedback(c, fb(%{"kind" => nil, "rating" => 9, "rating_scale" => 10})))

      assert {row(id).kind, row(id).rating, row(id).rating_scale} == {"other", 9, 10}
    end

    test "a crash dialog item in the crash's envelope is linked to it", c do
      crash = ~s({"exception":{"values":[{"type":"TypeError","value":"x"}]},"user":{"id":"u1"}})
      header = ~s({"event_id":"9ec79c33ec9942ab8353589fcb2e04dc"})

      body =
        envelope(
          [~s({"type":"event"}), crash, item("ket.feedback", fb(%{"source" => nil}))],
          header
        )

      conn = post("/i/v1/envelope", body, [{"authorization", "Bearer " <> c.pk}])
      assert %{"accepted" => 1, "feedback" => [%{"id" => id}]} = body(conn)
      assert {row(id).crash_id, row(id).source} == {@crash_id, "crash_dialog"}
      assert [{_, [{:crash_raw, _}]}] = IngestWALMemory.appended()

      # a later report names the crash itself (`ket.showReportDialog({crashId})`)
      %{"feedback" => [%{"id" => id}]} =
        body(send_feedback(c, fb(%{"source" => nil, "links" => %{"crash_id" => "crs_" <> "x"}})))

      assert row(id).crash_id == nil and row(id).source == "api"

      crs_id = Ket.ID.encode("crs", Ecto.UUID.dump!(@crash_id))

      %{"feedback" => [%{"id" => id}]} =
        body(send_feedback(c, fb(%{"source" => nil, "links" => %{"crash_id" => crs_id}})))

      assert {row(id).crash_id, row(id).source} == {@crash_id, "crash_dialog"}
    end

    test "Sentry user feedback and legacy user reports are no longer deferred", c do
      sentry = %{
        "event_id" => "0123456789abcdef0123456789abcdef",
        "timestamp" => 1_763_632_800.5,
        "platform" => "javascript",
        "release" => "web@2.0.0",
        "user" => %{"id" => "u_9", "email" => "u9@example.com"},
        "contexts" => %{
          "feedback" => %{
            "message" => "The button is broken",
            "contact_email" => "me@example.com",
            "url" => "https://app.example.com/a",
            "associated_event_id" => "9ec79c33ec9942ab8353589fcb2e04dc"
          }
        }
      }

      body =
        envelope(
          [item("feedback", sentry), attachment("screenshot.png", "image/png", @png)],
          ~s({"event_id":"0123456789abcdef0123456789abcdef"})
        )

      conn = post("/i/v1/sentry/api/7/envelope/?sentry_key=" <> c.pk, body, [])
      assert conn.status == 200
      assert body(conn) == %{"id" => "0123456789abcdef0123456789abcdef"}

      [e] = Repo.all(from(e in Entry, where: e.env_id == ^c.env.id))

      assert {e.message, e.crash_id, e.source, e.app_user_id, e.kind} ==
               {"The button is broken", @crash_id, "crash_dialog", "u_9", "other"}

      assert Inbox.render(e, mask_pii: false).email == "me@example.com"
      assert Ket.Storage.get(e.screenshot_key) == {:ok, @png}

      report = %{
        "event_id" => "9ec79c33ec9942ab8353589fcb2e04dc",
        "name" => "Jane",
        "email" => "jane@example.com",
        "comments" => "It crashed when I paid"
      }

      body = envelope([item("user_report", report)])
      assert post("/i/v1/sentry/api/7/envelope/?sentry_key=" <> c.pk, body, []).status == 200

      [r] =
        Repo.all(
          from(e in Entry, where: e.env_id == ^c.env.id and e.message == "It crashed when I paid")
        )

      assert {r.crash_id, r.source} == {@crash_id, "crash_dialog"}
      # one report per crash: a resend is a duplicate
      assert post("/i/v1/sentry/api/7/envelope/?sentry_key=" <> c.pk, body, []).status == 200
      assert Repo.aggregate(from(e in Entry, where: e.source == "crash_dialog"), :count) == 2
    end

    test "consent: an opt_in env strips identifiers unless the user typed an email", c do
      %{"feedback" => [%{"id" => a}]} = body(send_feedback(c, fb(), [], c.pk_eu))
      assert {row(a).app_user_id, row(a).anonymous_id, row(a).user_id} == {nil, nil, nil}

      %{"feedback" => [%{"id" => b}]} =
        body(send_feedback(c, fb(%{"email" => "x@y.z"}), [], c.pk_eu))

      assert row(b).app_user_id == "u_1"
    end

    test "an objecting data subject's feedback is acknowledged and dropped (06 §5.6.5)", c do
      s = %Subject{env_id: c.env.id, app_user_ids: ["u_object"]}
      :ok = Suppression.put(s, :object, Ket.ID.generate("dsr"), 0)
      Suppression.invalidate(c.env.id)

      conn = send_feedback(c, fb(%{"user" => %{"app_user_id" => "u_object"}}))
      assert conn.status == 200
      %{"feedback" => [%{"id" => dropped}]} = body(conn)
      assert Repo.get(Entry, dropped) == nil

      %{"feedback" => [%{"id" => kept}]} = body(send_feedback(c, fb()))
      assert row(kept).app_user_id == "u_1"
    end

    test "the feedback bucket: 10 per minute per user", c do
      user = %{"anonymous_id" => "a_same"}

      for _ <- 1..10,
          do: assert(send_feedback(c, fb(%{"user" => user})).status == 200)

      conn = send_feedback(c, fb(%{"user" => user}))
      assert conn.status == 429
      assert get_resp_header(conn, "retry-after") != []
      # another user is not limited
      assert send_feedback(c, fb()).status == 200
    end
  end

  describe "sentiment options and settings" do
    test "validation" do
      ok = [%{"value" => "a", "label" => "A", "score" => 0}, %{value: "b", label: "B", score: 1}]

      assert {:ok, [%{"value" => "a", "score" => +0.0, "icon" => nil}, %{"value" => "b"}]} =
               Sentiment.validate(ok)

      for bad <- [
            [hd(ok)],
            List.duplicate(hd(ok), 2),
            [hd(ok), %{"value" => "b", "label" => "B", "score" => 0}],
            [hd(ok), %{"value" => "B!", "label" => "B", "score" => 1}],
            [hd(ok), %{"value" => "b", "label" => "B", "score" => 2}],
            [hd(ok), %{"value" => "b", "label" => String.duplicate("x", 41), "score" => 1}],
            [
              hd(ok),
              %{"value" => "b", "label" => "B", "icon" => String.duplicate("x", 17), "score" => 1}
            ],
            Enum.map(0..10, &%{"value" => "v#{&1}", "label" => "V", "score" => &1 / 10}),
            "nope"
          ] do
        assert {:error, %Error{code: :invalid_input, details: %{reason: "sentiment_options"}}} =
                 Sentiment.validate(bad)
      end
    end

    test "env override ?? project default ?? built-in, through the Ops", c do
      get = fn params -> elem(Ops.run("feedback_settings.get", c.owner, params), 1) end
      p = %{"project_id" => c.prj.id}
      e = Map.put(p, "env_id", c.env.id)

      assert %{source: "builtin", scope: "project", stored: %{}} = get.(p)
      assert get.(e).effective.sentiment_options == Sentiment.builtin()

      two = [
        %{"value" => "no", "label" => "No", "score" => 0},
        %{"value" => "yes", "label" => "Yes", "score" => 1}
      ]

      three = [%{"value" => "lo", "label" => "Lo", "score" => 0} | tl(Sentiment.builtin())]

      {:ok, _} =
        Ops.run("feedback_settings.update", c.owner, Map.merge(p, %{"sentiment_options" => two}))

      assert %{source: "project"} = get.(e)

      {:ok, out} =
        Ops.run(
          "feedback_settings.update",
          c.owner,
          Map.merge(e, %{"sentiment_options" => three, "kinds" => ["bug"], "ai_triage" => true})
        )

      assert %{scope: "env", source: "env", effective: %{kinds: ["bug"], ai_triage: true}} = out
      assert Enum.map(out.effective.sentiment_options, & &1["value"]) == ~w(lo neutral positive)
      assert Ket.Feedback.sentiment_options(c.env.id) == out.effective.sentiment_options
      # the other env still sees the project default
      assert Enum.map(Ket.Feedback.sentiment_options(c.eu.id), & &1["value"]) == ~w(no yes)

      # clearing the override falls back; a bad list is refused
      {:ok, _} =
        Ops.run("feedback_settings.update", c.owner, Map.put(e, "sentiment_options", nil))

      assert %{source: "project", stored: stored} = get.(e)
      refute Map.has_key?(stored, :sentiment_options)

      assert {:error, %Error{code: :invalid_input}} =
               Ops.run(
                 "feedback_settings.update",
                 c.owner,
                 Map.put(p, "sentiment_options", [hd(two)])
               )

      # an env of another project is not this project's scope
      assert {:error, %Error{code: :not_found}} =
               Ops.run(
                 "feedback_settings.get",
                 c.owner,
                 Map.put(p, "env_id", "env_01h455vb4pex5vsknk084sn02q")
               )
    end

    test "a removed option stops resolving after 24 h" do
      opts = Sentiment.builtin()
      removed = [%{"option" => hd(opts), "removed_at" => 1_000}]

      assert {:ok, {"negative", "Negative", +0.0}} =
               Sentiment.resolve("negative", tl(opts), removed, 1_000 + 86_399)

      assert {:error, %Error{details: %{reason: "unknown_sentiment"}}} =
               Sentiment.resolve("negative", tl(opts), removed, 1_000 + 86_400)

      assert Sentiment.nearest(opts, 0.7) == {"neutral", "Neutral", 0.5}
      assert Sentiment.nearest(opts, 0.8) == {"positive", "Positive", 1.0}
    end

    test "the widget config route: ETag, 304, key required", c do
      conn = get("/i/v1/feedback/config", [{"authorization", "Bearer " <> c.pk}])
      assert conn.status == 200
      cfg = body(conn)
      assert cfg["kinds"] == Settings.builtin_kinds() and length(cfg["sentiment_options"]) == 3
      assert [etag] = get_resp_header(conn, "etag")
      assert get_resp_header(conn, "cache-control") == ["private, max-age=60"]
      assert get_resp_header(conn, "vary") == ["authorization"]

      assert get("/i/v1/feedback/config?k=" <> c.pk, [{"if-none-match", etag}]).status == 304
      assert get("/i/v1/feedback/config", []).status == 401

      {:ok, _} =
        Ops.run("feedback_settings.update", c.owner, %{
          "project_id" => c.prj.id,
          "email_field" => false
        })

      conn =
        get("/i/v1/feedback/config", [
          {"authorization", "Bearer " <> c.pk},
          {"if-none-match", etag}
        ])

      assert conn.status == 200 and body(conn)["email_field"] == false
    end

    test "the widget look: validated, per env over the project, served in the config and the bootstrap",
         c do
      p = %{"project_id" => c.prj.id}
      e = Map.put(p, "env_id", c.env.id)
      cfg = fn -> body(get("/i/v1/feedback/config", [{"authorization", "Bearer " <> c.pk}])) end
      assert cfg.()["look"] == nil

      look = %{
        "scheme" => "auto",
        "accent" => "#047857",
        "contrast" => 40,
        "radius" => 12,
        "font" => "Inter, sans-serif",
        "branding" => false,
        "vars" => %{"--ket-fb-backdrop" => "rgb(0 0 0/.6)"},
        "trigger" => %{"position" => "bottom-left", "x" => 24, "label" => "", "icon" => "💬"},
        "strings" => %{"de" => %{"title" => "Sag es uns", "kinds" => %{"bug" => "Fehler"}}}
      }

      {:ok, _} = Ops.run("feedback_settings.update", c.owner, Map.put(p, "look", look))
      assert cfg.()["look"] == look

      # the env's look replaces the project's whole; clearing it falls back
      {:ok, out} =
        Ops.run("feedback_settings.update", c.owner, Map.put(e, "look", %{"scheme" => "dark"}))

      assert out.effective.look == %{"scheme" => "dark"}
      assert cfg.()["look"] == %{"scheme" => "dark"}

      boot = body(get("/f/v1/bootstrap", [{"authorization", "Bearer " <> c.pk}]))
      assert boot["banner"]["look"] == %{"scheme" => "dark"}

      # the banner gets the look without its texts
      {:ok, _} = Ops.run("feedback_settings.update", c.owner, Map.put(e, "look", nil))
      boot = body(get("/f/v1/bootstrap", [{"authorization", "Bearer " <> c.pk}]))
      assert boot["banner"]["look"] == Map.delete(look, "strings")

      {:ok, _} = Ops.run("feedback_settings.update", c.owner, Map.put(e, "look", nil))
      assert cfg.()["look"] == look

      for bad <- [
            %{"accent" => "red"},
            %{"font" => "x;}body{color:red"},
            %{"vars" => %{"color" => "red"}},
            %{"vars" => %{"--a" => "</style>"}},
            %{"font" => "Inter, /*"},
            %{"vars" => %{"--a" => "URL(https://x.test/a.png)"}},
            %{"vars" => %{"--a" => "x@import"}},
            %{"trigger" => %{"x" => 9999}},
            %{"strings" => %{"de" => %{"title" => String.duplicate("x", 301)}}},
            %{"radius" => -1}
          ] do
        assert {:error, %Error{code: :invalid_input}} =
                 Ops.run("feedback_settings.update", c.owner, Map.put(p, "look", bad)),
               inspect(bad)
      end
    end
  end

  describe "inbox, estimates and the after-write job" do
    test "feedback.create, list, get, update, bulk_update", c do
      create = fn over ->
        {:ok, out} =
          Ops.run(
            "feedback.create",
            c.owner,
            Map.merge(%{"env_id" => c.env.id, "message" => "hi", "app_user_id" => "u_7"}, over)
          )

        out
      end

      a = create.(%{"kind" => "idea", "sentiment" => "positive"})
      b = create.(%{"kind" => "bug", "rating" => 2})
      assert a.source == "api" and a.identity_verified and a.sentiment.value == "positive"
      assert a.app_user_id == "u_7"

      {:ok, %{feedback: rows, next: nil}} =
        Ops.run("feedback.list", c.owner, %{"env_id" => c.env.id})

      assert Enum.sort(Enum.map(rows, & &1.id)) == Enum.sort([a.id, b.id])

      {:ok, %{feedback: [only]}} =
        Ops.run("feedback.list", c.owner, %{"env_id" => c.env.id, "kind" => "idea"})

      assert only.id == a.id

      # newest (largest id) first, one per page
      {:ok, %{feedback: [first], next: next}} =
        Ops.run("feedback.list", c.owner, %{"env_id" => c.env.id, "limit" => 1})

      {:ok, %{feedback: [second], next: nil}} =
        Ops.run("feedback.list", c.owner, %{"env_id" => c.env.id, "limit" => 1, "after" => next})

      assert [first.id, second.id] == Enum.sort([a.id, b.id], :desc)

      {:ok, u} =
        Ops.run("feedback.update", c.owner, %{
          "env_id" => c.env.id,
          "id" => a.id,
          "priority" => 1,
          "category" => "billing",
          "sentiment" => "negative"
        })

      assert {u.priority, u.category, u.sentiment.value} == {1, "billing", "negative"}

      {:ok, u} =
        Ops.run("feedback.update", c.owner, %{
          "env_id" => c.env.id,
          "id" => a.id,
          "priority" => nil
        })

      assert u.priority == nil

      assert {:error, %Error{code: :invalid_input}} =
               Ops.run("feedback.update", c.owner, %{
                 "env_id" => c.env.id,
                 "id" => a.id,
                 "sentiment" => "x"
               })

      {:ok, %{updated: 2}} =
        Ops.run("feedback.bulk_update", c.owner, %{
          "env_id" => c.env.id,
          "ids" => [a.id, b.id, "fbk_01h455vb4pex5vsknk084sn02q"],
          "status" => "closed"
        })

      {:ok, %{feedback: closed}} =
        Ops.run("feedback.list", c.owner, %{"env_id" => c.env.id, "status" => "closed"})

      assert length(closed) == 2

      {:ok, g} = Ops.run("feedback.get", c.owner, %{"env_id" => c.env.id, "id" => b.id})
      assert g.rating == 2 and g.rating_scale == 5 and g.screenshot_url == nil

      assert {:error, %Error{code: :not_found}} =
               Ops.run("feedback.get", c.owner, %{"env_id" => c.eu.id, "id" => b.id})
    end

    test "estimated feedback: one row per message, listed only on request", c do
      msg = Ket.ID.generate("msg")
      est = %{message_id: msg, score: 0.8, confidence: 0.9, predicted_value: "positive"}
      {:ok, e} = Ket.Feedback.record_estimate(c.env.id, est)
      {:ok, e2} = Ket.Feedback.record_estimate(c.env.id, %{est | score: 0.3})
      assert e.id == e2.id and row(e.id).estimated_score == 0.3 and row(e.id).rating == nil
      assert row(e.id).metadata["predicted_value"] == "positive"

      assert {:ok, %{feedback: []}} = Ops.run("feedback.list", c.owner, %{"env_id" => c.env.id})

      {:ok, %{feedback: [r]}} =
        Ops.run("feedback.list", c.owner, %{"env_id" => c.env.id, "source" => "estimated"})

      assert r.id == e.id and r.estimated_score == 0.3

      assert {:error, %Error{code: :invalid_input}} =
               Ket.Feedback.record_estimate(c.env.id, %{message_id: "nope", score: 0.5})
    end

    test "hook effects apply in one update; invalid ones are no-ops", c do
      {:ok, out} = Ops.run("feedback.create", c.owner, %{"env_id" => c.env.id, "message" => "x"})
      cfg = Settings.for_env(c.env.id)

      e =
        Inbox.apply_effects(
          row(out.id),
          [
            %{"t" => "feedback.set_category", "v" => "billing"},
            %{"t" => "feedback.add_tags", "v" => ["a", "b"]},
            %{"t" => "feedback.add_tags", "v" => ["b", "c"]},
            %{"t" => "feedback.set_sentiment", "v" => "positive"},
            %{"t" => "feedback.set_sentiment", "v" => "nope"},
            %{"t" => "feedback.add_tags", "v" => [1]}
          ],
          cfg
        )

      assert {e.category, e.tags, e.sentiment_value, e.sentiment_score} ==
               {"billing", ~w(a b c), "positive", 1.0}

      assert row(out.id).tags == ~w(a b c)

      # the hook ctx is the 03 §7 FeedbackContext
      ctx = Submitted.ctx(e, cfg)

      assert ctx["feedback"]["sentiment"] == %{
               "value" => "positive",
               "label" => "Positive",
               "score" => 1.0
             }

      assert ctx["sentimentOptions"] == Sentiment.builtin() and ctx["user"] == nil
    end

    test "the job mirrors to ClickHouse, emits $feedback and queues the webhook", c do
      {:ok, out} =
        Ops.run("feedback.create", c.owner, %{
          "env_id" => c.env.id,
          "message" => "Coupon field does nothing",
          "kind" => "bug",
          "sentiment" => "negative",
          "rating" => 1,
          "app_user_id" => "u_1"
        })

      [job] = jobs("Ket.Feedback.Jobs.Submitted")
      assert :ok = Oban.Testing.perform_job(Submitted, job.args, repo: Repo.impl())

      {:ok, {_, bin}} = Ket.ID.decode(out.id)
      uuid = Ecto.UUID.load!(bin)

      assert Ch.query!(
               c.fx.w,
               "SELECT text, source, sentiment_value, sentiment_score, rating, distinct_id, estimated " <>
                 "FROM #{c.fx.db}.feedback WHERE uuid = '#{uuid}'"
             ).rows == [["Coupon field does nothing", "api", "negative", 0.0, 1, "u_1", 0]]

      assert Ch.query!(
               c.fx.w,
               "SELECT message, kind, app_user_id, sentiment_value FROM #{c.fx.db}.feedback_texts " <>
                 "WHERE feedback_id = '#{uuid}'"
             ).rows == [["Coupon field does nothing", "bug", "u_1", "negative"]]

      events =
        for {_, entries} <- IngestWALMemory.appended(),
            entry <- entries,
            ev = if(is_tuple(elem(entry, 0)), do: elem(entry, 0), else: entry),
            elem(ev, 0) == "$feedback",
            do: ev

      assert [ev] = events
      assert elem(ev, 3) == "u_1"

      assert [%{args: %{"type" => "feedback.created", "object" => obj}}] =
               jobs("Ket.Webhooks.Dispatch")

      assert obj["id"] == out.id and obj["email"] == nil

      # an edit re-mirrors only
      {:ok, _} =
        Ops.run("feedback.update", c.owner, %{
          "env_id" => c.env.id,
          "id" => out.id,
          "tags" => ["t"]
        })

      [_, remirror] = jobs("Ket.Feedback.Jobs.Submitted")
      assert remirror.args["mirror_only"] == true
      assert :ok = Oban.Testing.perform_job(Submitted, remirror.args, repo: Repo.impl())
      assert length(jobs("Ket.Webhooks.Dispatch")) == 1

      assert Ch.query!(
               c.fx.w,
               "SELECT tags FROM #{c.fx.db}.feedback FINAL WHERE uuid = '#{uuid}'"
             ).rows == [[["t"]]]
    end
  end

  describe "review fixes (e90)" do
    test "NUL bytes are stripped from text and refused in metadata; the crash is still written",
         c do
      crash = ~s({"exception":{"values":[{"type":"TypeError","value":"x"}]}})
      header = ~s({"event_id":"9ec79c33ec9942ab8353589fcb2e04dc"})
      nul = fb(%{"message" => "a\u0000b", "user" => %{"app_user_id" => "u\u0000"}})

      body =
        envelope([~s({"type":"event"}), crash, item("ket.feedback", nul)], header)

      conn = post("/i/v1/envelope", body, [{"authorization", "Bearer " <> c.pk}])
      assert %{"accepted" => 1, "feedback" => [%{"id" => id}]} = body(conn)
      assert {row(id).message, row(id).app_user_id} == {"ab", "u"}

      conn = send_feedback(c, fb(%{"metadata" => %{"k" => "x\u0000"}}))
      assert conn.status == 400 and body(conn)["code"] == "invalid_input"
    end

    test "row ids are minted server side; the client id dedupes per env only", c do
      fid = "ffffffff-ffff-ffff-ffff-ffffffffffff"
      %{"feedback" => [%{"id" => a}]} = body(send_feedback(c, fb(%{"feedback_id" => fid})))
      assert a != Ket.ID.encode("fbk", Ecto.UUID.dump!(fid))
      %{"feedback" => [%{"id" => b}]} = body(send_feedback(c, fb()))

      # newest first despite the client's max UUID
      {:ok, %{feedback: [first | _]}} = Ops.run("feedback.list", c.owner, %{"env_id" => c.env.id})
      assert first.id == b

      assert %{"feedback" => [%{"id" => ^a, "duplicate" => true}]} =
               body(send_feedback(c, fb(%{"feedback_id" => fid})))

      # the same client id in another env is a new row
      eu = send_feedback(c, fb(%{"feedback_id" => fid, "email" => "x@y.z"}), [], c.pk_eu)
      assert %{"feedback" => [%{"id" => other, "duplicate" => false}]} = body(eu)
      assert other != a
    end

    test "url keeps only http(s); a non-address email keeps no identifiers when consent is denied",
         c do
      %{"feedback" => [%{"id" => a}]} =
        body(send_feedback(c, fb(%{"url" => "javascript:alert(1)"})))

      assert row(a).url == nil
      %{"feedback" => [%{"id" => b}]} = body(send_feedback(c, fb(%{"url" => "https://x.io/p"})))
      assert row(b).url == "https://x.io/p"

      %{"feedback" => [%{"id" => d}]} =
        body(send_feedback(c, fb(%{"email" => "nope"}), [], c.pk_eu))

      assert {row(d).app_user_id, row(d).contact_email} == {nil, nil}
    end

    test "screenshots: false and email_field: false bind the edge; duplicates leave no object",
         c do
      shot = fn over -> fb(Map.merge(%{"screenshot_attachment" => "s.png"}, over)) end
      item = shot.(%{})

      %{"feedback" => [%{"id" => a}]} =
        body(send_feedback(c, item, [attachment("s.png", "image/png", @png)]))

      assert row(a).screenshot_key
      pngs = fn -> Path.wildcard(Application.get_env(:ket, Ket.Storage)[:root] <> "/**/*.png") end
      before = pngs.()

      assert %{"feedback" => [%{"duplicate" => true}]} =
               body(send_feedback(c, item, [attachment("s.png", "image/png", @png)]))

      assert pngs.() == before

      {:ok, _} =
        Ops.run("feedback_settings.update", c.owner, %{
          "project_id" => c.prj.id,
          "screenshots" => false,
          "email_field" => false
        })

      conn =
        send_feedback(c, shot.(%{"email" => "x@y.z"}), [attachment("s.png", "image/png", @png)])

      %{"feedback" => [%{"id" => b}]} = body(conn)
      assert {row(b).screenshot_key, row(b).contact_email} == {nil, nil}
      assert File.ls(Spool.dir()) in [{:ok, []}, {:error, :enoent}]
    end

    test "the config route has a per env and IP bucket", c do
      codes =
        for _ <- 1..70,
            do: get("/i/v1/feedback/config", [{"authorization", "Bearer " <> c.pk}]).status

      assert 200 in codes and 429 in codes
    end

    test "app_user_id filters need pii:read; bulk edits re-mirror only touched rows", c do
      viewer = Repo.insert!(%Member{email: "v@b.c"})
      Repo.insert!(%Membership{org_id: c.owner.org_id, member_id: viewer.id, role: "viewer"})
      va = %Actor{kind: :member, id: viewer.id, org_id: c.owner.org_id, request_id: "r2"}

      assert {:error, %Error{code: :forbidden}} =
               Ops.run("feedback.list", va, %{"env_id" => c.env.id, "app_user_id" => "u_1"})

      {:ok, a} = Ops.run("feedback.create", c.owner, %{"env_id" => c.env.id, "message" => "a"})
      {:ok, b} = Ops.run("feedback.create", c.owner, %{"env_id" => c.eu.id, "message" => "b"})
      before = length(jobs("Ket.Feedback.Jobs.Submitted"))

      {:ok, %{updated: 1}} =
        Ops.run("feedback.bulk_update", c.owner, %{
          "env_id" => c.env.id,
          "ids" => [a.id, b.id],
          "tags" => ["t"]
        })

      assert length(jobs("Ket.Feedback.Jobs.Submitted")) == before + 1
    end

    test "erase_subject deletes a person's rows and screenshots", c do
      item = fb(%{"screenshot_attachment" => "s.png", "user" => %{"app_user_id" => "gone"}})

      %{"feedback" => [%{"id" => a}]} =
        body(send_feedback(c, item, [attachment("s.png", "image/png", @png)]))

      %{"feedback" => [%{"id" => keep}]} = body(send_feedback(c, fb()))
      %{user_id: uid, screenshot_key: key} = row(a)
      assert {:ok, 1} = Ket.Feedback.erase_subject(c.env.id, uid)
      assert Repo.get(Entry, a) == nil and Repo.get(Entry, keep) != nil
      assert {:error, _} = Ket.Storage.get(key)
    end
  end
end
