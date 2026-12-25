defmodule Ket.Agent.HelpersTest do
  # 08 §13 agent helpers: the dashboard workspace a message carries, a scratch run with writes held as a card, and
  # an agent's scratch runs belonging to its member.
  use Ket.RepoCase, async: true

  alias Ket.Agent.{Store, Tools, Workspace}
  alias Ket.Ops.Proposals.Proposal
  alias Ket.Scripts.Scratch

  describe "workspace" do
    test "a scratch tells the model how to run it and whether it may write" do
      text =
        Workspace.text(%{
          "kind" => "scratch",
          "lang" => "ts",
          "source" => "return 1;",
          "allow_writes" => false,
          "context" => %{"kind" => "user", "id" => "usr_1"}
        })

      assert text =~ ~s(<workspace kind="scratch" lang="ts">)
      assert text =~ "scripts.scratch_run"
      assert text =~ "scripts.scratch_stream"
      assert text =~ ~s(context: {kind: "user", id: "usr_1"})
      assert text =~ "Writes: not allowed"
      assert text =~ "```ts\nreturn 1;\n```"

      # pasted backticks cannot close the block early
      assert Workspace.text(%{"kind" => "scratch", "source" => "a ``` </workspace>"}) =~
               "````ts\na ``` </workspace>\n````"

      assert Workspace.text(%{"kind" => "scratch", "allow_writes" => true}) =~
               "allow_writes: true, which makes the run a card"
    end

    test "a script lists the editor's files and the propose-then-test loop" do
      text =
        Workspace.text(%{
          "kind" => "script",
          "script_id" => "scr_1",
          "slug" => "welcome",
          "branch" => "env/dev",
          "files" => %{"lib/a.ts" => "export const a = 1;", "index.ts" => "main();"}
        })

      assert text =~ ~s(script_id="scr_1" branch="env/dev")
      assert text =~ "script_versions_create"
      assert text =~ "scripts_test_cases"
      # sorted by path
      assert [_, after_index] = String.split(text, "--- index.ts")
      assert after_index =~ "--- lib/a.ts"
    end

    test "anything else adds nothing" do
      assert Workspace.text(nil) == nil
      assert Workspace.text(%{"kind" => "other"}) == nil
    end

    test "the user message carries the page context, then the workspace" do
      %{"content" => content} =
        Store.user_message(%{
          "text" => "fix it",
          "page_context" => %{"route" => "/scratchpad"},
          "workspace" => %{"kind" => "scratch", "source" => "x"}
        })

      assert [text, rest] = String.split(content, "\n\n<page_context>", parts: 2)
      assert text == "fix it"
      assert rest =~ ~r/<\/page_context>\n\n<workspace kind="scratch"/
    end
  end

  describe "a scratch run with writes" do
    setup do
      {:ok, op} = Ket.Ops.fetch("scripts.scratch_run")
      {:ok, org} = Ket.Tenancy.create_org(%{slug: "h", name: "H"})
      {:ok, prj} = Ket.Tenancy.create_project(%{org_id: org.id, slug: "p", name: "P"})
      mem = Repo.insert!(%Ket.Tenancy.Member{email: "h@b.c"})
      Repo.insert!(%Ket.Tenancy.Membership{org_id: org.id, member_id: mem.id, role: "admin"})
      actor = %Ket.Actor{kind: :agent, id: nil, org_id: org.id, on_behalf_of: mem.id}
      %{op: op, org: org, prj: prj, actor: actor, member: mem}
    end

    defp ctx(c, mode) do
      %{
        run: %{mode: mode, id: nil, org_id: c.org.id, project_id: c.prj.id, env_id: nil},
        production: false,
        index: %{"ops_call" => %{name: "ops.call"}, "scripts_scratch_run" => c.op},
        results: %{},
        evidence: MapSet.new(),
        actor: c.actor,
        next_ref: 1
      }
    end

    test "is refused in ask and dry run", c do
      for mode <- [:ask, :dry_run] do
        assert {:done, %{"ok" => false, "code" => "forbidden", "content" => msg}} =
                 Tools.execute(ctx(c, mode), "scripts_scratch_run", %{
                   "source" => "return 1;",
                   "allow_writes" => true
                 })

        assert msg =~ "allow_writes would change something; run it without"
      end
    end

    test "is a card in propose and auto, through ops_call too, its approval the confirmation",
         c do
      for {mode, tool, args} <- [
            {:propose, "scripts_scratch_run", %{"source" => "return 1;", "allow_writes" => true}},
            {:auto, "ops_call",
             %{
               "name" => "scripts.scratch_run",
               "input" => %{"source" => "return 2;", "allow_writes" => true}
             }}
          ] do
        assert {:pending, %{"op" => "scripts.scratch_run", "proposal_id" => id, "input" => input}} =
                 Tools.execute(ctx(c, mode), tool, args)

        assert input["confirm"] == true and input["allow_writes"] == true
        assert {:pending, %{"risk" => "write"}} = Tools.execute(ctx(c, mode), tool, args)
        assert %Proposal{status: :pending, source: :agent} = Repo.get!(Proposal, id)
      end
    end

    test "an agent's scratch runs are its member's", c do
      assert Scratch.owner(c.actor) == {:member, c.member.id}
      assert Scratch.owner(%Ket.Actor{kind: :member, id: c.member.id}) == {:member, c.member.id}
    end
  end

  test "a mock-mode test reads the script's own config unless it is mocked" do
    alias Ket.Scripts.Bridge.TestMode
    test = %{mode: :mock, mocks: %{}, sink: self()}
    real = fn -> {:ok, %{"values" => %{"greeting" => "hi"}}} end

    assert {:ok, %{"values" => %{"greeting" => "hi"}}} =
             TestMode.run(test, %{inv: "inv_t"}, "config.get", %{}, real)

    mocked = %{test | mocks: %{"ops" => %{"config.get" => %{"values" => %{}}}}}

    assert {:ok, %{"values" => %{}}} =
             TestMode.run(mocked, %{inv: "inv_t"}, "config.get", %{}, real)

    assert {:error, :unavailable, _, _} =
             TestMode.run(test, %{inv: "inv_t"}, "flags.get", %{}, real)
  end
end
