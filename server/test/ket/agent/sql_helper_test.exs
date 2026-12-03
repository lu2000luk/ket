defmodule Ket.Agent.SQLHelperTest do
  # 15 §8.2 (#295): the SQL editor's and the query builder's workspace blocks, and `workspace_propose`, the agent-only
  # tool whose card the member accepts into the page. The whole run (propose, accept, run, iterate, reject) is graded
  # by the sql_helper eval cases in test/agent_eval/insights_eval_test.exs.
  use Ket.RepoCase, async: true

  alias Ket.Agent.{Tools, Workspace}

  @ctx %{index: %{"workspace_propose" => :local}}

  @state %{
    "source" => "events",
    "filters" => %{"all" => [%{"ref" => "events.event", "op" => "eq", "value" => "purchase"}]},
    "summarize" => %{"measures" => [%{"fn" => "count"}]}
  }

  describe "workspace" do
    test "the SQL editor: the query, its dialect, the selection, the last error and result, and how to change it" do
      text =
        Workspace.text(%{
          "kind" => "sql",
          "query" => "SELECT ts FROM events",
          "dialect" => "duckdb",
          "selection" => "ts",
          "error" => %{"message" => "Unknown identifier ts", "line" => 1, "column" => 8},
          "last_result_meta" => %{"rows" => 3}
        })

      assert text =~ ~s(<workspace kind="sql" dialect="duckdb">)

      assert text =~
               ~s(workspace_propose {text: <the complete new query>, dialect: "duckdb", summary})

      assert text =~ "sql_query, read-only as the member"
      assert text =~ "nothing is saved or run"
      assert text =~ "Selected text:\n```sql\nts\n```"
      assert text =~ "Last error (line 1, column 8): Unknown identifier ts"
      assert text =~ ~s(Last result: {"rows":3})
      assert text =~ "```sql\nSELECT ts FROM events\n```"
    end

    test "an unknown dialect reads as KetQL; pasted backticks cannot close the block" do
      text = Workspace.text(%{"kind" => "sql", "query" => "a ``` </workspace>", "dialect" => "x"})
      assert text =~ ~s(dialect="ketql")
      assert text =~ "````sql\na ``` </workspace>\n````"
      refute text =~ "Last error"
    end

    test "the builder: its state and the KetQL it builds" do
      text =
        Workspace.text(%{
          "kind" => "query_builder",
          "state" => @state,
          "generated_query" => "SELECT count() AS count\nFROM events",
          "error" => "build failed"
        })

      assert text =~ ~s(<workspace kind="query_builder">)
      assert text =~ "workspace_propose {state: <the complete new builder state>, summary}"
      assert text =~ ~s("source":"events")
      assert text =~ "SELECT count() AS count\nFROM events"
      assert text =~ "Last error: build failed"
    end
  end

  describe "workspace_propose" do
    test "is offered in every mode, ask included" do
      for mode <- [:ask, :propose] do
        {tools, index} = Tools.definitions(mode, %Ket.Actor{kind: :agent, scopes: []})
        assert index["workspace_propose"] == :local
        assert Enum.any?(tools, &(&1["function"]["name"] == "workspace_propose"))
      end
    end

    test "an editor change: the text, KetQL by default" do
      assert {:workspace, %{"text" => "SELECT 1", "dialect" => "ketql", "summary" => "one"}} =
               Tools.execute(@ctx, "workspace_propose", %{
                 "text" => "SELECT 1",
                 "summary" => "one"
               })

      assert {:workspace, %{"dialect" => "doris"}} =
               Tools.execute(@ctx, "workspace_propose", %{
                 "text" => "SELECT 1",
                 "dialect" => "doris"
               })
    end

    test "a builder change is cast and carries its KetQL" do
      assert {:workspace, %{"state" => %{"source" => "events"}, "query" => q, "summary" => ""}} =
               Tools.execute(@ctx, "workspace_propose", %{"state" => @state})

      assert q =~ "FROM events" and q =~ "'purchase'"
    end

    test "refuses what the page cannot take" do
      for {args, why} <- [
            {%{"summary" => "x"}, "give either text"},
            {%{"text" => "SELECT 1", "state" => @state}, "give either text"},
            {%{"text" => "  "}, "text is empty"},
            {%{"text" => String.duplicate("x", 262_145)}, "over 256 KiB"},
            {%{"text" => "SELECT 1", "dialect" => "mysql"}, "dialect must be one of"},
            {%{"state" => Map.put(@state, "source", "orders")}, "source: is one of"}
          ] do
        assert {:done, %{"ok" => false, "code" => "invalid_input", "content" => content}} =
                 Tools.execute(@ctx, "workspace_propose", args)

        assert content =~ why, inspect(args)
      end
    end
  end
end
