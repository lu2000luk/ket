Code.require_file("../../../bench/mock-provider/lib/ket_mock_provider.ex", __DIR__)

defmodule Ket.AgentProposalsTest do
  # #111 (07 §5.7): the agent's approval cards against bench/mock-provider fixtures. A destructive change waits for
  # the member even in auto mode, approve applies it as the agent, reject answers it with the note, undo restores.
  # Shares the AI snapshot and the run supervisor: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Agent.{Store, Tools}
  alias Ket.AI.Providers
  alias Ket.Flags.Flag
  alias Ket.Ops.Proposals.Proposal
  alias Ket.Tenancy.{Member, Membership}

  setup do
    previous = Application.get_env(:ket, Ket.AI)
    Application.put_env(:ket, Ket.AI, allow_hosts: ["127.0.0.1"], keepalive_ms: 50)

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ket.Agent.RunSupervisor),
          do: DynamicSupervisor.terminate_child(Ket.Agent.RunSupervisor, pid)

      if previous,
        do: Application.put_env(:ket, Ket.AI, previous),
        else: Application.delete_env(:ket, Ket.AI)
    end)

    mock = start_supervised!({KetMock.Provider, notify: self()})
    up = "http://127.0.0.1:#{KetMock.Provider.port(mock)}/v1"

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    providers =
      for {slug, fixture} <- [{"loop", "agent_tool_loop"}, {"undo", "agent_approve_undo"}],
          into: %{} do
        {:ok, %{row: row}} =
          Providers.create(
            %{org_id: org.id, project_id: prj.id},
            %{
              slug: slug,
              api_type: :openai,
              base_url: up,
              api_key: "up-#{slug}",
              headers: %{"x-mock-fixture" => fixture}
            },
            "t"
          )

        {slug, row.id}
      end

    %{org: org, prj: prj, env: env, providers: providers, admin: member(org, "admin")}
  end

  defp member(org, role) do
    mem = Repo.insert!(%Member{email: "#{role}#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: role})
    %Actor{kind: :member, id: mem.id, org_id: org.id, request_id: "req-#{role}"}
  end

  defp use_fixture(c, slug) do
    {:ok, _} =
      Ops.run("agent.settings_update", c.admin, %{
        "env_id" => c.env.id,
        "smart" => %{"provider_id" => c.providers[slug], "upstream_model" => "gpt"}
      })
  end

  defp await(run_id, statuses) do
    topic = Ket.Agent.topic(run_id)
    Phoenix.PubSub.subscribe(Ket.PubSub, topic)

    run =
      if Store.get(run_id).status in statuses, do: Store.get(run_id), else: wait(run_id, statuses)

    Phoenix.PubSub.unsubscribe(Ket.PubSub, topic)
    run
  end

  defp wait(run_id, statuses) do
    assert_receive {:agent_events, ^run_id, evs}, 15_000
    names = Enum.map(statuses, &Atom.to_string/1)

    if Enum.any?(evs, &(&1.type == "run.status" and &1.payload["status"] in names)),
      do: Store.get(run_id),
      else: wait(run_id, statuses)
  end

  defp decide(c, actor, run_id, prp, decision, extra \\ %{}) do
    Ops.run(
      "agent.proposals_decide",
      actor,
      Map.merge(
        %{"env_id" => c.env.id, "run_id" => run_id, "proposal_id" => prp, "decision" => decision},
        extra
      )
    )
  end

  defp undo(c, actor, run_id, prp),
    do:
      Ops.run("agent.proposals_undo", actor, %{
        "env_id" => c.env.id,
        "run_id" => run_id,
        "proposal_id" => prp
      })

  defp flag(c), do: Repo.get_by!(Flag, project_id: c.prj.id, key: "agent-flag")

  defp events(c, run_id, type) do
    {:ok, %{events: evs}} =
      Ops.run("agent.events_list", c.admin, %{"env_id" => c.env.id, "run_id" => run_id})

    for %{type: ^type, payload: p} <- evs, do: p
  end

  test "changes the Ops gate guards wait for approval even in auto mode; approve applies, undo restores",
       c do
    use_fixture(c, "undo")

    {:ok, %{id: id}} =
      Ops.run("agent.runs_create", c.admin, %{
        "env_id" => c.env.id,
        "message" => "make agent-flag, then archive it",
        "mode" => "auto"
      })

    # a project-wide create counts as production for the gate: auto turns it into a card, not an error
    run = await(id, [:awaiting_approval, :failed, :completed])

    assert %{"calls" => [%{"proposal_id" => create, "op" => "flags.create"}]} = run.pending
    assert Repo.aggregate(Flag, :count) == 0
    assert {:ok, _} = decide(c, c.admin, id, create, "approve")

    # the archive (confirm: destructive) is a card too
    run = await(id, [:awaiting_approval, :failed, :completed])
    assert %{status: :awaiting_approval} = run

    assert %{"calls" => [%{"proposal_id" => prp, "op" => "flags.archive", "status" => "pending"}]} =
             run.pending

    assert flag(c).archived_at == nil

    assert %Proposal{status: :pending, run_id: ^id, call_id: "call_2", source: :agent} =
             Repo.get!(Proposal, prp)

    assert [_, %{"proposal" => %{"proposal_id" => ^prp, "undo" => "inverse"}}] =
             events(c, id, "proposal.created")

    # only the run's member decides
    other = member(c.org, "admin")
    assert {:error, %{code: :forbidden}} = decide(c, other, id, prp, "approve")

    assert {:ok, _} = decide(c, c.admin, id, prp, "approve")
    assert %{status: :completed, pending: nil} = await(id, [:completed, :failed])
    assert flag(c).archived_at != nil

    assert %Proposal{status: :applied, undo: %{"op" => "flags.restore", "input" => input}} =
             Repo.get!(Proposal, prp)

    assert %{"key" => "agent-flag", "project_id" => _} = input

    assert [
             %{"proposal_id" => ^create, "status" => "applied"},
             %{
               "proposal_id" => ^prp,
               "status" => "applied",
               "undo_available" => true,
               "undo_op" => "flags.restore",
               "undo_risk" => "write"
             }
           ] = events(c, id, "proposal.resolved")

    # the agent's change is audited as the agent on the member's behalf, with the proposal
    assert Repo.exists?(
             from(a in Ket.Audit.Entry,
               where: a.op == "flags.archive" and a.actor_id == ^id and a.actor_kind == "agent"
             )
           )

    # an undo whose inverse is destructive needs the environment slug typed, like an irreversible card
    row = Repo.get!(Proposal, prp)
    Repo.update!(Ecto.Changeset.change(row, undo: %{"op" => "ai_aliases.delete", "input" => %{}}))
    assert Tools.undo_policy(Repo.get!(Proposal, prp)) == :card_typed
    assert {:error, %{code: :invalid_input}} = undo(c, c.admin, id, prp)
    assert %Proposal{status: :applied} = Repo.get!(Proposal, prp)
    Repo.update!(Ecto.Changeset.change(Repo.get!(Proposal, prp), undo: row.undo))
    assert Tools.undo_policy(row) == :card

    # undo restores the flag; a second undo is refused
    assert {:ok, _} = undo(c, c.admin, id, prp)
    assert flag(c).archived_at == nil
    assert %Proposal{status: :undone} = Repo.get!(Proposal, prp)

    assert %Proposal{status: :applied, op: "flags.restore"} =
             Repo.get_by!(Proposal, undo_of: prp)

    assert [_, _, %{"proposal_id" => ^prp, "status" => "undone", "ok" => true}] =
             events(c, id, "proposal.resolved")

    assert {:error, %{code: :conflict}} = undo(c, c.admin, id, prp)

    # the model heard the approved change's real result
    {messages, _} = Store.history(id)

    assert %{"content" => "<untrusted source=\"flags.archive\">" <> _} =
             Enum.find(messages, &(&1["tool_call_id"] == "call_2"))
  end

  test "reject answers the change not applied with the note; the run goes on", c do
    use_fixture(c, "loop")

    {:ok, %{id: id}} =
      Ops.run("agent.runs_create", c.admin, %{
        "env_id" => c.env.id,
        "message" => "make a flag",
        "page_context" => %{"route" => "/flags", "junk" => String.duplicate("x", 100)}
      })

    run = await(id, [:awaiting_approval, :failed])
    assert %{"calls" => [%{"proposal_id" => prp, "op" => "flags.create"}]} = run.pending

    # only the known page-context keys reach the model
    assert [%{"page_context" => %{"route" => "/flags"} = ctx}] = events(c, id, "msg.user")
    refute Map.has_key?(ctx, "junk")

    # a card carries its expiry
    assert [%{"proposal" => %{"expires_at" => "20" <> _}}] = events(c, id, "proposal.created")

    # a model actor cannot decide (human only)
    agent = %Actor{kind: :agent, id: id, org_id: c.org.id, on_behalf_of: c.admin.id}
    assert {:error, %{code: :forbidden}} = decide(c, agent, id, prp, "approve")

    assert {:ok, _} = decide(c, c.admin, id, prp, "reject", %{"note" => "not now"})
    assert %{status: :completed} = await(id, [:completed, :failed])
    assert Repo.aggregate(Flag, :count) == 0
    assert %Proposal{status: :rejected, decision_note: "not now"} = Repo.get!(Proposal, prp)

    {messages, _} = Store.history(id)

    assert %{"content" => "not applied: rejected by the member: not now"} =
             Enum.find(messages, &(&1["tool_call_id"] == "call_2"))

    # nothing to undo on a rejected card; deciding again is refused
    assert {:error, %{code: :unsupported_feature}} = undo(c, c.admin, id, prp)
    assert {:error, %{code: :conflict}} = decide(c, c.admin, id, prp, "approve")
  end

  test "a new message withdraws open cards; runs can be renamed and shared", c do
    use_fixture(c, "loop")

    {:ok, %{id: id}} =
      Ops.run("agent.runs_create", c.admin, %{"env_id" => c.env.id, "message" => "make a flag"})

    %{pending: %{"calls" => [%{"proposal_id" => prp}]}} = await(id, [:awaiting_approval])

    {:ok, _} =
      Ops.run("agent.messages_send", c.admin, %{
        "env_id" => c.env.id,
        "run_id" => id,
        "message" => "no"
      })

    await(id, [:completed, :failed])
    assert %Proposal{status: :rejected} = Repo.get!(Proposal, prp)

    assert {:ok, %{title: "Flags", shared: true}} =
             Ops.run("agent.runs_update", c.admin, %{
               "env_id" => c.env.id,
               "run_id" => id,
               "title" => "Flags",
               "shared" => true
             })

    viewer = member(c.org, "viewer")

    assert {:ok, %{runs: [%{id: ^id}]}} =
             Ops.run("agent.runs_list", viewer, %{"env_id" => c.env.id})
  end
end
