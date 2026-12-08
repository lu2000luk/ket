defmodule Ket.Messaging.DeliveryStatsTest do
  # The delivery side of broadcast stats (#420, 22 §6): the analytics rows carry the run, variant, link index and
  # machine-open flag; machine-open detection (provider flag, Apple MPP, image proxies within 2 s); repeat opens and
  # clicks logged for the totals; unsubscribe and preference tokens carrying the delivery, so opt-outs attribute to
  # it; broadcast.run_* webhook events with their documented payloads.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]
  import Plug.Test

  alias Ket.Messaging.{
    BroadcastRun,
    Callbacks,
    Connections,
    Deliveries,
    Delivery,
    Links,
    MachineOpen
  }

  alias Ket.Messaging.Broadcasts.{Outcomes, Runs}
  alias Ket.Test.ConnectorsFixture

  setup do
    c = ConnectorsFixture.tenancy()
    me = self()
    id = "delivery-stats-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      id,
      [:ket, :messaging, :delivery],
      fn _e, _m, %{row: row}, _ -> send(me, {:row, row}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    Map.put(c, :target, %{org_id: c.org, env_id: c.env})
  end

  defp delivery!(c, attrs \\ %{}) do
    id = Ket.ID.generate("dlv")

    Repo.insert!(
      struct(
        %Delivery{
          id: id,
          env_id: c.env,
          user_id: Ket.ID.derive_user(c.env, :app_user, "u1"),
          channel: "email",
          category: "marketing",
          topic: "news",
          source: "broadcast",
          run_id: Ket.ID.generate("bcr"),
          variant: "b",
          status: "sent",
          idempotency_key: id,
          address_hash: Ket.Messaging.address_hash("u@example.com"),
          history: [],
          sent_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  # the analytics rows logged so far, oldest first
  defp rows(acc \\ []) do
    receive do
      {:row, r} -> rows([r | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "machine opens: provider flag, Apple MPP, image proxies prefetching within 2 s" do
    t = ~U[2026-12-10 09:00:00Z]

    assert MachineOpen.machine?(%{flag: true})
    assert MachineOpen.machine?(%{user_agent: "Mozilla/5.0"})
    assert MachineOpen.machine?(%{user_agent: "Mozilla/5.0 (Macintosh)", ip: "17.58.1.2"})
    refute MachineOpen.machine?(%{user_agent: "Mozilla/5.0 (Macintosh)", ip: "81.2.69.160"})

    gmail =
      "Mozilla/5.0 (Windows NT 5.1; rv:11.0) Gecko Firefox/11.0 (via ggpht.com GoogleImageProxy)"

    assert MachineOpen.machine?(%{
             user_agent: gmail,
             delivered_at: t,
             opened_at: DateTime.add(t, 1)
           })

    refute MachineOpen.machine?(%{
             user_agent: gmail,
             delivered_at: t,
             opened_at: DateTime.add(t, 600)
           })

    refute MachineOpen.machine?(%{user_agent: "Thunderbird/115", delivered_at: t, opened_at: t})
    assert MachineOpen.flag("true") == true
    assert MachineOpen.flag(false) == nil
    # Mailgun's client-info.bot names the proxy
    assert MachineOpen.flag("apple") == true
    assert MachineOpen.flag("") == nil
    assert MachineOpen.flag("0") == nil
  end

  test "user tokens carry the delivery; old tokens still verify" do
    now = ~U[2026-12-10 09:00:00Z]

    t = Links.user_token("env_x", "usr_y", now, "news", "dlv_z")

    assert {:ok, %{env_id: "env_x", user_id: "usr_y", topic: "news", delivery_id: "dlv_z"}} =
             Links.verify_user_token(t, now)

    t = Links.user_token("env_x", "usr_y", now, nil, "dlv_z")
    assert {:ok, %{topic: nil, delivery_id: "dlv_z"}} = Links.verify_user_token(t, now)

    t = Links.user_token("env_x", "usr_y", now, "news")
    assert {:ok, %{topic: "news", delivery_id: nil}} = Links.verify_user_token(t, now)

    assert String.contains?(
             Links.user_url(:preferences, "env_x", "usr_y", now, nil, "dlv_z"),
             "/p/v1/prefs/"
           )
  end

  test "tracked links of a template source, in click order" do
    html = """
    <a href="https://example.com/a">a</a> <a href="{{ ket.unsubscribe_url }}">u</a>
    <a href="{{ product.url }}">p</a> <a href="{{ 'https://x.io' | notrack }}">n</a>
    <a href="mailto:x@example.com">m</a> <a href="https://example.com/b?x=1&amp;y=2">b</a>
    """

    assert Links.tracked(html) == [
             "https://example.com/a",
             "{{ product.url }}",
             "https://example.com/b?x=1&y=2"
           ]
  end

  test "clicks: the first moves the delivery, repeats are logged; every row names its link, run and variant",
       c do
    d = delivery!(c)

    :ok = Deliveries.clicked(d.id, 0)
    :ok = Deliveries.clicked(d.id, 2)

    assert Repo.get!(Delivery, d.id).status == "clicked"
    assert length(Repo.get!(Delivery, d.id).history) == 1

    assert [
             %{status: "clicked", link_index: 1, run_id: run, variant: "b"},
             %{status: "clicked", link_index: 3}
           ] = rows()

    assert run == d.run_id

    {:ok, {[got], _}} = Deliveries.page(c.env, %{run_id: d.run_id, variant: "b"}, limit: 10)
    assert got.id == d.id

    assert {:error, %{code: :invalid_input}} =
             Deliveries.page(c.env, %{run_id: "nope"}, limit: 10)
  end

  test "opt-outs through a token attribute to its delivery", c do
    d = delivery!(c)

    # a preference save that keeps the delivery's topic does not count; one opting out of it does
    :ok =
      Deliveries.unsubscribed(d.id, c.env, d.user_id, "preference_center", [{"other", "email"}])

    assert Repo.get!(Delivery, d.id).status == "sent"

    :ok = Deliveries.unsubscribed(d.id, c.env, "usr_someoneelse", "one_click")
    assert Repo.get!(Delivery, d.id).status == "sent"

    token = Links.user_token(c.env, d.user_id, DateTime.utc_now(), nil, d.id)

    conn =
      :post
      |> conn("/p/v1/u/#{token}", "List-Unsubscribe=One-Click")
      |> Plug.Conn.put_req_header("content-type", "application/x-www-form-urlencoded")
      |> KetWeb.Preferences.call("u", token)

    assert conn.status == 200
    assert %{status: "unsubscribed", reason: "one_click"} = Repo.get!(Delivery, d.id)
    assert Enum.any?(rows(), &(&1.status == "unsubscribed" and &1.reason == "one_click"))
  end

  test "postmark opens: an image proxy prefetch is a machine open; a repeat open is logged only",
       c do
    {:ok, conn} =
      Connections.connect(c.target, %{
        provider: "postmark",
        name: "pm",
        config: %{"from" => "a@example.com"},
        secrets: %{"api_key" => "k", "webhook_user" => "ket", "webhook_password" => "pw"}
      })

    now = DateTime.utc_now()

    d =
      delivery!(c, %{
        connection_id: conn.id,
        provider: "postmark",
        provider_message_id: "pm-9",
        sent_at: now
      })

    auth = %{"authorization" => "Basic " <> Base.encode64("ket:pw")}

    open = fn ua, at ->
      Jason.encode!(%{
        "RecordType" => "Open",
        "MessageID" => "pm-9",
        "Recipient" => "u@example.com",
        "UserAgent" => ua,
        "ReceivedAt" => DateTime.to_iso8601(at)
      })
    end

    proxy = "Mozilla/5.0 (via ggpht.com GoogleImageProxy)"

    assert {:ok, %{applied: 1}} =
             Callbacks.handle("postmark", conn.id, %{
               headers: auth,
               body: open.(proxy, DateTime.add(now, 1))
             })

    assert {:ok, %{applied: 0}} =
             Callbacks.handle("postmark", conn.id, %{
               headers: auth,
               body: open.("Mozilla/5.0 (Windows NT 10.0) Thunderbird", DateTime.add(now, 3600))
             })

    assert [%{status: "opened", machine_open: true}, %{status: "opened", machine_open: false}] =
             rows()

    d = Repo.get!(Delivery, d.id)
    assert d.status == "opened"

    # the machine open is marked in the history and the human repeat open appended, so the A/B outcomes count the
    # open only once a person opened it (22 §5.2)
    assert [%{"status" => "opened", "machine" => true}, %{"status" => "opened"} = human] =
             d.history

    refute Map.has_key?(human, "machine")

    run = %BroadcastRun{id: d.run_id, counts: %{}, config: %{}}
    assert {:ok, %{"b" => %{"opened" => 1, "delivered" => 1}}} = Outcomes.fetch(run)

    Repo.update!(Ecto.Changeset.change(d, history: Enum.take(d.history, 1)))
    assert {:ok, %{"b" => %{"opened" => 0, "delivered" => 1, "sent" => 1}}} = Outcomes.fetch(run)
  end

  test "broadcast.run_* events: catalog examples and the failed run's payload", c do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    types =
      ~w(broadcast.run_planned broadcast.run_started broadcast.winner_selected broadcast.run_completed
               broadcast.run_failed)

    catalog = Map.new(Ket.Webhooks.event_type_catalog(c.env), &{&1.type, &1})

    for t <- types do
      assert t in Ket.Webhooks.event_types()
      assert %{example: %{broadcast_id: "jrn_" <> _, run: %{id: "bcr_" <> _}}} = catalog[t]
    end

    j =
      Repo.insert!(%Ket.Messaging.Journey{
        id: Ket.ID.generate("jrn"),
        project_id: c.project,
        env_id: c.env,
        key: "promo",
        name: "Promo",
        kind: "broadcast",
        status: "live",
        draft: %{}
      })

    r =
      Repo.insert!(%BroadcastRun{
        id: Ket.ID.generate("bcr"),
        env_id: c.env,
        journey_id: j.id,
        run: 1,
        version: 1,
        status: "sending",
        at: DateTime.utc_now(),
        config: %{"ab" => %{"mode" => "off"}}
      })

    :ok = Runs.fail(r.id, "recipients could not be written")
    # a finished run stays as it is
    :ok = Runs.fail(r.id, "again")

    [args] =
      Repo.all(from(x in Oban.Job, where: x.worker == "Ket.Webhooks.Dispatch", select: x.args))

    assert %{"type" => "broadcast.run_failed", "env_id" => env} = args
    assert env == c.env

    assert %{
             "broadcast_id" => jid,
             "key" => "promo",
             "name" => "Promo",
             "run" => %{
               "id" => rid,
               "status" => "failed",
               "error" => "recipients could not be written"
             }
           } = args["object"]

    assert {jid, rid} == {j.id, r.id}
  end
end
