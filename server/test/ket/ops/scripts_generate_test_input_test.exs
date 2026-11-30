defmodule Ket.Ops.ScriptsGenerateTestInputTest do
  # scripts.generate_test_input: the Fast model call is replaced by `opts[:chat]` (AgentCall.chat/4's shape); the
  # prompt, the structured-output schema and the answer's validation are what is checked.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Ops.Scripts.GenerateTestInput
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

    member = fn email, role ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    %{env: env.id, admin: member.("a@b.c", "admin"), viewer: member.("v@b.c", "viewer")}
  end

  # answers `content` and sends the request body to the test process
  defp chat(content) do
    test = self()

    fn env_id, model, body, meta ->
      send(test, {:chat, env_id, model, body, meta})
      {:ok, %{message: %{"content" => content}, cost_micros: 42}}
    end
  end

  defp run(c, input, chat, actor \\ nil),
    do:
      Ops.run(
        "scripts.generate_test_input",
        actor || c.admin,
        Map.put(input, "env_id", c.env),
        chat: chat
      )

  test "drafts a ctx and mocks from the hook's ctx type and the code", c do
    answer =
      Jason.encode!(%{
        ctx: %{event: %{name: "signup", props: %{plan: "pro"}}, userTriggerCount: 1},
        mocks: %{kv: %{visits: 3}, fetch: [%{url: "https://api.example.com/", status: 200}]}
      })

    assert {:ok, out} =
             run(
               c,
               %{
                 "hook" => "events.trigger:signup",
                 "source" => "export default hook(ctx => ctx.user.kv.get('visits'))",
                 "instruction" => "a pro user"
               },
               chat("```json\n" <> answer <> "\n```")
             )

    assert out.target == "both"
    assert out.ctx_type == "EventContext"
    assert out.ctx["event"]["props"] == %{"plan" => "pro"}
    assert out.mocks["kv"] == %{"visits" => 3}
    assert out.cost_micros == 42

    env = c.env
    assert_received {:chat, ^env, "ket.agent.fast", body, %{purpose: "fast"}}
    [_system, %{"content" => user}] = body["messages"]
    assert user =~ "interface EventContext"
    assert user =~ "interface KetEvent"
    assert user =~ "ctx.user.kv.get('visits')"
    assert user =~ "Instruction: a pro user"
    schema = body["response_format"]["json_schema"]["schema"]
    assert schema["required"] == ["ctx", "mocks"]

    assert Map.keys(schema["properties"]["mocks"]["properties"]) ==
             ~w(connectors fetch kv ops secrets)
  end

  test "an answer in the wrong shape is an upstream_error; provider errors pass through", c do
    input = %{"hook" => "crash.report", "target" => "mocks"}

    assert {:error, %{code: :upstream_error, message: msg}} =
             run(c, input, chat(~s({"mocks": {"fetch": [{"status": 200}]}})))

    assert msg =~ "mocks.fetch"

    assert {:error, %{code: :upstream_error, message: msg}} =
             run(c, input, chat(~s({"mocks": {"files": {}}})))

    assert msg =~ "not a mock kind"

    assert {:error, %{code: :upstream_error}} = run(c, input, chat("sorry, I can't"))

    failing = fn _, _, _, _ ->
      {:error, Ket.Error.new(:upstream_error, "openai: insufficient_quota")}
    end

    assert {:error, %{message: "openai: insufficient_quota"}} = run(c, input, failing)
  end

  test "args for a scratchpad run; a hook is required otherwise; viewers may not", c do
    assert {:ok, %{ctx: %{"id" => "usr_1"}, mocks: nil, hook: nil}} =
             run(c, %{"target" => "args"}, chat(~s({"args": {"id": "usr_1"}})))

    assert {:error, %{code: :invalid_input}} = run(c, %{}, chat("{}"))

    assert {:error, %{code: :invalid_input}} =
             run(c, %{"hook" => "nope.nothing"}, chat("{}"))

    assert {:error, %{code: :forbidden}} =
             run(c, %{"hook" => "crash.report"}, chat("{}"), c.viewer)
  end

  test "types/1 takes the declaration and the ones it names" do
    t = GenerateTestInput.types("CrashContext")
    assert t =~ ~r/^\s*interface CrashContext/
    assert t =~ "interface BaseContext"
    assert String.length(t) <= 12_000
  end
end
