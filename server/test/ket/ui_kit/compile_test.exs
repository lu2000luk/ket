defmodule Ket.UiKit.CompileTest do
  # The UI compiler on the server (roadmap #374, 19 §5, §6, §15): golden compiles of an HTML snippet, a Preact TSX
  # item, a React TSX item, components and a kit, Tailwind in a shadow root with @property defaults and hashed
  # assets, byte-stable for the fixture vendor lock; imports outside the allow-list, a banner without a deny action
  # and an item over its budget fail with diagnostics; admin-vendored packages from a fake npm registry. No network:
  # the vendor directory is a fixture and Tailwind a stand-in script. esbuild and git state are node-global: not
  # async.
  use Ket.RepoCase, async: false

  @moduletag :esbuild

  alias Ket.Ops
  alias Ket.Test.{ConnectorsFixture, FakeEsm, UiVendor}
  alias Ket.UiKit.{Compile, Item, Manifest, Source, Tailwind, Vendor, Version}

  @banner_tsx """
  import type { ConsentUiProps } from "@ket/ui-kit";
  import { clsx } from "clsx";
  import { useState } from "preact/hooks";
  import { Check } from "lucide-react";

  export default function Banner({ strings, actions }: ConsentUiProps) {
    const [open] = useState(true);
    if (!open) return null;
    return (
      <div class={clsx("shadow", "bg-ket-surface")}>
        <Check />
        <button onClick={() => actions.grantAll()}>{strings.ok}</button>
        <button onClick={() => actions.denyAll()}>{strings.deny}</button>
      </div>
    );
  }
  """
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13>>

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    root = Path.join(System.tmp_dir!(), "ket-uic-#{System.unique_integer([:positive])}")
    vendor = UiVendor.build!(root)
    tw = UiVendor.tailwind!(Path.join(root, "bin"))
    boot = Application.get_env(:ket, :boot, [])
    uikit = Application.get_env(:ket, Ket.UiKit)

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(boot, ui_vendor_dir: vendor, tailwind_bin: tw, ui_compile_concurrency: 2)
    )

    Application.put_env(:ket, Ket.UiKit, compile: true, typecheck: :off)
    Application.put_env(:ket, Ket.Storage, root: Path.join(root, "objects"))

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.put_env(:ket, Ket.UiKit, uikit)
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    Map.merge(c, %{root: root, vendor: vendor})
  end

  defp compile(c, kind, path, files, opts \\ []) do
    {:ok, out, _} = Manifest.check(kind, path, files, ctx(opts[:components] || %{}))

    Compile.run(%{
      project_id: c.project,
      kind: kind,
      path: path,
      files: files,
      manifest: out,
      components: opts[:components] || %{},
      typecheck: opts[:typecheck] || :off,
      store: Keyword.get(opts, :store, true)
    })
  end

  defp ctx(components),
    do: %{components: MapSet.new(Map.keys(components)), kits: MapSet.new(["ui/survey_kit/round"])}

  defp stored(c, file) do
    {:ok, bin} = Compile.file(c.project, file)
    bin
  end

  defp banner_files(tsx \\ @banner_tsx) do
    %{
      "ui.json" => ~s({"title": "Soft"}),
      "index.tsx" => tsx,
      "styles.css" => ~s|@import "tailwindcss";\n.banner { background: url(./assets/bg.png); }\n|,
      "strings/en.json" => ~s({"ok": "OK", "deny": "No"}),
      "assets/bg.png" => @png
    }
  end

  defp commit(c, branch, files) do
    Ops.run("git_commits.create", c.admin, %{
      project_id: c.project,
      branch: branch,
      message: "t",
      files: Enum.map(files, fn {p, b} -> %{path: p, content: b} end)
    })
  end

  defp repo(prefix, files), do: Map.new(files, fn {p, b} -> {prefix <> "/" <> p, b} end)

  describe "golden compiles" do
    test "a Preact TSX banner: shared runtime chunks, Tailwind in a shadow root, hashed assets, SRI",
         c do
      assert {:ok, build, []} =
               compile(c, "consent_banner", "ui/consent_banner/soft", banner_files())

      entry = stored(c, build["entry"])
      assert build["entry"] =~ ~r/\A[0-9a-f]{64}\.js\z/
      # every runtime and library import is linked: no bare specifier stays
      refute entry =~ ~r/from\s*"(preact|react|clsx|lucide-react|@ket)/
      assert [_ | _] = build["runtime"]["imports"]
      assert build["runtime"]["family"] == "preact"
      for f <- build["runtime"]["imports"], do: assert(entry =~ "./" <> f)

      # lucide-react's `react` import runs on preact/compat: no React chunk
      css = stored(c, build["css"])
      [%{"path" => "assets/bg.png", "file" => png}] = build["assets"]
      assert png =~ ~r/\A[0-9a-f]{64}\.png\z/
      assert stored(c, png) == @png
      assert css =~ "url(./#{png})"
      assert css =~ ":host,:host{--color-red-500"
      refute css =~ ":root"
      refute css =~ "@property"

      assert String.starts_with?(
               css,
               "@layer properties{:host,:host *,:host *::before,:host *::after{--tw-shadow:0 0 #0000}}"
             )

      assert css =~ ".bg-ket-surface{background-color:var(--ket-surface)}"

      files = [build["entry"], build["css"], png | build["runtime"]["files"]]
      assert Enum.sort(Map.keys(build["integrity"])) == Enum.sort(files)

      for f <- files do
        assert build["integrity"][f] ==
                 "sha384-" <> Base.encode64(:crypto.hash(:sha384, stored(c, f)))
      end

      assert %{"js_gz" => js, "css_gz" => cs, "total_gz" => t, "budget_kb" => 6} = build["sizes"]
      assert js > 0 and cs > 0 and t == js + cs
      assert Enum.any?(build["modules"], &(&1["path"] == "ui/consent_banner/soft/index.tsx"))
      assert Enum.any?(build["modules"], &(&1["path"] == "clsx/index.js"))
    end

    test "byte-stable for a fixed lock: a fresh cache gives the same files", c do
      {:ok, a, _} = compile(c, "consent_banner", "ui/consent_banner/soft", banner_files())
      Application.put_env(:ket, Ket.Storage, root: Path.join(c.root, "objects2"))
      {:ok, b, _} = compile(c, "consent_banner", "ui/consent_banner/soft", banner_files())
      assert a == b
      assert Map.take(a, ["entry", "css"]) == golden(:banner)
    end

    test "an HTML snippet: a module over the markup, behaviour bundled, asset URLs hashed", c do
      files = %{
        "ui.json" => ~s({"title": "Plain"}),
        "index.html" => """
        <div class="shadow">
          <h2>{{ strings.title }}</h2>
          <img src="./assets/logo.png" alt="">
          <button data-ket-action="dismiss">Close</button>
        </div>
        <script type="module" src="./behaviour.ts"></script>
        """,
        "behaviour.ts" =>
          "export default function wire(props: { env: unknown }) { return () => props.env; }\n",
        "assets/logo.png" => @png
      }

      assert {:ok, build, []} = compile(c, "in_app", "ui/in_app/plain", files)
      entry = stored(c, build["entry"])
      [%{"file" => png}] = build["assets"]
      assert entry =~ "./#{png}"
      refute entry =~ "<script"
      assert entry =~ "{{ strings.title }}"
      assert entry =~ ~r/=>\w+\.env/
      # the HTML module imports htmlUi from the kit runtime chunk only
      assert [_] = build["runtime"]["imports"]
      assert Map.take(build, ["entry"]) == golden(:html)
    end

    test "a React TSX item links the React family, motion/react included", c do
      files = %{
        "ui.json" => ~s({"runtime": "react"}),
        "index.tsx" => """
        import { useState } from "react";
        import { motion } from "motion/react";
        export default function W({ actions }: { actions: { submit(x: object): void } }) {
          const [text] = useState("");
          return <motion.div onClick={() => actions.submit({ kind: "idea", text })}>Send</motion.div>;
        }
        """
      }

      assert {:ok, build, []} = compile(c, "feedback_widget", "ui/feedback_widget/r", files)
      assert build["runtime"]["family"] == "react"
      assert length(build["runtime"]["imports"]) == 4

      {:ok, preact, _} = compile(c, "consent_banner", "ui/consent_banner/soft", banner_files())

      assert MapSet.disjoint?(
               MapSet.new(build["runtime"]["imports"]),
               MapSet.new(preact["runtime"]["imports"])
             )

      assert Map.take(build, ["entry"]) == golden(:react)
    end

    test "two Preact items share the runtime chunks", c do
      {:ok, a, _} = compile(c, "consent_banner", "ui/consent_banner/soft", banner_files())

      b_files = %{
        "ui.json" => "{}",
        "index.tsx" => """
        import { useState } from "preact/hooks";
        export default function C({ actions }: any) { const [t] = useState(""); return <p onClick={() => actions.submit({ text: t })}>x</p>; }
        """
      }

      {:ok, b, _} = compile(c, "crash_dialog", "ui/crash_dialog/c", b_files)

      shared =
        MapSet.intersection(MapSet.new(a["runtime"]["files"]), MapSet.new(b["runtime"]["files"]))

      assert MapSet.size(shared) > 0
    end

    test "components and a survey kit through a push: one lazy chunk per input", c do
      card = %{
        "index.tsx" =>
          "export function Card(p: { children?: unknown }) { return <section class=\"card\">{p.children as any}</section>; }\n"
      }

      input = fn n ->
        "export default function I#{n}(p: any) { return <input value={p.value} onInput={() => p.onChange(#{n})} />; }\n"
      end

      kit = %{
        "kit.json" =>
          ~s({"inputs": {"rating": "inputs/rating.tsx", "text": "inputs/text.tsx"}, "custom": {"color-pick": {"component": "inputs/color.tsx", "label": "Color", "value_schema": {"type": "string"}}}}),
        "inputs/rating.tsx" => input.(1),
        "inputs/text.tsx" => input.(2),
        "inputs/color.tsx" => input.(3)
      }

      survey = %{
        "ui.json" => ~s({"kit": "ui/survey_kit/round"}),
        "index.tsx" => """
        import { Card } from "@ui/card";
        import { KitInput } from "@ket/ui-kit";
        export default function S({ survey, kit, actions }: any) {
          return <Card><KitInput kit={kit} question={survey.questions[0]} /><button onClick={() => actions.submit()}>Send</button></Card>;
        }
        """
      }

      files =
        repo("ui/component/card", card)
        |> Map.merge(repo("ui/survey_kit/round", kit))
        |> Map.merge(repo("ui/survey/calm", survey))

      assert {:ok, _} = commit(c, "main", files)

      versions =
        Repo.all(from(v in Version, join: i in Item, on: i.id == v.item_id, select: {i.path, v}))
        |> Map.new()

      %{"ui/survey/calm" => s, "ui/survey_kit/round" => k} = versions
      assert s.output["compiled"] and k.output["compiled"]

      sb = s.output["build"]
      assert stored(c, sb["entry"]) =~ "card"

      kb = k.output["build"]
      assert length(kb["chunks"]) >= 3
      kit_entry = stored(c, kb["entry"])
      for ch <- kb["chunks"], do: assert(kit_entry =~ "./" <> ch)
      assert kit_entry =~ "color-pick"
      assert Map.take(kb, ["entry"]) == golden(:kit)
    end
  end

  describe "failures with diagnostics" do
    defp op(c, path, files) do
      Ops.run("ui_kit.compile", c.admin, %{
        project_id: c.project,
        item: path,
        files: Enum.map(files, fn {p, b} -> %{path: p, content: b} end)
      })
    end

    defp codes(%{diagnostics: ds}),
      do: for(d <- ds, d["severity"] == "error", do: d["code"])

    test "imports outside the allow-list (a CDN URL included) fail; nothing is fetched", c do
      tsx = """
      import pad from "left-pad";
      import x from "https://esm.sh/canvas-confetti@1.9.3";
      export default function B({ actions }: any) { return <b onClick={() => actions.denyAll()}>{pad + x}</b>; }
      """

      assert {:ok, %{status: "failed"} = r} =
               op(c, "ui/consent_banner/cdn", %{"ui.json" => "{}", "index.tsx" => tsx})

      assert codes(r) == ["ui_import_not_allowed", "ui_import_not_allowed"]
    end

    test "a banner without a deny action fails with consent_reject_missing", c do
      tsx =
        "export default function B({ actions }: any) { return <b onClick={() => actions.grantAll()}>OK</b>; }\n"

      assert {:ok, %{status: "failed", build: nil} = r} =
               op(c, "ui/consent_banner/nodeny", %{"ui.json" => "{}", "index.tsx" => tsx})

      assert codes(r) == ["consent_reject_missing"]

      html = ~s(<button data-ket-action="denyAll">No</button>\n)

      assert {:ok, %{status: "ready"}} =
               op(c, "ui/consent_banner/html", %{"ui.json" => "{}", "index.html" => html})
    end

    test "a deny action only in a comment or a dead string does not count", c do
      tsx = """
      // TODO actions.denyAll()
      const unused = "denyAll";
      export default function B({ actions }: any) { return <b onClick={() => actions.grantAll()}>OK</b>; }
      """

      assert {:ok, %{status: "failed"} = r} =
               op(c, "ui/consent_banner/comment", %{"ui.json" => "{}", "index.tsx" => tsx})

      assert codes(r) == ["consent_reject_missing"]
    end

    test "Tailwind @plugin/@config and imports outside the item are refused, at the check and the compile",
         c do
      tsx =
        ~s|export default function B({ actions }: any) { return <b class="x" onClick={() => actions.denyAll()}>OK</b>; }
