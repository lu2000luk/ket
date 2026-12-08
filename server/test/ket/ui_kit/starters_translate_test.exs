defmodule Ket.UiKit.StartersTranslateTest do
  # UI Kit dashboard Ops (roadmap #380, 19 §13): the starter gallery (every starter passes the push check and
  # ui_kit.create copies one), the AI translation of missing strings (the Fast model call replaced by `opts[:chat]`,
  # placeholders checked) and motion specs from the curve editor in ui.json. Git store: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops}
  alias Ket.Ops.UiKit.{Placeholders, StarterFiles}
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.ConnectorsFixture
  alias Ket.UiKit.Manifest

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    root = Path.join(System.tmp_dir!(), "ket-uist-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: root)

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    viewer = Repo.insert!(%Member{email: "v#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: c.org, member_id: viewer.id, role: "viewer"})
    Map.put(c, :viewer, %Actor{kind: :member, id: viewer.id, org_id: c.org})
  end

  @ctx %{components: MapSet.new(), kits: MapSet.new()}

  describe "starters" do
    test "every starter passes the push check of its kind", _c do
      starters = StarterFiles.all()
      assert length(starters) == 5 * 7

      for s <- starters do
        assert {:ok, out, _warnings} =
                 Manifest.check(s.kind, "ui/#{s.kind}/x", s.files, @ctx),
               "#{s.id} fails its check"

        assert out["manifest"]["kind"] == s.kind
      end

      # the banner contract: a reachable deny action in every design
      for s <- StarterFiles.all("consent_banner"),
          do: assert(s.files["index.tsx"] =~ "actions.denyAll()")
    end

    test "ui_kit.starters lists them, by kind and without files", c do
      assert {:ok, %{starters: all}} =
               Ops.run("ui_kit.starters", c.admin, %{project_id: c.project})

      assert length(all) == 35

      assert {:ok, %{starters: banners}} =
               Ops.run("ui_kit.starters", c.viewer, %{
                 project_id: c.project,
                 kind: "consent_banner",
                 content: false
               })

      assert Enum.map(banners, & &1.design) ==
               ~w(default minimal soft glass bold compact playful)

      assert Enum.all?(banners, &(&1.files == %{}))
      assert hd(banners).title == "Default consent banner"
    end

    test "ui_kit.create copies a starter, keeps a given title and refuses another kind's", c do
      assert {:ok, %{item: %{path: "ui/survey/calm", title: "Calm NPS"}}} =
               Ops.run("ui_kit.create", c.admin, %{
                 project_id: c.project,
                 kind: "survey",
                 name: "calm",
                 branch: "main",
                 starter: "survey/soft",
                 title: "Calm NPS"
               })

      assert {:ok, %{files: files}} =
               Ops.run("ui_kit.files", c.admin, %{
                 project_id: c.project,
                 item: "ui/survey/calm",
                 ref: "main"
               })

      tsx = Enum.find(files, &(&1.path == "index.tsx")).content
      assert tsx =~ "KitInput"
      assert tsx =~ "rounded-full"
      refute tsx =~ "@@"
      ui = Jason.decode!(Enum.find(files, &(&1.path == "ui.json")).content)
      assert ui["motion"]["enter"] == "spring-subtle"
      assert ui["title"] == "Calm NPS"

      assert {:error, %{code: :invalid_input, details: %{field: "starter"}}} =
               Ops.run("ui_kit.create", c.admin, %{
                 project_id: c.project,
                 kind: "in_app",
                 name: "x",
                 branch: "main",
                 starter: "survey/soft"
               })
    end
  end

  describe "motion specs in ui.json" do
    defp banner(motion) do
      %{
        "ui.json" => Jason.encode!(%{"title" => "B", "motion" => motion}),
        "index.tsx" =>
          "export default function B({ actions }: any) { return <button onClick={() => actions.denyAll()}>x</button>; }\n"
      }
    end

    defp check(motion),
      do: Manifest.check("consent_banner", "ui/consent_banner/b", banner(motion), @ctx)

    test "presets, tuned easings and springs pass; anything else fails" do
      assert {:ok, _, _} = check(%{"enter" => "spring-subtle"})

      assert {:ok, _, _} =
               check(%{
                 "enter" => %{
                   "preset" => "slide",
                   "duration" => 240,
                   "easing" => "cubic-bezier(.2, .8, .2, 1)"
                 },
                 "exit" => %{
                   "preset" => "fade",
                   "spring" => %{"stiffness" => 300, "damping" => 20, "mass" => 1}
                 },
                 "list" => %{"preset" => "fade", "stagger" => 40}
               })

      for bad <- [
            %{"enter" => %{"easing" => "url(x)"}},
            %{"enter" => %{"duration" => 99_999}},
            %{"enter" => %{"spring" => %{"mass" => 0}}},
            %{"enter" => %{"color" => "red"}},
            %{"other" => "fade"}
          ] do
        assert {:error, [%{"code" => "ui_manifest_invalid"} | _]} = check(bad)
      end
    end
  end

  describe "Placeholders" do
    test "ICU arguments with selector keys, liquid and printf tokens" do
      assert Placeholders.mismatch("Hi {name}", "Hallo {name}") == nil
      assert Placeholders.mismatch("Hi {name}", "Hallo {nom}") =~ "placeholders differ"

      plural = "{n, plural, one {# cookie} other {# cookies}}"
      assert Placeholders.mismatch(plural, "{n, plural, one {# Cookie} other {# Cookies}}") == nil
      assert Placeholders.mismatch(plural, "{n, plural, other {# Cookies}}") =~ "n:one"

      assert Placeholders.mismatch(plural, "{n, plural, one {# Cookie} other {# Cookies}") ==
               "unbalanced braces"

      assert Placeholders.mismatch("{{ user.name }} has %s items", "%s Artikel für {{user.name}}") ==
               nil

      assert Placeholders.mismatch("Save %{count}", "Speichern") =~ "%{count}"
      assert Placeholders.mismatch("{d, date, short}", "{d, date, long}") == nil
      assert Placeholders.mismatch("no braces", "keine") == nil

      assert {:ok, ["g:female", "g:other", "{g,select}", "{name}"]} =
               Placeholders.tokens("{g, select, female {{name}} other {they}}")
    end
  end

  describe "ui_kit.translate" do
    defp chat(content) do
      test = self()

      fn env_id, model, body, meta ->
        send(test, {:chat, env_id, model, body, meta})
        {:ok, %{message: %{"content" => content}, cost_micros: 17}}
      end
    end

    defp translate(c, input, chat, actor \\ nil),
      do:
        Ops.run("ui_kit.translate", actor || c.admin, Map.put(input, :env_id, c.env), chat: chat)

    test "drafts the missing keys of unsaved strings; placeholder changes are rejected", c do
      answer =
        Jason.encode!(%{
          translations: %{
            "accept" => "Alle akzeptieren",
            "count" => "{n, plural, one {# Cookie} other {# Cookies}}",
            "hello" => "Hallo {nom}"
          }
        })

      input = %{
        item: "ui/consent_banner/soft",
        locale: "de",
        instruction: "informal",
        strings: %{
          source: %{
            "accept" => "Accept all",
            "deny" => "Reject all",
            "count" => "{n, plural, one {# cookie} other {# cookies}}",
            "hello" => "Hi {name}"
          },
          target: %{"deny" => "Alle ablehnen"}
        }
      }

      assert {:ok, out} = translate(c, input, chat("```json\n" <> answer <> "\n```"))
      assert out.locale == "de" and out.source_locale == "en"

      assert out.translations == %{
               "accept" => "Alle akzeptieren",
               "count" => "{n, plural, one {# Cookie} other {# Cookies}}"
             }

      assert [%{key: "hello", reason: "placeholders differ" <> _}] = out.rejected
      assert out.cost_micros == 17

      env = c.env
      assert_received {:chat, ^env, "ket.agent.fast", body, %{purpose: "fast"}}
      [_system, %{"content" => user}] = body["messages"]
      assert user =~ "Target locale: de"
      assert user =~ "Instruction: informal"
      refute user =~ "Reject all"

      schema = body["response_format"]["json_schema"]["schema"]
      assert schema["properties"]["translations"]["required"] == ~w(accept count hello)
    end

    test "reads strings/<locale>.json of the item at a ref; nothing missing makes no call", c do
      files = [
        %{
          path: "ui/in_app/hi/ui.json",
          content: ~s({"title": "Hi", "locales": {"default": "en"}})
        },
        %{
          path: "ui/in_app/hi/index.tsx",
          content:
            "export default function M({ actions }: any) { return <button onClick={() => actions.dismiss()}>x</button>; }\n"
        },
        %{path: "ui/in_app/hi/strings/en.json", content: ~s({"close": "Close", "more": "More"})},
        %{path: "ui/in_app/hi/strings/fr.json", content: ~s({"close": "Fermer"})}
      ]

      assert {:ok, _} =
               Ops.run("git_commits.create", c.admin, %{
                 project_id: c.project,
                 branch: "main",
                 message: "t",
                 files: files
               })

      assert {:ok, %{translations: %{"more" => "Plus"}, rejected: []}} =
               translate(
                 c,
                 %{item: "ui/in_app/hi", locale: "fr", ref: "main"},
                 chat(~s({"translations": {"more": "Plus"}}))
               )

      assert_received {:chat, _, _, body, _}

      assert body["response_format"]["json_schema"]["schema"]["properties"]["translations"][
               "required"
             ] ==
               ["more"]

      assert {:ok, %{translations: %{}, cost_micros: 0}} =
               translate(
                 c,
                 %{item: "ui/in_app/hi", locale: "fr", ref: "main", keys: []},
                 chat("{}")
               )

      refute_received {:chat, _, _, _, _}
    end

    test "bad locales, bad answers, missing keys and viewers", c do
      s = %{source: %{"a" => "A"}, target: %{}}

      assert {:error, %{code: :invalid_input}} =
               translate(c, %{item: "ui/x/y", locale: "../x", strings: s}, chat("{}"))

      assert {:error, %{code: :upstream_error}} =
               translate(c, %{item: "ui/x/y", locale: "de", strings: s}, chat("sorry"))

      assert {:ok,
              %{translations: %{}, rejected: [%{key: "a", reason: "missing from the answer"}]}} =
               translate(
                 c,
                 %{item: "ui/x/y", locale: "de", strings: s},
                 chat(~s({"translations": {}}))
               )

      assert {:error, %{code: :forbidden}} =
               translate(c, %{item: "ui/x/y", locale: "de", strings: s}, chat("{}"), c.viewer)
    end
  end
end
