Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AgentTest do
  # #110 (07 §5): the agent run loop through Ket's AI proxy against bench/mock-provider: Fast / Smart pick the
  # model (OD-66), every model call is tagged origin ket_agent, tools are Ops run as the agent actor under the run
  # mode, waiting runs resume with the member's message. Shares the AI snapshot and the run supervisor: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Agent.Store
  alias Ket.AI.{AgentModels, Providers}
  alias Ket.Tenancy.{Member, Membership}

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)
    test_pid = self()
    handler = "agent-test-#{System.unique_integer([:positive])}"
    :telemetry.attach(handler, [:ket, :ai, :request], &__MODULE__.forward_event/4, test_pid)

    on_exit(fn ->
      :telemetry.detach(handler)

      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ket.Agent.RunSupervisor),
          do: DynamicSupervisor.terminate_child(Ket.Agent.RunSupervisor, pid)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: test_pid})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    {:ok, prod} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "prod",
        name: "Prod",
        kind: :production
      })

    target = %{org_id: org.id, project_id: prj.id}

    providers =
      for {slug, type, base, headers} <- [
            {"oai", :openai, up <> "/v1", %{}},
            {"ant", :anthropic, up, %{}},
            {"fix", :openai, up <> "/v1", %{"x-mock-fixture" => "agent_tool_loop"}}
          ],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            target,
            %{
              slug: slug,
              api_type: type,
              base_url: base,
              api_key: "up-#{slug}",
              headers: headers
            },
            "t"
          )

        {slug, row.id}
      end

    admin = member(org, "admin")
    viewer = member(org, "viewer")

    %{
      org: org,
      prj: prj,
      env: env,
      prod: prod,
      providers: providers,
      admin: admin,
      viewer: viewer
    }
  end

  @doc false
  def forward_event(_event, _measurements, meta, pid), do: send(pid, {:ai, meta})

  defp member(org, role) do
    mem = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-#{role}"}
  end

  defp set_models(c, env, models) do
    input =
      Map.new(models, fn {mode, {slug, model}} ->
        {mode, %{"provider_id" => c.providers[slug], "upstream_model" => model}}
      end)

    {:ok, out} = Ops.run("agent.settings_update", c.admin, Map.put(input, "env_id", env.id))
    out
  end

  defp create(c, actor, input),
    do: Ops.run("agent.runs_create", actor, Map.merge(%{"env_id" => c.env.id}, input))

  # subscribe, then read: events are persisted before they are broadcast, so nothing is missed
  defp await(run_id, statuses) do
    topic = Ket.Agent.topic(run_id)
    Phoenix.PubSub.subscribe(Ket.PubSub, topic)

    run =
      if Store.get(run_id).status in statuses, do: Store.get(run_id), else: wait(run_id, statuses)

    Phoenix.PubSub.unsubscribe(Ket.PubSub, topic)
    flush(run_id)
    run
  end

  defp wait(run_id, statuses) do
    assert_receive {:agent_events, ^run_id, evs}, 15_000
    names = Enum.map(statuses, &Atom.to_string/1)

    if Enum.any?(evs, &(&1.type == "run.status" and &1.payload["status"] in names)),
      do: Store.get(run_id),
      else: wait(run_id, statuses)
  end

  defp flush(run_id) do
    receive do
      {:agent_events, ^run_id, _} -> flush(run_id)
    after
      0 -> :ok
    end
  end

  defp events(c, run_id, actor \\ nil) do
    {:ok, %{events: evs}} =
      Ops.run("agent.events_list", actor || c.admin, %{"env_id" => c.env.id, "run_id" => run_id})

    evs
  end

  defp ai_requests do
    receive do
      {:ai, meta} -> [meta | ai_requests()]
    after
      0 -> []
    end
  end

  test "Fast and Smart pick their models; every model call is tagged origin ket_agent", c do
    set_models(c, c.env, %{"smart" => {"ant", "claude"}, "fast" => {"oai", "gpt"}})

    {:ok, %{id: smart_id, model_alias: "ket.agent.smart", status: "running"}} =
      create(c, c.admin, %{"message" => "hello", "model_mode" => "smart"})

    assert %{status: :completed, turns: 1} = await(smart_id, [:completed, :failed])

    {:ok, %{id: fast_id, model_alias: "ket.agent.fast"}} =
      create(c, c.admin, %{"message" => "hello", "model_mode" => "fast"})

    assert %{status: :completed} = await(fast_id, [:completed, :failed])
    paths = for {:mock_request, %{path: p}} <- drain(), do: p
    assert "/v1/messages" in paths and "/v1/chat/completions" in paths

    assert [
             %{
               origin: :ket_agent,
               purpose: "smart",
               upstream_model: "claude",
               agr_id: ^smart_id,
               status: :ok
             },
             %{
               origin: :ket_agent,
               purpose: "fast",
               upstream_model: "gpt",
               agr_id: ^fast_id,
               status: :ok
             }
           ] = ai_requests()

    assert [%{"text" => text} | _] =
             for(%{type: "text.done", payload: p} <- events(c, smart_id), do: p)

    assert text != ""
    assert Enum.any?(events(c, smart_id), &(&1.type == "usage"))
  end

  test "unmapped modes use the first connected provider's OD-66 default", c do
    {:ok, s} = Ops.run("agent.settings_get", c.admin, %{"env_id" => c.env.id})

    assert %{
             smart: %{
               source: "default",
               provider_slug: "ant",
               upstream_model: "claude-opus-5-5",
               available: true
             },
             fast: %{upstream_model: "claude-sonnet-5-5"},
             small: %{upstream_model: "claude-haiku-5-5"}
           } = s

    oai = %{
      "o" => %{api_type: :openai, usable: true, slug: "o"},
      "x" => %{api_type: :custom, usable: true, slug: "x"}
    }

    assert {%{slug: "o"}, "sol-6.2"} = AgentModels.default(oai, "ket.agent.smart")
    assert {_, "terra-6.1"} = AgentModels.default(oai, "ket.agent.small")
    assert AgentModels.default(%{}, "ket.agent.fast") == nil

    # a mapping wins; null goes back to the default
    assert %{fast: %{source: "alias", upstream_model: "gpt"}} =
             set_models(c, c.env, %{"fast" => {"oai", "gpt"}})

    {:ok, %{fast: %{source: "default"}}} =
      Ops.run("agent.settings_update", c.admin, %{"env_id" => c.env.id, "fast" => nil})
  end

  test "tools are Ops: reads run as the agent, propose mode holds writes for the member", c do
    set_models(c, c.env, %{"smart" => {"fix", "gpt"}})

    {:ok, %{id: id}} = create(c, c.admin, %{"message" => "make a flag", "mode" => "propose"})
    run = await(id, [:awaiting_approval, :failed, :completed])

    assert %{status: :awaiting_approval, turns: 2, tool_calls: 2} = run

    assert %{"calls" => [%{"op" => "flags.create", "risk" => "write", "call_id" => "call_2"}]} =
             run.pending

    evs = events(c, id)

    assert [%{payload: %{"call_id" => "call_1", "ok" => true, "content" => content}}] =
             Enum.filter(evs, &(&1.type == "tool.result"))

    assert content =~ ~s(<untrusted source="flags.list">)
    assert Enum.any?(evs, &(&1.type == "proposal.created"))
    assert Repo.aggregate(Ket.Flags.Flag, :count) == 0

    # the second model request carried the tools and the read's result
    reqs =
      for {:mock_request, %{path: "/v1/chat/completions", body: b}} <- drain(),
          do: Jason.decode!(b)

    assert [first, second] = reqs
    assert Enum.any?(first["tools"], &(&1["function"]["name"] == "flags_list"))
    assert Enum.any?(first["tools"], &(&1["function"]["name"] == "agent_plan"))

    assert %{"role" => "tool", "tool_call_id" => "call_1"} =
             Enum.find(second["messages"], &(&1["role"] == "tool"))

    # the member replies instead of approving: the change is answered not applied and the run goes on
    {:ok, _} =
      Ops.run("agent.messages_send", c.admin, %{
        "env_id" => c.env.id,
        "run_id" => id,
        "message" => "no, leave it"
      })

    assert %{status: :completed, turns: 3, pending: nil} = await(id, [:completed, :failed])
    assert Repo.aggregate(Ket.Flags.Flag, :count) == 0

    {messages, _} = Store.history(id)

    assert [
             %{"role" => "user", "content" => "make a flag"},
             %{"role" => "assistant", "tool_calls" => [_]},
             %{"role" => "tool", "tool_call_id" => "call_1"},
             %{"role" => "assistant", "content" => "There are no flags yet. I will create one."},
             %{"role" => "tool", "tool_call_id" => "call_2", "content" => "not applied" <> _},
             %{"role" => "user", "content" => "no, leave it"},
             %{"role" => "assistant", "content" => "Understood: I left the flag uncreated."}
           ] = messages

    # the read ran as the agent on behalf of the member; the run's Ops are audited as the member
    assert {:ok, %{runs: [%{id: ^id, status: "completed"}]}} =
             Ops.run("agent.runs_list", c.admin, %{"env_id" => c.env.id})
  end

  test "ask mode offers no writes and refuses them; dry_run simulates", c do
    set_models(c, c.env, %{"smart" => {"fix", "gpt"}})
    {:ok, %{id: id}} = create(c, c.viewer, %{"message" => "make a flag", "mode" => "ask"})

    assert %{status: :completed, pending: nil} =
             await(id, [:completed, :failed, :awaiting_approval])

    results = for %{type: "tool.result", payload: p} <- events(c, id, c.viewer), do: p
    assert [%{"ok" => true}, %{"ok" => false, "code" => "not_found"}] = results

    reqs =
      for {:mock_request, %{path: "/v1/chat/completions", body: b}} <- drain(),
          do: Jason.decode!(b)

    names = for t <- hd(reqs)["tools"], do: t["function"]["name"]
    assert "flags_list" in names and "ops_call" in names
    refute "flags_create" in names
  end

  test "permission model: viewers ask only, auto never in production, other members' runs are hidden",
       c do
    assert {:error, %{code: :forbidden}} =
             create(c, c.viewer, %{"message" => "x", "mode" => "propose"})

    assert {:error, %{code: :invalid_input}} =
             Ops.run("agent.runs_create", c.admin, %{
               "env_id" => c.prod.id,
               "message" => "x",
               "mode" => "auto"
             })

    set_models(c, c.env, %{"smart" => {"oai", "gpt"}})
    {:ok, %{id: id}} = create(c, c.admin, %{"message" => "hi"})
    await(id, [:completed, :failed])

    assert {:error, %{code: :not_found}} =
             Ops.run("agent.runs_get", c.viewer, %{"env_id" => c.env.id, "run_id" => id})

    assert {:ok, %{runs: []}} = Ops.run("agent.runs_list", c.viewer, %{"env_id" => c.env.id})

    assert {:ok, %{status: "completed"}} =
             Ops.run("agent.runs_get", c.admin, %{"env_id" => c.env.id, "run_id" => id})

    # another admin may read the run but not message it: the run acts with its owner's permissions
    other = member(c.org, "admin")

    assert {:ok, %{status: "completed"}} =
             Ops.run("agent.runs_get", other, %{"env_id" => c.env.id, "run_id" => id})

    assert {:error, %{code: :forbidden}} =
             Ops.run("agent.messages_send", other, %{
               "env_id" => c.env.id,
               "run_id" => id,
               "message" => "x"
             })

    # settings are human only and admin only
    assert {:error, %{code: :forbidden}} =
             Ops.run("agent.settings_update", c.viewer, %{"env_id" => c.env.id, "fast" => nil})
  end

  test "cancel ends a waiting run and answers its pending calls; a new message continues it", c do
    set_models(c, c.env, %{"smart" => {"fix", "gpt"}})
    {:ok, %{id: id}} = create(c, c.admin, %{"message" => "make a flag"})
    assert %{status: :awaiting_approval} = await(id, [:awaiting_approval, :failed])

    assert {:ok, %{status: "cancelled", pending: nil}} =
             Ops.run("agent.runs_cancel", c.admin, %{"env_id" => c.env.id, "run_id" => id})

    assert [%{"content" => "not applied: the member cancelled the run"} | _] =
             for(
               %{type: "tool.result", payload: %{"call_id" => "call_2"} = p} <- events(c, id),
               do: p
             )

    # events page from a seq
    all = events(c, id)

    {:ok, %{events: tail, last_seq: last}} =
      Ops.run("agent.events_list", c.admin, %{
        "env_id" => c.env.id,
        "run_id" => id,
        "after_seq" => 2,
        "limit" => 3
      })

    assert Enum.map(tail, & &1.seq) == [3, 4, 5] and last == 5 and length(all) > 5

    {:ok, _} =
      Ops.run("agent.messages_send", c.admin, %{
        "env_id" => c.env.id,
        "run_id" => id,
        "message" => "go on"
      })

    assert %{status: :completed} = await(id, [:completed, :failed])
  end

  test "runs_list searches titles and narrows to the caller's own runs", c do
    other = member(c.org, "admin")

    row = fn actor, title, extra ->
      Repo.insert!(
        struct(
          Ket.Agent.AgentRun,
          Map.merge(
            %{
              org_id: c.org.id,
              project_id: c.prj.id,
              env_id: c.env.id,
              member_id: actor.id,
              title: title,
              status: :completed,
              model_alias: "ket.agent.smart",
              budget_micros: 2_000_000
            },
            extra
          )
        )
      ).id
    end

    mine = row.(c.admin, "Archive checkout_v2 flag", %{})
    _theirs = row.(other, "Archive old flags", %{shared: true})
    _other = row.(c.admin, "Weekly digest", %{})
    list = &Ops.run("agent.runs_list", c.admin, Map.put(&1, "env_id", c.env.id))

    assert {:ok, %{runs: runs}} = list.(%{"q" => "ARCHIVE"})
    assert length(runs) == 2
    assert {:ok, %{runs: [%{id: ^mine}]}} = list.(%{"q" => "archive", "mine" => true})
    # `_` is literal, not a LIKE wildcard
    assert {:ok, %{runs: [%{id: ^mine}]}} = list.(%{"q" => "t_v2"})
    assert {:ok, %{runs: []}} = list.(%{"q" => "nothing like it"})
  end

  test "a rehydrated history answers a call that never returned" do
    events = [
      %{type: "msg.user", payload: %{"text" => "hi", "page_context" => %{"route" => "/flags"}}},
      %{type: "text.done", payload: %{"turn" => 1, "text" => "Looking."}},
      %{
        type: "tool.start",
        payload: %{"turn" => 1, "call_id" => "c1", "tool" => "flags_list", "input" => %{}}
      },
      %{type: "run.status", payload: %{"status" => "interrupted"}}
    ]

    assert [
             %{
               "role" => "user",
               "content" => "hi\n\n<page_context>{\"route\":\"/flags\"}</page_context>"
             },
             %{"role" => "assistant", "content" => "Looking.", "tool_calls" => [%{"id" => "c1"}]},
             %{"role" => "tool", "tool_call_id" => "c1", "content" => "interrupted" <> _}
           ] = Store.rebuild(events)
  end

  defp drain do
    receive do
      {:mock_request, _} = m -> [m | drain()]
    after
      0 -> []
    end
  end
end
