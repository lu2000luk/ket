defmodule Ket.Flags.RulesWebhookTest do
  # 05 §6.5 rules webhook: a flag change queues one coalesced job per env when an endpoint subscribes to
  # `flags.rules_changed`; the job hands Ket.Webhooks the SDK payload /f/v1/rules serves. Oban runs in manual mode.
  use Ket.RepoCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Repo, Tenancy, Webhooks}
  alias Ket.Flags.{RulesWebhook, Snapshot, Store}
  alias Oban.Job

  @sys %Actor{kind: :system}

  setup do
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "P",
        kind: :production
      })

    %{org: org.id, prj: prj.id, env: env.id}
  end

  # without flag.changed, which every change also sends (22 §19)
  defp jobs(worker),
    do:
      Repo.all(from(j in Job, where: j.worker == ^inspect(worker), order_by: j.id))
      |> Enum.reject(&(&1.args["type"] == "flag.changed"))

  defp subscribe!(c, events) do
    {:ok, e} =
      Webhooks.create_endpoint(%{org_id: c.org, env_id: c.env}, %{
        url: "https://edge.example.com/ket-rules",
        events: events
      })

    e
  end

  defp change!(c, key) do
    {:ok, _} = Store.create(c.prj, %{key: key, name: key, value_type: "boolean"}, @sys)
    {:ok, _} = Store.toggle(c.env, key, true, @sys)
  end

  test "without a subscribed endpoint a change queues nothing", c do
    subscribe!(c, ["computed.updated"])
    change!(c, "a")
    assert jobs(RulesWebhook) == []
  end

  test "a burst of changes queues one job; it sends the newest SDK payload", c do
    subscribe!(c, ["flags.rules_changed"])
    change!(c, "a")
    change!(c, "b")
    assert [job] = jobs(RulesWebhook)
    assert job.args == %{"env_id" => c.env}
    assert job.queue == "webhooks"

    assert :ok = Oban.Testing.perform_job(RulesWebhook, job.args, repo: Repo.impl())
    assert [dispatch] = jobs(Webhooks.Dispatch)
    assert %{"type" => "flags.rules_changed", "env_id" => env, "object" => object} = dispatch.args
    assert env == c.env

    {:ok, sdk} = Snapshot.payload(c.env)

    assert %{"env_id" => ^env, "payload_omitted" => false, "etag" => etag, "version" => v} =
             object

    assert etag == ~s("#{sdk.etag}")
    assert v == sdk.version
    assert object["payload"]["version"] == v
    assert Enum.map(object["payload"]["flags"], & &1["key"]) == ["a", "b"]
  end

  test "the job re-checks the subscription", c do
    e = subscribe!(c, ["flags.rules_changed"])
    change!(c, "a")
    assert [job] = jobs(RulesWebhook)
    {:ok, _} = Webhooks.delete_endpoint(%{org_id: c.org, env_id: c.env}, e.id)
    assert :ok = Oban.Testing.perform_job(RulesWebhook, job.args, repo: Repo.impl())
    assert jobs(Webhooks.Dispatch) == []
  end

  test "an org-level endpoint receives it too, and the catalog describes it", c do
    {:ok, _} =
      Webhooks.create_endpoint(%{org_id: c.org, env_id: nil}, %{
        url: "https://edge.example.com/all",
        events: ["flags.rules_changed"]
      })

    change!(c, "a")
    assert [_] = jobs(RulesWebhook)

    assert %{subscribable: true, example: %{payload_omitted: false}} =
             Enum.find(Webhooks.event_type_catalog(), &(&1.type == "flags.rules_changed"))
  end

  test "a payload over the cap (256 KiB) is left out", c do
    change!(c, "a")
    env = Tenancy.get_environment(c.env)
    assert %{payload: %{}, payload_omitted: false} = RulesWebhook.object(env)

    Application.put_env(:ket, RulesWebhook, max_payload: 10)
    on_exit(fn -> Application.delete_env(:ket, RulesWebhook) end)

    assert %{payload: nil, payload_omitted: true, etag: "\"" <> _, version: v} =
             RulesWebhook.object(env)

    assert v == env.config_version
  end
end
