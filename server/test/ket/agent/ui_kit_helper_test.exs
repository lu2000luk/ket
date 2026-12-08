defmodule Ket.Agent.UiKitHelperTest do
  # 19 §12 (#379): the UI Kit editor's workspace block, its file proposals and the dashboard-side tools
  # (`ui_preview_snapshot`, `ui_a11y_check`) the open editor answers. The whole run (compile, snapshots, checks, the
  # diff card) is graded by the ui_kit eval cases in test/agent_eval/insights_eval_test.exs.
  use Ket.RepoCase, async: true

  alias Ket.Agent.{Run, Store, Tools, Workspace}

  @png "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
  @ctx %{
    index: %{
      "workspace_propose" => :local,
      "ui_preview_snapshot" => :local,
      "ui_a11y_check" => :local
    }
  }
  @ws %{
    "kind" => "ui_kit",
    "project_id" => "prj_1",
    "path" => "ui/survey/nps",
    "ui_kind" => "survey",
    "branch" => "main",
    "files" => %{"index.tsx" => "export default () => null\n", "ui.json" => "{}"}
  }

  describe "workspace" do
    test "the item's files, how to compile and propose, and the dashboard tools when the preview is open" do
      text =
        Workspace.text(
          Map.merge(@ws, %{"preview" => true, "problems" => ["contrast 2.1:1 on Send"]})
        )

      assert text =~
               ~s(<workspace kind="ui_kit" project_id="prj_1" item="ui/survey/nps" ui_kind="survey")

      assert text =~
               ~s(ops_call ui_kit.compile {project_id: "prj_1", item: "ui/survey/nps", ref: "main")

      assert text =~ "ui_preview_snapshot" and text =~ "ui_a11y_check"
      assert text =~ "at most 3"
      assert text =~ "- contrast 2.1:1 on Send"
      assert text =~ "--- index.tsx\n```\nexport default () => null\n\n```"
    end

    test "without the preview: compile diagnostics only" do
      text = Workspace.text(@ws)
      refute text =~ "ui_preview_snapshot {"
      assert text =~ "screenshots are not available"
    end

    test "a site screenshot reaches the model as an image part; anything else is ignored" do
      msg =
        Store.user_message(%{
          "text" => "match it",
          "workspace" => Map.put(@ws, "site_image", @png)
        })

      assert [%{"type" => "text"}, %{"type" => "image_url", "image_url" => %{"url" => @png}}] =
               msg["content"]

      bad =
        Store.user_message(%{
          "text" => "x",
          "workspace" => Map.put(@ws, "site_image", "https://x/y.png")
        })

      assert is_binary(bad["content"])
    end
  end

  describe "tools" do
    test "the dashboard-side tools are offered only to a UI Kit run" do
      actor = %Ket.Actor{kind: :agent, scopes: []}
      {_, plain} = Tools.definitions(:ask, actor)
      {_, ui} = Tools.definitions(:ask, actor, ui_kit: true)
      refute Map.has_key?(plain, "ui_preview_snapshot")
      assert ui["ui_preview_snapshot"] == :local and ui["ui_a11y_check"] == :local
    end

    test "a snapshot or a check becomes a card for the editor, with defaults" do
      assert {:client, %{"tool" => "ui_preview_snapshot", "input" => input}} =
               Tools.execute(@ctx, "ui_preview_snapshot", %{
                 "files" => %{"index.tsx" => "x"},
                 "device" => "watch",
                 "scheme" => "dark"
               })

      assert %{
               "device" => "phone",
               "scheme" => "dark",
               "files" => %{"index.tsx" => "x"},
               "delete" => []
             } =
               input

      assert {:client, %{"tool" => "ui_a11y_check", "input" => check}} =
               Tools.execute(@ctx, "ui_a11y_check", %{})

      assert check["scheme"] == "light" and not Map.has_key?(check, "device")

      assert {:done, %{"ok" => false, "content" => c}} =
               Tools.execute(@ctx, "ui_a11y_check", %{"files" => %{"../x" => "y"}})

      assert c =~ "inside the item"
    end

    test "a file proposal carries the changes, deletions, checks and screenshots" do
      assert {:workspace, change} =
               Tools.execute(@ctx, "workspace_propose", %{
                 "files" => %{"index.tsx" => "new"},
                 "delete" => ["old.css"],
                 "summary" => "calmer",
                 "checks" => "0 failures",
                 "screenshots" => ["call_2", 5]
               })

      assert change == %{
               "files" => %{"index.tsx" => "new"},
               "delete" => ["old.css"],
               "summary" => "calmer",
               "checks" => "0 failures",
               "screenshots" => ["call_2"]
             }

      for {args, why} <- [
            {%{"files" => %{}}, "both empty"},
            {%{"files" => %{"/abs" => "x"}}, "inside the item"},
            {%{"files" => %{"a" => 1}}, "inside the item"},
            {%{"files" => %{"a" => String.duplicate("x", 262_145)}}, "over 256 KiB"},
            {%{"files" => %{"a" => "x"}, "delete" => "a"}, "list of at most 200"},
            {%{"files" => %{"a" => "x"}, "text" => "SELECT 1"}, "give one of"}
          ] do
        assert {:done, %{"ok" => false, "content" => content}} =
                 Tools.execute(@ctx, "workspace_propose", args)

        assert content =~ why, inspect(args)
      end
    end

    test "a screenshot result goes to the model as text and image" do
      assert [%{"type" => "text", "text" => "ok"}, %{"type" => "image_url"}] =
               Store.tool_content("ok", @png)

      assert Store.tool_content("ok", "data:text/html;base64,AAAA") == "ok"
      assert Store.tool_content("ok", nil) == "ok"
    end

    test "only the latest 4 tool screenshots are replayed to the model" do
      shot = %{"role" => "tool", "content" => Store.tool_content("shot", @png)}
      user = %{"role" => "user", "content" => Store.tool_content("site", @png)}
      out = Run.recent_images([user | List.duplicate(shot, 6)])

      images =
        for %{"content" => parts} <- out,
            is_list(parts),
            %{"type" => "image_url"} <- parts,
            do: 1

      # 4 tool screenshots and the member's site image
      assert length(images) == 5
      assert [_, %{"content" => [_, %{"text" => "[screenshot omitted]"}]} | _] = out
      assert List.last(out) == shot
    end
  end
end
