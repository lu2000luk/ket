defmodule Ket.UiKitTest do
  # UI Kit core (roadmap #373, 19 §4, §11, §14, R-38): item validation, push checks on every branch, one version per
  # item tree shared across branches, env versions moved by each env's deploys, the ui_kit.* Ops, bindings with
  # audit and the approval gate, and UI pushes to protected envs as deploy requests. Git store and Oban are
  # node-global: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Authz, Ops}
  alias Ket.Audit.Entry
  alias Ket.Flags.Store
  alias Ket.Scripts.{DeployRequest, GitDeploy}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.ConnectorsFixture
  alias Ket.UiKit.{EnvVersion, Manifest, Version}

  @banner_tsx """
  import type { ConsentUiProps } from "@ket/ui-kit";
  import { clsx } from "clsx";

  export default function Banner({ strings, actions }: ConsentUiProps) {
    return <button class={clsx("b")} onClick={() => actions.denyAll()}>{strings.deny}</button>;
  }
  """

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    root = Path.join(System.tmp_dir!(), "ket-uikit-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: root)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    c
  end

  defp commit(c, branch, files, actor \\ nil) do
    Ops.run("git_commits.create", actor || c.admin, %{
      project_id: c.project,
      branch: branch,
      message: "t",
      files: files
    })
  end

  defp banner(name \\ "soft", tsx \\ @banner_tsx) do
    [
      %{path: "ui/consent_banner/#{name}/ui.json", content: ~s({"title": "Soft"})},
      %{path: "ui/consent_banner/#{name}/index.tsx", content: tsx},
      %{path: "ui/consent_banner/#{name}/strings/en.json", content: ~s({"deny": "No"})},
      %{
        path: "ui/consent_banner/#{name}/variants/calm/strings/en.json",
        content: ~s({"deny": "No thanks"})
      }
    ]
  end

  defp env_versions(env),
    do: Repo.all(from(e in EnvVersion, where: e.env_id == ^env)) |> Map.new(&{&1.item_id, &1})

  defp second_admin(c) do
    mem = Repo.insert!(%Member{email: "b#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org, member_id: mem.id, role: "admin"})
    %Actor{kind: :member, id: mem.id, org_id: c.org}
  end

  describe "Manifest.check/4" do
    @ctx %{components: MapSet.new(["card"]), kits: MapSet.new(["ui/survey_kit/round"])}

    defp check(kind, files, ctx \\ @ctx), do: Manifest.check(kind, "ui/#{kind}/x", files, ctx)

    defp codes({:error, ds}),
      do: ds |> Enum.filter(&(&1["severity"] == "error")) |> Enum.map(& &1["code"])

    test "a TSX survey with a kit, a component, strings, variants and fixtures" do
      files = %{
        "ui.json" => ~s({"kind": "survey", "title": "Calm", "kit": "ui/survey_kit/round",
                        "motion": {"enter": "spring-subtle", "exit": "fade-fast"}, "budget_kb": 20,
                        "variants": {"bold": {"props": {"accent": "red"}}}}),
        "index.tsx" =>
          ~s|import { Card } from "@ui/card";\nimport { useState } from "preact/hooks";\nexport default function S() { return null }\n|,
        "strings/en.json" => ~s({"next": "Next", "back": "Back"}),
        "strings/de.json" => ~s({"next": "Weiter"}),
        "fixtures/first.json" => "{}",
        "variants/calm/index.tsx" => "export default () => null\n",
        "assets/logo.png" => <<137, 80, 78, 71>>
      }

      assert {:ok, out, [warning]} = check("survey", files)

      assert warning["code"] == "ui_strings_missing" and
               warning["file"] == "ui/survey/x/strings/de.json"

      assert %{
               "entry" => "index.tsx",
               "imports" => ["ui/component/card"],
               "kit" => "ui/survey_kit/round",
               "locales" => ["de", "en"],
               "variants" => ["bold", "calm"],
               "fixtures" => ["first"],
               "sizes" => %{"assets" => 4, "files" => 7},
               "manifest" => %{"runtime" => "preact", "prefetch" => "show", "budget_kb" => 20}
             } = out

      assert Manifest.runtime("survey", out["manifest"]) == "preact@11.2.0"
    end

    test "manifest, entry and budget errors" do
      assert codes(check("consent_banner", %{"index.tsx" => "export default 1"})) == [
               "ui_manifest_missing"
             ]

      assert codes(check("in_app", %{"ui.json" => ~s({"runtime": "vue", "budget_kb": 99})})) ==
               ["ui_manifest_invalid", "ui_over_budget", "ui_entry_missing"]

      assert codes(
               check("crash_dialog", %{"ui.json" => "{}", "index.tsx" => "export const x = 1"})
             ) ==
               ["ui_entry_no_default"]

      assert codes(
               check("survey", %{
                 "ui.json" => ~s({"kit": "ui/survey_kit/none"}),
                 "index.html" => "<p></p>"
               })
             ) ==
               ["ui_kit_missing"]

      assert {:error, [%{"code" => "json_invalid", "line" => 2}]} =
               check("feedback_widget", %{"ui.json" => "{\n  oops", "index.html" => "<p></p>"})
    end

    test "imports: the allow-list, components, the runtime and the item boundary" do
      src = """
      import x from "left-pad";
      import { motion } from "motion/react";
      import { Box } from "@ui/missing";
      import y from "../../other/z";
      import { animate } from "motion";
      """

      assert {:error, ds} =
               check("in_app", %{"ui.json" => "{}", "index.tsx" => src <> "export default 1\n"})

      assert Enum.map(ds, &{&1["code"], &1["line"]}) == [
               {"ui_import_not_allowed", 1},
               {"ui_runtime_mismatch", 2},
               {"ui_component_missing", 3},
               {"ui_import_outside", 4}
             ]

      react = %{
        "ui.json" => ~s({"runtime": "react"}),
        "index.tsx" => ~s(import "motion/react";\nexport default 1)
      }

      assert {:ok, %{"manifest" => %{"runtime" => "react"}}, []} = check("in_app", react)
    end

    test "HTML snippets: no inline scripts, handlers, javascript: URLs or <base>" do
      ok =
        ~s(<div data-ket-action="dismiss">{{ strings.close }}</div>\n<script type="module" src="./b.ts"></script>)

      assert {:ok, %{"entry" => "index.html"}, []} =
               check("in_app", %{"ui.json" => "{}", "index.html" => ok})

      for {html, code} <- [
            {"<p>\n<script>alert(1)</script>", "html_inline_script"},
            {~s(<script src="https://cdn.example.com/x.js"></script>), "html_script_src"},
            {~s|<button onclick="x()">|, "html_event_handler"},
            {~s|<a href="javascript:void(0)">|, "html_javascript_url"},
            {~s(<base href="/">), "html_base"}
          ] do
        assert {:error, [%{"code" => ^code}]} =
                 check("in_app", %{"ui.json" => "{}", "index.html" => html})
      end

      assert {:error, [%{"line" => 2}]} =
               check("in_app", %{
                 "ui.json" => "{}",
                 "index.html" => "<p>\n<script>alert(1)</script>"
               })
    end

    test "kits, emails and limits" do
      kit = %{
        "kit.json" =>
          ~s({"inputs": {"rating": "inputs/rating.tsx", "nps": "inputs/nps.tsx"},
              "custom": {"color-pick": {"component": "inputs/c.tsx", "value_schema": {"type": "string"}}}}),
        "inputs/rating.tsx" => "export default 1",
        "inputs/c.tsx" => "export default 1"
      }

      assert {:error, [%{"code" => "ui_entry_missing", "message" => msg}]} =
               check("survey_kit", kit)

      assert msg =~ "input nps"

      assert {:ok, %{"kit_types" => ["rating"]}, []} =
               check(
                 "survey_kit",
                 Map.update!(
                   kit,
                   "kit.json",
                   &String.replace(&1, ~s(, "nps": "inputs/nps.tsx"), "")
                 )
               )

      email =
        ~s|import { Html } from "react-email";\nexport default function E() { return <Html /> }\n|

      assert {:ok, %{"entry" => "email.tsx"}, []} =
               Manifest.check("email", "templates/w/email.tsx", %{"email.tsx" => email}, @ctx)

      assert {:error, [%{"code" => "ui_import_not_allowed", "file" => "templates/w/email.tsx"}]} =
               Manifest.check(
                 "email",
                 "templates/w/email.tsx",
                 %{"email.tsx" => ~s(import "preact";\n) <> email},
                 @ctx
               )

      many = Map.new(1..201, &{"assets/#{&1}.txt", "x"})

      assert "ui_too_many_files" in codes(
               check("component", Map.put(many, "index.tsx", "export const a = 1"))
             )
    end
  end

  describe "pushes" do
    test "a broken item refuses the push with its first error, on any branch", c do
      broken = banner("bad", "import x from \"left-pad\";\nexport default x\n")

      assert {:error, %{message: msg}} = commit(c, "feature", broken)

      assert msg =~
               "ui invalid: ui/consent_banner/bad/index.tsx:1: left-pad is not in the allow-list"

      assert {:error, %{message: msg}} =
               commit(c, "feature", [%{path: "ui/widgets/x/a.txt", content: "x"}])

      assert msg =~ "ui invalid: ui/widgets: unknown kind widgets"

      assert {:error, %{message: msg}} =
               commit(c, "feature", [%{path: "ui/in_app/Bad Name/ui.json", content: "{}"}])

      assert msg =~ "ui/in_app/Bad Name: an item is named like a slug"

      assert {:error, _} =
               Ops.run("ui_kit.get", c.admin, %{
                 project_id: c.project,
                 item: "ui/consent_banner/bad"
               })
    end

    test "a valid tree is one version across branches; each env runs its deployed commit", c do
      assert {:ok, _} = commit(c, "main", banner())

      assert {:ok, %{id: id, kind: "consent_banner", title: "Soft", versions: [v1]}} =
               Ops.run("ui_kit.get", c.admin, %{
                 project_id: c.project,
                 item: "ui/consent_banner/soft"
               })

      assert v1.status == "ready" and v1.runtime == "preact@11.2.0"
      assert v1.output["variants"] == ["calm"] and v1.output["manifest"]["prefetch"] == "eager"

      # the same tree on two env branches: no new version
      assert {:ok, _} = commit(c, "env/prod", banner())
      assert {:ok, _} = commit(c, "env/stg", banner())
      assert Repo.aggregate(Version, :count) == 1
      assert %{^id => %{version_id: vid}} = env_versions(c.env)
      assert %{^id => %{version_id: ^vid}} = env_versions(c.staging)

      # staging moves on, production keeps its commit
      changed = %{path: "ui/consent_banner/soft/strings/en.json", content: ~s({"deny": "Nope"})}
      assert {:ok, _} = commit(c, "env/stg", [changed])
      assert %{^id => %{version_id: ^vid}} = env_versions(c.env)
      assert %{^id => %{version_id: v2}} = env_versions(c.staging)
      assert v2 != vid

      # an unrelated file: same version; a component the item imports: a new key
      assert {:ok, _} = commit(c, "env/prod", [%{path: "README.md", content: "x"}])
      assert %{^id => %{version_id: ^vid}} = env_versions(c.env)

      assert {:ok, %{items: [%{envs: envs}]}} =
               Ops.run("ui_kit.list", c.admin, %{project_id: c.project, kind: "consent_banner"})

      assert Enum.sort(Enum.map(envs, & &1.env_id)) == Enum.sort([c.env, c.staging])

      # removing the item from an env drops its env version
      assert {:ok, _} = commit(c, "env/stg", [%{path: "ui/consent_banner/soft", delete: true}])
      assert env_versions(c.staging) == %{}
    end

    test "imported components and kits are part of the version key", c do
      card = %{
        path: "ui/component/card/index.tsx",
        content: "export function Card() { return null }\n"
      }

      uses = [
        card,
        %{path: "ui/in_app/promo/ui.json", content: "{}"},
        %{
          path: "ui/in_app/promo/index.tsx",
          content:
            ~s|import { Card } from "@ui/card";\nexport default function P() { return Card() }\n|
        }
      ]

      assert {:ok, _} = commit(c, "main", uses)

      assert {:ok, %{versions: [_]}} =
               Ops.run("ui_kit.get", c.admin, %{project_id: c.project, item: "ui/in_app/promo"})

      assert {:ok, _} =
               commit(c, "main", [%{card | content: "export function Card() { return 1 }\n"}])

      assert {:ok, %{versions: [v2, _]}} =
               Ops.run("ui_kit.get", c.admin, %{project_id: c.project, item: "ui/in_app/promo"})

      assert v2.output["imports"] == ["ui/component/card"]

      # deleting the component breaks its importer
      assert {:error, %{message: msg}} =
               commit(c, "main", [%{path: "ui/component/card", delete: true}])

      assert msg =~
               "ui/in_app/promo/index.tsx:1: component ui/component/card is not in this commit"
    end

    test "React emails are items", c do
      email =
        ~s|import { Html } from "react-email";\nexport default function E() { return <Html /> }\n|

      assert {:ok, _} =
               commit(c, "main", [%{path: "templates/welcome/email.tsx", content: email}])

      assert {:ok, %{kind: "email", versions: [%{runtime: nil}]}} =
               Ops.run("ui_kit.get", c.admin, %{
                 project_id: c.project,
                 item: "templates/welcome/email.tsx"
               })
    end
  end

  describe "ui_kit.* Ops" do
    test "create, files, update_files, duplicate, history, diff and delete", c do
      assert {:ok,
              %{item: %{id: id, path: "ui/consent_banner/soft", title: "Soft banner"}, commit: c1}} =
               Ops.run("ui_kit.create", c.admin, %{
                 project_id: c.project,
                 kind: "consent_banner",
                 name: "soft",
                 branch: "main",
                 title: "Soft banner"
               })

      assert {:error, %{code: :conflict}} =
               Ops.run("ui_kit.create", c.admin, %{
                 project_id: c.project,
                 kind: "consent_banner",
                 name: "soft",
                 branch: "main"
               })

      for kind <- Manifest.kinds(), format <- ["tsx", "html"] do
        assert {:ok, %{item: %{kind: ^kind}}} =
                 Ops.run("ui_kit.create", c.admin, %{
                   project_id: c.project,
                   kind: kind,
                   name: "s-#{format}",
                   branch: "scaffolds",
                   format: format
                 })
      end

      assert {:ok, %{path: "ui/consent_banner/soft", files: files}} =
               Ops.run("ui_kit.files", c.admin, %{project_id: c.project, item: id, ref: "main"})

      assert Enum.map(files, & &1.path) ==
               ~w(fixtures/default.json index.tsx strings/en.json ui.json)

      assert Enum.find(files, &(&1.path == "index.tsx")).content =~ "actions.denyAll()"

      assert {:ok, %{commit: c2, item: %{id: ^id}}} =
               Ops.run("ui_kit.update_files", c.admin, %{
                 project_id: c.project,
                 item: id,
                 branch: "main",
                 message: "copy",
                 parent: c1.sha,
                 files: [
                   %{path: "strings/en.json", content: ~s({"deny": "No", "accept": "Yes"})},
                   %{
                     path: "assets/logo.png",
                     content: Base.encode64(<<137, 80>>),
                     encoding: "base64"
                   }
                 ]
               })

      assert {:ok, %{files: files}} =
               Ops.run("ui_kit.files", c.admin, %{project_id: c.project, item: id, ref: "main"})

      assert %{encoding: "base64", content: "iVA="} =
               Enum.find(files, &(&1.path == "assets/logo.png"))

      assert {:error, %{message: msg}} =
               Ops.run("ui_kit.update_files", c.admin, %{
                 project_id: c.project,
                 item: id,
                 branch: "main",
                 files: [%{path: "ui.json", content: ~s({"sandbox": "none"})}]
               })

      assert msg =~
               "ui invalid: ui/consent_banner/soft/ui.json:1: sandbox must be shadow or iframe"

      assert {:ok, %{item: %{path: "ui/consent_banner/soft-b", title: "Soft banner copy"}}} =
               Ops.run("ui_kit.duplicate", c.admin, %{
                 project_id: c.project,
                 item: id,
                 name: "soft-b",
                 branch: "main"
               })

      assert {:ok, %{commits: [%{sha: h2}, %{sha: h1}]}} =
               Ops.run("ui_kit.history", c.admin, %{project_id: c.project, item: id, ref: "main"})

      assert {h1, h2} == {c1.sha, c2.sha}

      assert {:ok, %{files: diff}} =
               Ops.run("ui_kit.diff", c.admin, %{
                 project_id: c.project,
                 item: id,
                 base: c1.sha,
                 head: "main"
               })

      assert Enum.map(diff, &{&1.path, &1.status}) == [
               {"ui/consent_banner/soft/assets/logo.png", "added"},
               {"ui/consent_banner/soft/strings/en.json", "modified"}
             ]

      {:ok, %{versions: [_, %{id: first}]}} =
        Ops.run("ui_kit.get", c.admin, %{project_id: c.project, item: id})

      assert {:ok, %{files: [_, _]}} =
               Ops.run("ui_kit.diff", c.admin, %{project_id: c.project, item: id, base: first})

      assert {:ok, %{item: nil}} =
               Ops.run("ui_kit.delete", c.admin, %{
                 project_id: c.project,
                 item: "ui/consent_banner/soft-b",
                 branch: "main"
               })

      assert {:error, %{code: :not_found}} =
               Ops.run("ui_kit.files", c.admin, %{
                 project_id: c.project,
                 item: "ui/consent_banner/soft-b",
                 ref: "main"
               })
    end

    test "bind and unbind: kinds, surveys, variants, audit; delete refuses bound items", c do
      others =
        for kind <- ["in_app", "survey"],
            f <- [{"ui.json", "{}"}, {"index.html", "<p></p>"}],
            do: %{path: "ui/#{kind}/a/#{elem(f, 0)}", content: elem(f, 1)}

      assert {:ok, _} = commit(c, "env/prod", banner() ++ others)
      bind = &Ops.run("ui_kit.bind", c.admin, Map.merge(%{env_id: c.env}, &1))

      assert {:ok,
              %{
                slot: "consent_banner",
                item_path: "ui/consent_banner/soft",
                version_id: "uiv_" <> _
              }} =
               bind.(%{slot: "consent_banner", item: "ui/consent_banner/soft"})

      assert {:error, %{code: :invalid_input, message: m}} =
               bind.(%{slot: "survey", item: "ui/consent_banner/soft"})

      assert m =~ "needs a survey item"

      assert {:error, %{code: :invalid_input}} =
               bind.(%{slot: "consent_banner:x", item: "ui/consent_banner/soft"})

      assert {:error, %{code: :not_found}} = bind.(%{slot: "survey:nope", item: "ui/survey/a"})

      assert {:ok, %{slot: "in_app:promo-1"}} =
               bind.(%{slot: "in_app:promo-1", item: "ui/in_app/a"})

      {:ok, _} =
        Store.create(
          c.project,
          %{key: "banner-test", name: "B", value_type: "boolean"},
          %Actor{
            kind: :system
          }
        )

      assert {:ok,
              %{variants: %{"flag" => "banner-test", "map" => %{"on" => "calm", "off" => nil}}}} =
               bind.(%{
                 slot: "consent_banner",
                 item: "ui/consent_banner/soft",
                 variants: %{flag: "banner-test", map: %{on: "calm", off: nil}}
               })

      assert {:error, %{code: :invalid_input, message: m}} =
               bind.(%{
                 slot: "consent_banner",
                 item: "ui/consent_banner/soft",
                 variants: %{flag: "banner-test", map: %{on: "loud"}}
               })

      assert m =~ "no variant loud"

      assert {:error, %{code: :invalid_input}} =
               bind.(%{
                 slot: "consent_banner",
                 item: "ui/consent_banner/soft",
                 variants: %{map: %{}}
               })

      assert {:ok, %{bindings: [%{slot: "consent_banner"}, %{slot: "in_app:promo-1"}]}} =
               Ops.run("ui_kit.bindings", c.admin, %{env_id: c.env})

      assert {:error, %{code: :conflict}} =
               Ops.run("ui_kit.delete", c.admin, %{
                 project_id: c.project,
                 item: "ui/consent_banner/soft",
                 branch: "main"
               })

      assert {:ok, %{slot: "consent_banner"}} =
               Ops.run("ui_kit.unbind", c.admin, %{env_id: c.env, slot: "consent_banner"})

      assert {:error, %{code: :not_found}} =
               Ops.run("ui_kit.unbind", c.admin, %{env_id: c.env, slot: "consent_banner"})

      ops =
        Repo.all(from(e in Entry, where: e.op in ["ui_kit.bind", "ui_kit.unbind"], select: e.op))

      assert Enum.frequencies(ops) == %{"ui_kit.bind" => 3, "ui_kit.unbind" => 1}
    end

    test "the ui permission resource: developers read and write, project admins deploy" do
      assert Authz.valid?("ui:deploy")
      assert Authz.role_grants?("developer", "ui:write")
      refute Authz.role_grants?("developer", "ui:deploy")
      assert Authz.role_grants?("project_admin", "ui:deploy")
      assert Authz.role_grants?("viewer", "ui:read")
      refute Authz.role_grants?("viewer", "ui:write")
      assert Authz.covers?("ui:deploy", "ui:write")
    end
  end

  describe "protected envs" do
    test "binds wait for approval; UI pushes become deploy requests a second member applies", c do
      assert {:ok, _} = commit(c, "env/prod", banner())
      [%{version_id: v1}] = Map.values(env_versions(c.env))

      assert {:ok, %{require_approval: ["ui:deploy"]}} =
               Ops.run("environments.protection_update", c.admin, %{
                 env_id: c.env,
                 require_approval: ["ui:deploy"]
               })

      assert {:error, %{code: :approval_required}} =
               Ops.run("ui_kit.bind", c.admin, %{
                 env_id: c.env,
                 slot: "consent_banner",
                 item: "ui/consent_banner/soft"
               })

      changed = %{path: "ui/consent_banner/soft/strings/en.json", content: ~s({"deny": "Nope"})}

      assert {:ok, %{deploy_request_id: "dpr_" <> _ = dpr, messages: msgs}} =
               commit(c, "env/prod", [changed])

      assert "prod requires approval for UI changes" in msgs
      assert [%{version_id: ^v1}] = Map.values(env_versions(c.env))

      # an unrelated deploy outside git (dashboard, API, canary rollback) does not take the pending UI live
      assert :ok = GitDeploy.record(c.admin.id, c.env, "unrelated deploy")
      assert [%{version_id: ^v1}] = Map.values(env_versions(c.env))
      assert %{status: :pending} = Repo.get!(DeployRequest, dpr)

      # a push that does not touch UI items still goes live at once
      assert {:ok, %{deploy_request_id: nil}} =
               commit(c, "env/stg", [%{path: "README.md", content: "x"}])

      assert {:ok, %{status: :applied}} =
               Ops.run("deploy_requests.approve", second_admin(c), %{env_id: c.env, id: dpr})

      assert [%{version_id: v2}] = Map.values(env_versions(c.env))
      assert v2 != v1
    end
  end
end
