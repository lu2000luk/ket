defmodule Ket.Messaging.TemplatesTest do
  # Message templates (roadmap #211, 05 §11.5, R-28): Liquid escaping and filters (golden renders), the save-time
  # checks (variables, vars_schema, CAN-SPAM, MJML and its raw-HTML fallback), the templates.* Ops, per-locale
  # previews, the member-only test send, repo templates pinned per env deploy, the send pipeline's render step and
  # signed click URLs. Oban, the app env and the git store are node-global: not async.
  use Ket.RepoCase, async: false

  import Plug.Test

  alias Ket.Messaging.{Deliveries, Delivery, Links, Send, Template, Templates}
  alias Ket.Messaging.Templates.{Compile, Context, Liquid, MJML, RepoSource}
  alias Ket.Ops
  alias Ket.Test.{ConnectorsFixture, FakeESP}

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    esp = FakeESP.start()

    root = Path.join(System.tmp_dir!(), "ket-tpl-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: root)
    boot = Application.get_env(:ket, :boot, [])
    Application.put_env(:ket, :boot, Keyword.put(boot, :public_url, "https://ket.example.com"))
    previous = Application.get_env(:ket, Ket.Messaging)
    Application.put_env(:ket, Ket.Messaging, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      FakeESP.stop(esp)
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
      Application.put_env(:ket, :boot, boot)
      Application.delete_env(:ket, MJML)

      if previous,
        do: Application.put_env(:ket, Ket.Messaging, previous),
        else: Application.delete_env(:ket, Ket.Messaging)
    end)

    Map.merge(c, %{esp: esp, user: Ket.ID.derive_user(c.env, :app_user, "u1")})
  end

  defp render!(src, mode, data, opts \\ []) do
    {:ok, tpl, _} = Liquid.parse(src, mode)
    {:ok, out, _} = Liquid.render(tpl, data, [mode: mode] ++ opts)
    out
  end

  defp postmark!(c) do
    {:ok, out} =
      Ops.run("channels.connect", c.admin, %{
        env_id: c.env,
        provider: "postmark",
        name: "pm",
        config: %{"from" => "news@example.com", "base_url" => FakeESP.url(c.esp, "postmark")},
        secrets: %{"api_key" => "k"}
      })

    out
  end

  defp create(c, attrs) do
    Ops.run(
      "templates.create",
      c.admin,
      Map.merge(
        %{project_id: c.project, name: "T", channel: "email", category: "transactional"},
        attrs
      )
    )
  end

  defp content(parts, locale \\ "en"),
    do: %{"default_locale" => locale, "locales" => %{locale => parts}}

  describe "Liquid escaping and filters (golden renders)" do
    test "HTML outputs are escaped unless raw; assigned values once; captures are not escaped twice" do
      data = %{"user" => %{"props" => %{"name" => "<b>Ada & Co</b>"}}}

      assert render!("<p>{{ user.props.name }}|{{ user.props.name | raw }}</p>", :html, data) ==
               "<p>&lt;b&gt;Ada &amp; Co&lt;/b&gt;|<b>Ada & Co</b></p>"

      assert render!("{% assign n = user.props.name %}{{ n }}", :html, data) ==
               "&lt;b&gt;Ada &amp; Co&lt;/b&gt;"

      assert render!(
               "{% capture x %}<i>{{ user.props.name }}</i>{% endcapture %}{{ x }}",
               :html,
               data
             ) ==
               "<i>&lt;b&gt;Ada &amp; Co&lt;/b&gt;</i>"

      # a capture name re-bound to end-user data is escaped where it is printed
      assert render!(
               "{% capture n %}Hi{% endcapture %}{% assign n = user.props.name %}{{ n }}",
               :html,
               data
             ) == "&lt;b&gt;Ada &amp; Co&lt;/b&gt;"

      assert render!(
               "{% capture t %}Hi{% endcapture %}{% for t in user.props.tags %}{{ t }}{% endfor %}",
               :html,
               %{"user" => %{"props" => %{"tags" => ["<img src=x>"]}}}
             ) == "&lt;img src=x&gt;"

      assert render!("{{ user.props.name | upcase }}", :text, data) == "<B>ADA & CO</B>"

      # a capture name reused by assign or for is escaped where printed
      assert render!(
               "{% capture x %}a{% endcapture %}{% assign x = user.props.name %}{{ x }}",
               :html,
               data
             ) == "&lt;b&gt;Ada &amp; Co&lt;/b&gt;"

      assert render!(
               "{% capture x %}a{% endcapture %}{% for x in user.props.tags %}{{ x }}{% endfor %}",
               :html,
               %{"user" => %{"props" => %{"tags" => ["<i>"]}}}
             ) == "&lt;i&gt;"
    end

    test "Slack and Discord text neutralizes mentions and links from end-user data" do
      data = %{
        "user" => %{"props" => %{"name" => "<!channel> <https://evil|Reset> @everyone & co"}}
      }

      assert render!("Hi {{ user.props.name }}", :slack, data) ==
               "Hi &lt;!channel&gt; &lt;https://evil|Reset&gt; @everyone &amp; co"

      assert render!("Hi {{ user.props.name }}", :discord, data) ==
               "Hi <!channel> <https://evil|Reset> @​everyone & co"

      assert {Compile.mode("slack", "text"), Compile.mode("discord", "text")} ==
               {:slack, :discord}

      assert Compile.mode("email", "text") == :text
    end

    test "JSON bodies escape strings, | json emits a value; headers lose CR/LF" do
      data = %{"vars" => %{"q" => "say \"hi\"\n", "list" => [1, 2]}}

      assert render!(~s({"q": "{{ vars.q }}", "l": {{ vars.list | json }}}), :json, data) ==
               ~s({"q": "say \\"hi\\"\\n", "l": [1,2]})

      assert render!("Hi {{ vars.q }}Bcc: x@evil.test", :header, data) ==
               "Hi say \"hi\"Bcc: x@evil.test"
    end

    test "date, money, number, utm, track_link, notrack" do
      data = %{
        "vars" => %{"at" => "2026-03-01T22:30:00Z", "cents" => 123_456, "micros" => 4_200_000}
      }

      assert render!(~s({{ vars.at | date: "%Y-%m-%d %H:%M" }}), :text, data, tz: "Europe/Rome") ==
               "2026-03-01 23:30"

      assert render!(~s({{ vars.at | date: "%H:%M", tz: "America/New_York" }}), :text, data) ==
               "17:30"

      assert render!(~s({{ vars.cents | money: "USD" }}), :text, data) == "$1,234.56"

      assert render!(~s({{ vars.cents | money: "EUR" }}), :text, data, locale: "de") ==
               "1.234,56 €"

      assert render!(~s({{ vars.micros | money: "USD", unit: "micros" }}), :text, data) == "$4.20"
      assert render!(~s({{ vars.cents | number }}), :text, data, locale: "fr") == "123 456"

      assert render!(~s({{ "https://x.test/a?b=1" | utm: "spring" }}), :text, data) ==
               "https://x.test/a?b=1&utm_campaign=spring&utm_medium=email&utm_source=ket"

      assert render!(~s({{ "https://x.test/?utm_source=a" | utm: "spring" }}), :text, data) ==
               "https://x.test/?utm_source=a"

      assert render!(~s({{ "" | track_link: "promo" }}), :text, data) ==
               "https://ket.example.com/l/promo"

      assert render!(~s({{ "https://x.test" | notrack }}), :text, data) |> Links.strip() ==
               "https://x.test"
    end

    test "unsafe href/src become #; anchors become signed click URLs except notrack and Ket's own" do
      html =
        ~s[<a href="javascript:alert(1)">a</a><a href="&#106;avascript:x">b</a><a href="java&colon;x">c</a>] <>
          ~s(<img src="data:text/html,x"><a href="mailto:a@b.c">m</a><a href="/rel">r</a>)

      assert Links.sanitize(html) ==
               ~s(<a href="#">a</a><a href="#">b</a><a href="#">c</a><img src="#">) <>
                 ~s(<a href="mailto:a@b.c">m</a><a href="/rel">r</a>)

      assert Links.sanitize(
               ~s[<a href=javascript:alert(1)>x</a><a href=https://x.test>y</a><img src = data:x>]
             ) ==
               ~s[<a href=#>x</a><a href=https://x.test>y</a><img src = #>]

      out =
        Links.rewrite(
          ~s(<a href="https://x.test/1">1</a><a href="#{Links.notrack("https://x.test/2")}">2</a>) <>
            ~s(<a href="https://ket.example.com/p/v1/u/tok">u</a><a href="https://x.test/3?a=1&amp;b=2">3</a>),
          "dlv_01h455vb4pex5vsknk084sn02q"
        )

      assert [t1, t3] =
               Regex.scan(~r{/l/v1/c/([^"]+)}, out, capture: :all_but_first) |> List.flatten()

      assert out =~ ~s(href="https://x.test/2") and out =~ "/p/v1/u/tok"
      assert {:ok, %{index: 0, url: "https://x.test/1"}} = Links.verify_click(t1)
      assert {:ok, %{index: 1, url: "https://x.test/3?a=1&b=2"}} = Links.verify_click(t3)
      assert Links.verify_click(t1 <> "x") == :error
      assert Links.verify_click(String.replace(t1, ~r/^./, "A")) == :error
    end

    test "user tokens expire after 90 days" do
      now = ~U[2026-03-01 00:00:00Z]
      token = Links.user_token("env_x", "usr_y", now)
      assert {:ok, %{env_id: "env_x", user_id: "usr_y"}} = Links.verify_user_token(token, now)
      assert :error = Links.verify_user_token(token, DateTime.add(now, 91, :day))
    end

    test "unsubscribe links stay valid for 2 years, preference links for 90 days" do
      now = ~U[2026-03-01 00:00:00Z]

      token = fn kind ->
        kind |> Links.user_url("env_x", "usr_y", now) |> String.split("/") |> List.last()
      end

      assert {:ok, %{user_id: "usr_y"}} =
               Links.verify_user_token(token.(:unsubscribe), DateTime.add(now, 700, :day))

      assert :error = Links.verify_user_token(token.(:unsubscribe), DateTime.add(now, 731, :day))
      assert :error = Links.verify_user_token(token.(:preferences), DateTime.add(now, 91, :day))
    end
  end

  describe "the variable namespace" do
    test "the script ctx shape, allowlisted kv only, ket helpers and config", c do
      {:ok, _} = Ket.UserKV.set(c.admin, c.env, c.user, "plan", "pro")
      {:ok, _} = Ket.UserKV.set(c.admin, c.env, c.user, "secret_note", "x")

      ctx =
        Context.build(
          %{
            env_id: c.env,
            user_id: c.user,
            profile: %{
              props: %{"first_name" => "Ada", "$timezone" => "Europe/Rome", "$locale" => "it"}
            },
            event: %{"name" => "signup", "props" => %{"plan" => "pro"}},
            vars: %{"code" => "X1"},
            vars_schema: %{"kv" => ["plan", "$flags.x"]},
            locale: "it",
            now: ~U[2026-03-01 10:00:00Z]
          },
          hook_user: false
        )

      assert ctx["user"]["id"] == c.user and ctx["user"]["props"]["first_name"] == "Ada"
      assert ctx["user"]["kv"] == %{"plan" => "pro"}
      assert ctx["traits"]["locale"] == "it" and ctx["tz"] == "Europe/Rome"
      assert ctx["event"]["name"] == "signup" and ctx["vars"] == %{"code" => "X1"}
      assert ctx["env"]["slug"] == "prod" and ctx["project"]["slug"] == "app"
      assert ctx["now"] == "2026-03-01T10:00:00Z" and ctx["locale"] == "it"
      assert "https://ket.example.com/p/v1/u/" <> token = ctx["ket"]["unsubscribe_url"]
      assert {:ok, %{user_id: u}} = Links.verify_user_token(token, ~U[2026-03-01 10:00:00Z])
      assert u == c.user
      refute Map.has_key?(ctx, "secrets")
      assert Enum.sort(Map.keys(ctx)) == Enum.sort(Context.roots())
    end
  end

  describe "save-time checks" do
    test "unknown variables, vars_schema, kv allowlist, partials and Liquid syntax", c do
      schema = %{"type" => "object", "properties" => %{"code" => %{"type" => "string"}}}

      assert {:error, %{code: :template_invalid, details: %{errors: errors}}} =
               create(c, %{
                 key: "bad",
                 vars_schema: schema,
                 content:
                   content(%{
                     "subject" => "{{ secrets.k }}",
                     "html" =>
                       "{{ vars.nope }} {{ user.kv.plan }} {{ ket.what }} {% render 'x' %} {{ vars.code }}"
                   })
               })

      msgs = Enum.map(errors, & &1.message)
      assert Enum.any?(msgs, &(&1 =~ "unknown variable secrets"))
      assert Enum.any?(msgs, &(&1 =~ "vars.nope is not declared"))
      assert Enum.any?(msgs, &(&1 =~ "user.kv.plan is not listed"))
      assert Enum.any?(msgs, &(&1 =~ "unknown variable ket.what"))
      assert Enum.any?(msgs, &(&1 =~ "partials"))

      assert {:error,
              %{code: :template_invalid, message: "template invalid: en html: line 1" <> _}} =
               create(c, %{
                 key: "syntax",
                 content: content(%{"subject" => "s", "html" => "{% if %}"})
               })

      assert {:error, %{code: :invalid_input}} =
               create(c, %{key: "schema", vars_schema: %{"type" => "object", "minContains" => 1}})
    end

    test "CAN-SPAM for marketing email; raw on end-user data warns", c do
      assert {:error, %{code: :template_invalid, details: %{errors: [_, _]}}} =
               create(c, %{
                 key: "news",
                 category: "marketing",
                 content: content(%{"subject" => "News", "html" => "<p>Hi</p>"})
               })

      assert {:ok, %{current_version: 1, key: "news"}} =
               create(c, %{
                 key: "news",
                 category: "marketing",
                 content:
                   content(%{
                     "subject" => "News",
                     "html" =>
                       "<p>{{ user.props.bio | raw }}</p><a href=\"{{ ket.unsubscribe_url }}\">u</a>{{ ket.postal_address }}"
                   })
               })

      assert {:ok, %{version: %{warnings: [w]}}} =
               Ops.run("templates.get", c.admin, %{project_id: c.project, key: "news"})

      assert w =~ "raw output of end-user data user.props.bio"
    end

    test "MJML compiles once at save; without the NIF MJML is refused and raw HTML still works",
         c do
      assert MJML.available?()

      mjml =
        "<mjml><mj-body><mj-section><mj-column><mj-text>Hi {{ user.props.name }}</mj-text></mj-column></mj-section></mj-body></mjml>"

      assert {:ok, _} =
               create(c, %{key: "m", content: content(%{"subject" => "s", "mjml" => mjml})})

      {:ok, %{version: v}} = Ops.run("templates.get", c.admin, %{project_id: c.project, key: "m"})
      assert v.compiled["locales"]["en"]["format"] == "mjml"
      assert v.compiled["locales"]["en"]["html"] =~ "<!doctype html>"
      assert v.compiled["locales"]["en"]["html"] =~ "{{ user.props.name }}"

      Application.put_env(:ket, MJML, available: false)
      refute MJML.available?()

      assert {:error,
              %{code: :template_invalid, details: %{errors: [%{reason: "mjml_unavailable"}]}}} =
               create(c, %{key: "m2", content: content(%{"subject" => "s", "mjml" => mjml})})

      assert {:ok, _} =
               create(c, %{
                 key: "h2",
                 content: content(%{"subject" => "s", "html" => "<p>ok</p>"})
               })

      assert {:ok, %{mjml: false, filters: fs}} =
               Ops.run("templates.capabilities", c.admin, %{project_id: c.project})

      assert "money" in fs and "upcase" in fs

      assert {:ok, %{valid: false, mjml: false}} =
               Ops.run("templates.validate", c.admin, %{
                 project_id: c.project,
                 channel: "email",
                 category: "transactional",
                 content: content(%{"subject" => "s", "mjml" => mjml})
               })
    end
  end

  describe "templates.* Ops" do
    test "stored versions, list, versions, get by version, archive", c do
      {:ok, _} =
        Ops.run("topics.create", c.admin, %{
          project_id: c.project,
          key: "news",
          name: "N",
          channels: ["email"]
        })

      assert {:ok, %{current_version: 0, topic: nil}} = create(c, %{key: "welcome"})

      assert {:ok, %{current_version: 1}} =
               Ops.run("templates.update", c.admin, %{
                 project_id: c.project,
                 key: "welcome",
                 content: content(%{"subject" => "v1", "html" => "<p>1</p>"})
               })

      assert {:ok, %{current_version: 2, name: "Welcome"}} =
               Ops.run("templates.update", c.admin, %{
                 project_id: c.project,
                 key: "welcome",
                 name: "Welcome",
                 content: content(%{"subject" => "v2", "html" => "<p>2</p>"})
               })

      assert {:ok, %{templates: [%{key: "welcome"}], next: nil}} =
               Ops.run("templates.list", c.admin, %{project_id: c.project, channel: "email"})

      assert {:ok, %{versions: [%{version: 2}, %{version: 1}]}} =
               Ops.run("templates.versions", c.admin, %{project_id: c.project, key: "welcome"})

      assert {:ok,
              %{version: %{version: 1, content: %{"locales" => %{"en" => %{"subject" => "v1"}}}}}} =
               Ops.run("templates.get", c.admin, %{
                 project_id: c.project,
                 key: "welcome",
                 version: 1
               })

      assert {:error, %{code: :invalid_input}} =
               Ops.run("templates.update", c.admin, %{
                 project_id: c.project,
                 key: "welcome",
                 repo_paths: %{}
               })

      assert {:ok, _} =
               Ops.run("templates.archive", c.admin, %{project_id: c.project, key: "welcome"})

      assert {:ok, %{templates: []}} =
               Ops.run("templates.list", c.admin, %{project_id: c.project})

      assert {:ok, %{current_version: 0}} = create(c, %{key: "welcome"})
    end

    test "per-locale preview; unknown variables are preview errors; send_test only to the member",
         c do
      postmark!(c)

      locales = %{
        "default_locale" => "en",
        "locales" => %{
          "en" => %{"subject" => "Hi {{ vars.name }}", "html" => "<p>Hello {{ vars.name }}</p>"},
          "it" => %{"subject" => "Ciao {{ vars.name }}", "html" => "<p>Ciao {{ vars.name }}</p>"}
        }
      }

      {:ok, _} = create(c, %{key: "hello", content: locales})
      base = %{env_id: c.env, key: "hello", vars: %{"name" => "Ada"}}

      assert {:ok, %{locale: "en", subject: "Hi Ada", html: "<p>Hello Ada</p>", errors: []}} =
               Ops.run("templates.render_preview", c.admin, base)

      assert {:ok, %{locale: "it", subject: "Ciao Ada", text: "Ciao Ada"}} =
               Ops.run("templates.render_preview", c.admin, Map.put(base, :locale, "it-CH"))

      assert {:ok, %{subject: "Hi", errors: [%{message: m} | _]}} =
               Ops.run("templates.render_preview", c.admin, Map.delete(base, :vars))

      assert m =~ "name"

      # the editor's live preview of unsaved content
      assert {:ok, %{version: 0, subject: "Draft Ada"}} =
               Ops.run(
                 "templates.render_preview",
                 c.admin,
                 Map.put(
                   base,
                   :content,
                   content(%{"subject" => "Draft {{ vars.name }}", "html" => "x"})
                 )
               )

      assert {:ok, %{ok: true, to: "a@b.c"}} = Ops.run("templates.send_test", c.admin, base)
      assert [{"postmark", req}] = FakeESP.log(c.esp)
      body = Jason.decode!(req.body)
      assert body["To"] =~ "a@b.c" and body["Subject"] == "[Test] Hi Ada"

      key = %Ket.Actor{kind: :api_key, id: "key_x", org_id: c.org, key_kind: :sk}
      assert {:error, _} = Ops.run("templates.send_test", key, base)

      assert {:error, %{code: :template_invalid}} =
               Ops.run("templates.send_test", c.admin, Map.delete(base, :vars))
    end
  end

  describe "repo templates" do
    defp commit(c, branch, files) do
      Ops.run("git_commits.create", c.admin, %{
        project_id: c.project,
        branch: branch,
        message: "t",
        files: files
      })
    end

    test "resolved at each env's deployed commit, a version per blob set; invalid pushes are refused",
         c do
      paths = %{
        "default_locale" => "en",
        "locales" => %{
          "en" => %{"body" => "templates/welcome/en.html", "text" => "templates/welcome/en.txt"}
        }
      }

      assert {:ok, %{source: "repo", current_version: 0}} =
               create(c, %{key: "welcome", source: "repo", repo_paths: paths})

      txt = %{path: "templates/welcome/en.txt", content: "Hi {{ vars.name }}"}
      v1 = "---\nsubject: Welcome {{ vars.name }}\n---\n<p>Hi {{ vars.name }}</p>\n"

      assert {:ok, _} =
               commit(c, "env/prod", [%{path: "templates/welcome/en.html", content: v1}, txt])

      assert {:ok, _} =
               commit(c, "env/stg", [
                 %{
                   path: "templates/welcome/en.html",
                   content: String.replace(v1, "Hi", "Staging")
                 },
                 txt
               ])

      prev = fn env ->
        Ops.run("templates.render_preview", c.admin, %{
          env_id: env,
          key: "welcome",
          vars: %{"name" => "Ada"}
        })
      end

      assert {:ok,
              %{subject: "Welcome Ada", html: "<p>Hi Ada</p>\n", text: "Hi Ada", version: pv}} =
               prev.(c.env)

      assert {:ok, %{html: "<p>Staging Ada</p>\n", version: sv}} = prev.(c.staging)
      assert pv != sv

      # the same files again: no new version
      assert {:ok, _} = commit(c, "env/prod", [%{path: "other.txt", content: "x"}])
      assert {:ok, %{version: ^pv}} = prev.(c.env)

      # an invalid template refuses the push; prod keeps its commit
      assert {:error, %{message: msg}} =
               commit(c, "env/prod", [
                 %{path: "templates/welcome/en.html", content: "{{ secrets.x }}"}
               ])

      assert msg =~ "template invalid: templates/welcome/en.html"
      assert {:ok, %{version: ^pv}} = prev.(c.env)

      assert {:ok, %{versions: vs}} =
               Ops.run("templates.versions", c.admin, %{project_id: c.project, key: "welcome"})

      assert length(vs) == 2 and Enum.all?(vs, &String.starts_with?(&1.created_by, "git:"))

      # a branch renders on request
      {:ok, _} =
        commit(c, "feature", [
          %{
            path: "templates/welcome/en.html",
            content: "---\nsubject: \"F\"\n---\n<b>{{ vars.name }}</b>"
          },
          txt
        ])

      assert {:ok, %{html: "<b>Ada</b>", subject: "F"}} =
               Ops.run("templates.render_preview", c.admin, %{
                 env_id: c.env,
                 key: "welcome",
                 ref: "feature",
                 vars: %{"name" => "Ada"}
               })

      t = Repo.get_by!(Template, key: "welcome")

      assert {:ok, %{content: %{"source" => "repo", "commit" => _, "blobs" => blobs}}} =
               RepoSource.version(t, RepoSource.deployed(Ket.Tenancy.get_environment(c.env)))

      assert Map.has_key?(blobs, "templates/welcome/en.html")
    end
  end

  describe "the send pipeline" do
    test "renders the template with its category, rewrites links, adds List-Unsubscribe; clicks redirect",
         c do
      postmark!(c)

      {:ok, _} =
        Ops.run("messaging_settings.update", c.admin, %{
          env_id: c.env,
          postal_address: "1 Main St"
        })

      {:ok, _} =
        create(c, %{
          key: "promo",
          category: "marketing",
          vars_schema: %{"properties" => %{"code" => %{"type" => "string"}}},
          content:
            content(%{
              "subject" => "Code {{ vars.code }}",
              "html" =>
                ~s(<p>{{ user.props.first_name }}: <a href="https://shop.test/?c={{ vars.code }}">buy</a></p>) <>
                  ~s(<a href="{{ ket.unsubscribe_url }}">unsubscribe</a> {{ ket.postal_address }})
            })
        })

      profile = %{
        props: %{
          "$email" => "u@example.com",
          "$marketing_opt_out" => false,
          "first_name" => "Ada"
        }
      }

      send = %Send{
        env_id: c.env,
        user_id: c.user,
        channel: "email",
        template_key: "promo",
        profile: profile,
        vars: %{"code" => "X&1"}
      }

      assert {:ok, %{status: "queued", delivery_id: id}} = Send.deliver(send)
      d = Repo.get!(Delivery, id)
      assert d.category == "marketing" and d.template_version == 1
      assert d.message["subject"] == "Code X&1"
      assert d.message["headers"]["List-Unsubscribe-Post"] == "List-Unsubscribe=One-Click"
      assert d.message["html"] =~ "<p>Ada: <a href=\"https://ket.example.com/l/v1/c/"
      assert d.message["html"] =~ "1 Main St"
      assert d.message["text"] =~ "Ada: buy"

      [token] = Regex.run(~r{/l/v1/c/([^"]+)}, d.message["html"], capture: :all_but_first)

      assert {:ok, %{url: "https://shop.test/?c=X&1", delivery_id: ^id}} =
               Links.verify_click(token)

      Oban.drain_queue(queue: :messaging, with_scheduled: true)
      assert [{"postmark", req}] = FakeESP.log(c.esp)
      assert Jason.decode!(req.body)["HtmlBody"] =~ "/l/v1/c/"

      conn = KetWeb.MessageLinks.call(conn(:get, "/l/v1/c/" <> token), token)

      assert conn.status == 302 and
               Plug.Conn.get_resp_header(conn, "location") == ["https://shop.test/?c=X&1"]

      assert %{status: "clicked"} = Repo.get!(Delivery, id)
      assert KetWeb.MessageLinks.call(conn(:get, "/l/v1/c/x.y"), "x.y").status == 404

      # unknown variables render empty in production (counted), unlike previews
      t = Repo.get_by!(Template, key: "promo")
      {:ok, v} = Templates.version(t, 1)
      input = %{env_id: c.env, user_id: c.user, profile: profile, vars: %{}}

      assert {:ok, %{"subject" => "Code", "unknown_vars" => 2}} =
               Templates.render(t, v, input, hook_user: false)

      assert {:error, %{code: :template_invalid}} =
               Templates.render(t, v, input, hook_user: false, strict: true)

      # the template's channel must match; consent still applies; an unknown template is not_found
      assert {:error, %{code: :invalid_input}} = Send.deliver(%{send | channel: "slack"})
      # vars are checked against vars_schema
      assert {:error, %{code: :invalid_input, details: %{field: "vars"}}} =
               Send.deliver(%{send | vars: %{"code" => 5}})

      assert {:ok, %{status: "suppressed", reason: "consent"}} =
               Send.deliver(%{
                 send
                 | profile: %{props: %{"$marketing_opt_out" => true, "$email" => "u@example.com"}}
               })

      assert {:error, %{code: :not_found}} = Send.deliver(%{send | template_key: "nope"})
      assert "failed" in Deliveries.statuses()
    end
  end
end
