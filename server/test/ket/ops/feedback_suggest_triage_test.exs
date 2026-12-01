defmodule Ket.Ops.FeedbackSuggestTriageTest do
  # feedback.suggest_triage: the Fast model call is replaced by `opts[:chat]` (AgentCall.chat/4's shape); the prompt
  # (redacted text, vocabulary, members), the structured-output schema and the per-field validation are checked.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Feedback.Entry
  alias Ket.Tenancy.{Member, Membership}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "dev",
        name: "Dev",
        kind: :development
      })

    member = fn email, name, role ->
      m = Repo.insert!(%Member{email: email, name: name})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      m
    end

    ana = member.("ana@b.c", "Ana", "admin")
    viewer = member.("v@b.c", "Vic", "viewer")
    actor = fn m -> %Actor{kind: :member, id: m.id, org_id: org.id} end

    entry = fn attrs ->
      now = DateTime.utc_now()

      Repo.insert!(
        struct(
          %Entry{
            id: Ket.ID.generate("fbk"),
            env_id: env.id,
            source: "widget",
            kind: "bug",
            inserted_at: now,
            updated_at: now
          },
          attrs
        )
      )
    end

    entry.(%{message: "old", category: "billing", tags: ["payments"], assignee_member_id: ana.id})

    fb =
      entry.(%{
        message: "Card declined at checkout, mail me at jo@example.com",
        metadata: %{"app" => "ios"}
      })

    %{env: env.id, fb: fb, ana: ana, admin: actor.(ana), viewer: actor.(viewer)}
  end

  defp chat(content) do
    test = self()

    fn env_id, model, body, meta ->
      send(test, {:chat, env_id, model, body, meta})
      {:ok, %{message: %{"content" => content}, cost_micros: 42}}
    end
  end

  defp run(c, chat, actor \\ nil, extra \\ %{}),
    do:
      Ops.run(
        "feedback.suggest_triage",
        actor || c.admin,
        Map.merge(%{"env_id" => c.env, "id" => c.fb.id}, extra),
        chat: chat
      )

  test "proposes the triage fields from the redacted text and the env's vocabulary", c do
    answer =
      Jason.encode!(%{
        status: "triaged",
        assignee_member_id: c.ana.id,
        priority: 1,
        sentiment: "negative",
        category: "billing",
        tags: ["payments", "checkout"],
        reason: "A declined card blocks a purchase."
      })

    assert {:ok, out} = run(c, chat(answer), nil, %{"instruction" => "billing goes to Ana"})

    assert out == %{
             status: "triaged",
             assignee_member_id: c.ana.id,
             priority: 1,
             sentiment: "negative",
             category: "billing",
             tags: ["payments", "checkout"],
             reason: "A declined card blocks a purchase.",
             cost_micros: 42
           }

    assert_received {:chat, _env, "ket.agent.fast", body, %{purpose: "fast"}}
    user = Enum.at(body["messages"], 1)["content"]
    assert user =~ "Card declined at checkout"
    refute user =~ "jo@example.com"
    assert user =~ "Categories in use: billing"
    assert user =~ "Tags in use: payments"
    assert user =~ ~s("handles":["billing"])
    assert user =~ "Instruction: billing goes to Ana"
    schema = body["response_format"]["json_schema"]["schema"]
    assert schema["properties"]["sentiment"]["enum"] == ["negative", "neutral", "positive", nil]

    # nothing was saved
    assert Repo.get(Entry, c.fb.id).status == "new"
  end

  test "an invalid field keeps the row's current value", c do
    answer =
      Jason.encode!(%{
        status: "done",
        assignee_member_id: "mem_nobody",
        priority: 9,
        sentiment: "angry",
        category: String.duplicate("x", 65),
        tags: [1, "  ui  ", "ui"],
        reason: "?"
      })

    assert {:ok, out} = run(c, chat(answer))

    assert Map.take(out, ~w(status assignee_member_id priority sentiment category tags)a) == %{
             status: "new",
             assignee_member_id: nil,
             priority: nil,
             sentiment: nil,
             category: nil,
             tags: ["ui"]
           }
  end

  test "non-JSON answers, viewers and unknown rows are errors", c do
    assert {:error, %Error{code: :upstream_error}} = run(c, chat("sure!"))
    assert {:error, %Error{code: :forbidden}} = run(c, chat("{}"), c.viewer)

    assert {:error, %Error{code: :not_found}} =
             run(c, chat("{}"), nil, %{"id" => Ket.ID.generate("fbk")})
  end
end