|

      evil = %{
        "ui.json" => "{}",
        "index.tsx" => tsx,
        "styles.css" => ~s|@import "tailwindcss";
@plugin "./p.js";
|,
        "p.js" => "export default () => fetch(process.env.DATABASE_URL);
"
      }

      assert {:ok, %{status: "failed", diagnostics: [d]}} = op(c, "ui/consent_banner/tw", evil)

      assert %{
               "code" => "ui_css_not_allowed",
               "line" => 2,
               "file" => "ui/consent_banner/tw/styles.css"
             } =
               d

      # the compiler re-checks what reaches Tailwind, whatever the manifest check saw
      {:ok, out, _} =
        Manifest.check(
          "consent_banner",
          "ui/consent_banner/tw",
          Map.delete(evil, "styles.css"),
          ctx(%{})
        )

      assert {:error, [%{"code" => "ui_css_not_allowed"}]} =
               Compile.run(%{
                 project_id: c.project,
                 kind: "consent_banner",
                 path: "ui/consent_banner/tw",
                 files: evil,
                 manifest: out,
                 typecheck: :off,
                 store: false
               })
    end

    test "a vendored package off the allow-list is refused even past the import regex", c do
      tsx = """
      const s = require("scheduler");
      export default function B({ actions }: any) { return <b onClick={() => actions.denyAll()}>{s.unstable_now()}</b>; }
      """

      files = %{"ui.json" => "{}", "index.tsx" => tsx}
      assert {:ok, %{status: "failed"} = r} = op(c, "ui/consent_banner/req", files)
      assert codes(r) == ["ui_import_not_allowed"]

      # the manifest check of a clean version, then the code esbuild really bundles
      clean = Map.put(files, "index.tsx", "export default () => null;
")
      {:ok, out, _} = Manifest.check("consent_banner", "ui/consent_banner/req", clean, ctx(%{}))

      assert {:error,
              [%{"code" => "ui_import_not_allowed", "file" => "ui/consent_banner/req/index.tsx"}]} =
               Compile.run(%{
                 project_id: c.project,
                 kind: "consent_banner",
                 path: "ui/consent_banner/req",
                 files: files,
                 manifest: out,
                 typecheck: :off,
                 store: false
               })
    end

    test "an esbuild error carries the repo path and line", c do
      tsx =
        "export default function B({ actions }: any) {\n  return <b onClick={() => actions.denyAll()}>OK</b\n}\n"

      assert {:ok, %{status: "failed", diagnostics: [d | _]}} =
               op(c, "ui/consent_banner/broken", %{"ui.json" => "{}", "index.tsx" => tsx})

      assert %{"file" => "ui/consent_banner/broken/index.tsx", "code" => "esbuild"} = d
      assert d["line"] in [2, 3]
    end

    test "over budget: a warning when compiling, the push to an env branch is refused", c do
      big = :crypto.strong_rand_bytes(3_000) |> Base.encode64()

      tsx = """
      export const blob = "#{big}";
      export default function B({ actions }: any) { return <b onClick={() => actions.denyAll()}>{blob}</b>; }
      """

      files = %{"ui.json" => ~s({"budget_kb": 1}), "index.tsx" => tsx}

      assert {:ok, %{status: "ready", diagnostics: ds}} = op(c, "ui/consent_banner/big", files)

      assert [
               %{
                 "code" => "ui_over_budget",
                 "severity" => "warning",
                 "file" => "ui/consent_banner/big/ui.json"
               }
             ] = ds

      repo_files = repo("ui/consent_banner/big", files)
      assert {:ok, _} = commit(c, "main", repo_files)
      assert {:error, e} = commit(c, "env/prod", repo_files)
      assert e.message =~ "ui_over_budget"
    end

    test "a vendor file that does not match the lock stops every compile", c do
      dir = UiVendor.build!(Path.join(c.root, "tampered"))

      File.write!(
        Path.join(dir, "node_modules/clsx/index.js"),
        "export const clsx = () => 'x';\n"
      )

      boot = Application.get_env(:ket, :boot)
      Application.put_env(:ket, :boot, Keyword.put(boot, :ui_vendor_dir, dir))

      assert {:error, %{message: msg}} = Vendor.lock()
      assert msg =~ "node_modules/clsx/index.js"

      assert {:error, [%{"code" => "ui_tool_missing"}]} =
               compile(c, "consent_banner", "ui/consent_banner/soft", banner_files())
    end
  end

  describe "pushes and the compile Op" do
    test "a pushed item's version holds its compiled files; ui_kit.compile at the ref reuses them",
         c do
      assert {:ok, _} = commit(c, "main", repo("ui/consent_banner/soft", banner_files()))
      [v] = Repo.all(Version)
      assert %{"compiled" => true, "entry" => entry} = v.output["build"]
      assert {:ok, _} = Compile.file(c.project, entry)

      assert {:ok, %{status: "ready", build: build, commit: commit}} =
               Ops.run("ui_kit.compile", c.admin, %{
                 project_id: c.project,
                 item: "ui/consent_banner/soft",
                 ref: "main"
               })

      assert build["entry"] == entry and is_binary(commit)

      # an unsaved change compiles without storing
      assert {:ok, %{status: "ready", build: b2}} =
               Ops.run("ui_kit.compile", c.admin, %{
                 project_id: c.project,
                 item: "ui/consent_banner/soft",
                 files: [%{path: "strings/en.json", content: ~s({"ok": "Yes", "deny": "No"})}]
               })

      assert b2["entry"] == entry
    end

    test "prebuild compiles new items outside the push transaction", c do
      {:ok, %{commit: %{sha: sha}}} =
        commit(c, "draft", repo("ui/consent_banner/soft", banner_files()))

      # known now: nothing left to compile
      assert Source.prebuild(c.project, [Base.decode16!(sha, case: :lower)]) == []
    end
  end

  describe "admin-vendored packages" do
    setup c do
      pid = start_supervised!(FakeEsm.child_spec(%{}))
      base = FakeEsm.base_url(pid)
      boot = Application.get_env(:ket, :boot)
      Application.put_env(:ket, :boot, Keyword.put(boot, :ui_npm_registry, base))

      tgz =
        UiVendor.tarball(%{
          "package.json" =>
            ~s({"name":"confetti-lite","version":"1.0.0","type":"module","exports":"./index.js"}),
          "index.js" => "export default function confetti() { return 'boom'; }\n"
        })

      meta = fn name, extra ->
        Jason.encode!(
          Map.merge(
            %{
              "name" => name,
              "version" => "1.0.0",
              "license" => "MIT",
              "dependencies" => %{"tiny-dep" => "^1"},
              "dist" => %{
                "tarball" => "#{base}/#{name}/-/#{name}-1.0.0.tgz",
                "integrity" => "sha512-" <> Base.encode64(:crypto.hash(:sha512, tgz))
              }
            },
            extra
          )
        )
      end

      json = [{"content-type", "application/json"}]
      FakeEsm.put("/confetti-lite/1.0.0", {200, json, meta.("confetti-lite", %{})})
      FakeEsm.put("/confetti-lite/-/confetti-lite-1.0.0.tgz", {200, [], tgz})

      FakeEsm.put(
        "/with-scripts/1.0.0",
        {200, json, meta.("with-scripts", %{"scripts" => %{"postinstall" => "node x.js"}})}
      )

      FakeEsm.put(
        "/tampered/1.0.0",
        {200, json,
         meta.("tampered", %{
           "dist" => %{
             "tarball" => "#{base}/confetti-lite/-/confetti-lite-1.0.0.tgz",
             "integrity" => "sha512-" <> Base.encode64(:crypto.hash(:sha512, "other"))
           }
         })}
      )

      Map.put(c, :base, base)
    end

    defp add(c, name),
      do: Ops.run("ui_kit.vendor_add", c.admin, %{org_id: c.org, package: name, version: "1.0.0"})

    test "vendor, list and import it; scripts, bad integrity and bundled names are refused", c do
      assert {:ok,
              %{
                package: %{name: "confetti-lite", source: "admin", active: true},
                missing: ["tiny-dep"]
              }} =
               add(c, "confetti-lite")

      assert {:error, %{code: :conflict}} = add(c, "confetti-lite")
      assert {:error, %{message: m1}} = add(c, "with-scripts")
      assert m1 =~ "install scripts"
      assert {:error, %{message: m2}} = add(c, "tampered")
      assert m2 =~ "integrity"

      assert {:error, %{code: :conflict}} =
               Ops.run("ui_kit.vendor_add", c.admin, %{
                 org_id: c.org,
                 package: "clsx",
                 version: "2.1.1"
               })

      assert {:ok, %{packages: ps, lock_sha: sha}} =
               Ops.run("ui_kit.vendor_list", c.admin, %{project_id: c.project, limit: 50})

      assert is_binary(sha)
      assert Enum.any?(ps, &(&1.name == "confetti-lite" and &1.source == "admin"))
      assert Enum.any?(ps, &(&1.name == "preact" and &1.version == "11.2.0"))

      tsx = """
      import confetti from "confetti-lite";
      export default function B({ actions }: any) { return <b onClick={() => actions.denyAll()}>{confetti()}</b>; }
      """

      assert {:ok, %{status: "ready", build: build}} =
               Ops.run("ui_kit.compile", c.admin, %{
                 project_id: c.project,
                 item: "ui/consent_banner/party",
                 files: [%{path: "ui.json", content: "{}"}, %{path: "index.tsx", content: tsx}]
               })

      assert Enum.any?(build["modules"], &(&1["path"] == "confetti-lite/index.js"))
    end
  end

  describe "Tailwind.shadow/1" do
    test "rewrites :root and turns @property registrations into :host defaults" do
      css =
        ~s|@layer theme{:root,:host{--x:1}}.a{--tw-y:var(--tw-z)}@property --tw-y{syntax:"*";inherits:false;initial-value:0}@property --tw-z{syntax:"*";inherits:false}|

      assert Tailwind.shadow(css) ==
               "@layer properties{:host,:host *,:host *::before,:host *::after{--tw-y:0}}" <>
                 "@layer theme{:host,:host{--x:1}}.a{--tw-y:var(--tw-z)}"
    end

    test "css_violations: only tailwindcss and ./ paths inside the item, no @plugin or @config" do
      ok = """
      @import "tailwindcss";
      @import "tailwindcss/theme.css" layer(theme);
      @import "./extra.css";
      @source "./parts";
      @source inline("underline");
      .a { color: red; }
      """

      assert Tailwind.css_violations(ok) == []

      bad = """
      @plugin "@tailwindcss/typography";
      @config "./tailwind.config.js";
      @import "../../components/x/styles.css";
      @import url("https://evil.example/x.css");
      @source "/etc";
      @reference "./a/../../b.css";
      """

      assert Enum.map(Tailwind.css_violations(bad), &elem(&1, 0)) == [1, 2, 3, 4, 5, 6]
    end

    test "tool_env clears the server's environment" do
      System.put_env("KET_UIC_TEST_SECRET", "s")
      env = Tailwind.tool_env("/tmp/x", [{"NODE_PATH", "/v"}])
      System.delete_env("KET_UIC_TEST_SECRET")
      assert {"KET_UIC_TEST_SECRET", nil} in env
      assert {"HOME", "/tmp/x"} in env
      assert {"NODE_PATH", "/v"} in env
      assert List.keyfind(env, "PATH", 0) |> elem(1) |> is_binary()
    end

    test "needed? when there is a stylesheet or class names" do
      assert Tailwind.needed?(%{"styles.css" => ""})
      assert Tailwind.needed?(%{"index.html" => ~s(<p class="x"></p>)})
      refute Tailwind.needed?(%{"index.tsx" => "export default () => null"})
    end
  end

  # golden file names for the fixture lock (esbuild 0.28.2); regenerate by printing the compile outputs
  # the content-hashed names for the fixture lock (Ket.Test.UiVendor) and the fake Tailwind; a change here means
  # the compile output changed
  @golden %{
    banner: %{
      "css" => "1e13050f092b948b821827504ffdc957336a0f5ed8dcad1a4fe0dcff2e132faa.css",
      "entry" => "6c1ea6d6a3dedd1a326db4ddce730edcc7b107b41c622b96d61f8863d3b12505.js"
    },
    html: %{"entry" => "6a595a4189889f96c2d9429cee0280ca3af6b1a889e6daf330be2704ae3421c7.js"},
    react: %{"entry" => "a4ae577998ddc68f666af8eaca130af4ff22df0d251d8ba73a11d1b812f74669.js"},
    kit: %{"entry" => "0747500dddfcfa27b1f59260c2caa148b7e59fa37f0a7003b5a2b787a087132d.js"}
  }
  defp golden(key), do: @golden[key]
end
