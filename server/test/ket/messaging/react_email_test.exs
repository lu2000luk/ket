defmodule Ket.Messaging.ReactEmailTest do
  # React email templates (roadmap #378, 19 §10, §15): a TSX body compiled on the server (esbuild, the fixture vendor
  # lock with react-email and @react-email/render stand-ins) and rendered on a sandbox workerd process. Static and
  # per-message renders give the same HTML for the fixture recipients; a static template renders per message as
  # plain Liquid (no sandbox call); a failing per-message render fails only that recipient; recipient text is never
  # parsed as Liquid; compile errors carry line and column; the editor's validate returns the HTML output per
  # locale; broadcasts with a per-message template are throttled to the pool. Needs esbuild and workerd (the dev
  # image has both); node-global runtime and app env: not async.
  use Ket.RepoCase, async: false

  @moduletag :esbuild
  @moduletag :workerd

  alias Ket.Messaging.{Broadcasts, Templates}
  alias Ket.Messaging.Templates.ReactEmail
  alias Ket.Ops
  alias Ket.Scripts.Runtime
  alias Ket.Test.{ConnectorsFixture, UiVendor}

  @schema %{
    "type" => "object",
    "properties" => %{"items" => %{"type" => "array"}, "team" => %{"type" => "string"}}
  }

  defp tsx(mode, extra \\ "") do
    """
    ---
    subject: Hi {{ user.props.firstName | default: "there" }}
    render: #{mode}
    ---
    import { Body, Button, Heading, Html, Text } from "react-email";
    import { Each, If, V, v } from "@ket/ui-kit/email";

    export default function Email(props: any) {
      #{extra}
      return (
        <Html>
          <Body>
            <Heading>Welcome, <V path="user.props.firstName" fallback="there" /></Heading>
            <If when="user.props.plan == 'pro'" else={<Text>Upgrade any time.</Text>}>
              <Text>Thanks for being Pro.</Text>
            </If>
            <Each of="vars.items" as="item">
              {(item: any) => <Text>{`Item ${item.name}`}</Text>}
            </Each>
            <Text>{`Team: ${props.vars.team}`}</Text>
            <Text>{`Name: ${props.user.props.firstName}`}</Text>
            <Button href={v("ket.preferences_url")}>Email preferences</Button>
          </Body>
        </Html>
      );
    }
    """
  end

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    root = Path.join(System.tmp_dir!(), "ket-rem-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.chmod!(root, 0o700)
    vendor = UiVendor.build!(root, email: true)
    boot = Application.get_env(:ket, :boot, [])
    uikit = Application.get_env(:ket, Ket.UiKit)

    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(boot, ui_vendor_dir: vendor, public_url: "https://ket.example.com")
    )

    Application.put_env(:ket, Ket.UiKit, compile: true, typecheck: :off)
    Application.put_env(:ket, Ket.Storage, root: Path.join(root, "objects"))
    # a cold isolate on a CPU-capped CI box: the limit itself is config, not what these tests time
    Application.put_env(:ket, ReactEmail, message_ms: 10_000)

    on_exit(fn ->
      Application.put_env(:ket, :boot, boot)
      Application.put_env(:ket, Ket.UiKit, uikit)
      Application.delete_env(:ket, Ket.Storage)
      Application.delete_env(:ket, ReactEmail)
      File.rm_rf(root)
    end)

    start_runtime!(root)
    Map.put(c, :user, Ket.ID.derive_user(c.env, :app_user, "u1"))
  end

  defp start_runtime!(root) do
    dir = Path.join(root, "rt")
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    me = self()
    id = make_ref()

    :telemetry.attach(
      id,
      [:ket, :scripts, :proc, :ready],
      fn _, _, _, _ -> send(me, :proc_ready) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)

    env =
      Map.merge(
        %{
          "KET_WORKERD_PROCS" => "1",
          "KET_SCRIPTS_SANDBOX_PROCS" => "1",
          "KET_WORKERD_MODE" => "nocgroup"
        },
        Map.take(System.get_env(), ["KET_WORKERD_BIN"])
      )

    {:ok, boot} = Ket.Config.from_env(env)
    start_supervised!({Runtime, Keyword.put(boot, :runtime_dir, dir)})
    for _ <- 1..2, do: assert_receive(:proc_ready, 10_000)
  end

  defp create!(c, key, locales, attrs \\ %{}) do
    {:ok, out} =
      Ops.run(
        "templates.create",
        c.admin,
        Map.merge(
          %{
            project_id: c.project,
            key: key,
            name: key,
            channel: "email",
            category: "transactional",
            vars_schema: @schema,
            content: %{"default_locale" => "en", "locales" => locales}
          },
          attrs
        )
      )

    {:ok, t} = Templates.get(c.project, out.id)
    {:ok, v} = Templates.version(t, t.current_version)
    {t, v}
  end

  defp input(c, props, vars) do
    %{env_id: c.env, user_id: c.user, profile: %{props: props}, vars: vars}
  end

  @recipients [
    {%{"firstName" => "Ada", "plan" => "pro"},
     %{"items" => [%{"name" => "A"}, %{"name" => "B"}], "team" => "Core"}},
    {%{"firstName" => "Grace", "plan" => "free"}, %{"items" => [], "team" => "Ops & Co"}}
  ]

  test "static and per-message renders give the same HTML; static renders as Liquid without the sandbox",
       c do
    {ts, vs} = create!(c, "welcome", %{"en" => %{"tsx" => tsx("static")}})
    {tp, vp} = create!(c, "welcome-pm", %{"en" => %{"tsx" => tsx("per_message")}})

    en = vs.compiled["locales"]["en"]
    assert %{"format" => "tsx", "render" => "static"} = en
    refute Map.has_key?(en, "bundle")
    assert en["subject"] == ~s(Hi {{ user.props.firstName | default: "there" }})
    assert en["html"] =~ ~s(<h1>Welcome, {{ user.props.firstName | default: "there" }}</h1>)
    assert en["html"] =~ "{% if user.props.plan == 'pro' %}<p>Thanks for being Pro.</p>{% else %}"
    assert en["html"] =~ "{% for item in vars.items %}<p>Item {{ item.name }}</p>{% endfor %}"
    assert en["html"] =~ ~s(href="{{ ket.preferences_url }}")
    assert en["text"] =~ "Welcome, {{ user.props.firstName"

    assert %{"render" => "per_message", "bundle" => %{"file" => file, "text" => true}} =
             vp.compiled["locales"]["en"]

    assert file =~ ~r/\A[0-9a-f]{64}\.js\z/

    me = self()
    ref = make_ref()

    :telemetry.attach(
      ref,
      [:ket, :scripts, :invoke, :start],
      fn _, _, meta, _ -> send(me, {:invoke, meta.version_key}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(ref) end)

    for {props, vars} <- @recipients do
      i = input(c, props, vars)
      assert {:ok, s} = Templates.render(ts, vs, i, hook_user: false)
      refute_received {:invoke, _}

      assert {:ok, p} = Templates.render(tp, vp, i, hook_user: false)
      assert_received {:invoke, "ket-email:" <> _}

      assert s["html"] == p["html"]
      assert s["text"] == p["text"]
      assert s["subject"] == p["subject"]
    end

    {:ok, ada} =
      Templates.render(ts, vs, input(c, elem(hd(@recipients), 0), elem(hd(@recipients), 1)),
        hook_user: false
      )

    assert ada["subject"] == "Hi Ada"
    assert ada["html"] =~ "<h1>Welcome, Ada</h1>"
    assert ada["html"] =~ "Thanks for being Pro."
    assert ada["html"] =~ "<p>Item A</p><p>Item B</p>"
    assert ada["html"] =~ "Name: Ada"

    {props, vars} = List.last(@recipients)
    {:ok, other} = Templates.render(tp, vp, input(c, props, vars), hook_user: false)
    assert other["subject"] == "Hi Grace"
    assert other["html"] =~ "Upgrade any time."
    assert other["html"] =~ "Team: Ops &amp; Co"
  end

  test "a failing per-message render fails only that recipient; recipient text is never Liquid",
       c do
    boom = ~s|if (props.vars.team === "boom") throw new Error("boom for this one");|
    {t, v} = create!(c, "fragile", %{"en" => %{"tsx" => tsx("per_message", boom)}})

    assert {:error, %{code: :template_invalid, message: msg}} =
             Templates.render(t, v, input(c, %{}, %{"items" => [], "team" => "boom"}),
               hook_user: false
             )

    assert msg =~ "boom for this one"

    # text that looks like Liquid or like a token of another render stays text
    sneaky = "{{ ket.preferences_url }} [[ket00:7b7b20757365722e6964207d7d]]"

    assert {:ok, ok} =
             Templates.render(
               t,
               v,
               input(c, %{"firstName" => sneaky}, %{"items" => [], "team" => "x"}),
               hook_user: false
             )

    assert ok["html"] =~ "Name: {{ ket.preferences_url }} [[ket00:7b7b20757365722e6964207d7d]]"
  end

  test "a per-message render without a running sandbox is unavailable (retryable), not a template error",
       c do
    {t, v} = create!(c, "cold", %{"en" => %{"tsx" => tsx("per_message")}})
    :ok = stop_supervised(Runtime)

    assert {:error, %{code: :unavailable}} =
             Templates.render(t, v, input(c, %{}, %{"items" => [], "team" => "x"}),
               hook_user: false
             )
  end

  test "compile errors point at the TSX line; validate returns the HTML output per locale", c do
    bad = String.replace(tsx("static"), ~s(from "react-email"), ~s(from "left-pad"))

    assert {:ok, %{valid: false, errors: [e | _]}} =
             Ops.run("templates.validate", c.admin, %{
               project_id: c.project,
               channel: "email",
               category: "transactional",
               vars_schema: @schema,
               content: %{"default_locale" => "en", "locales" => %{"en" => %{"tsx" => bad}}}
             })

    assert e.part == "tsx"
    assert e.message =~ "line 5"
    assert e.reason == "ui_import_not_allowed"

    de = String.replace(tsx("static"), "Welcome", "Willkommen")

    assert {:ok, %{valid: true, compiled: compiled}} =
             Ops.run("templates.validate", c.admin, %{
               project_id: c.project,
               channel: "email",
               category: "transactional",
               vars_schema: @schema,
               content: %{
                 "default_locale" => "en",
                 "locales" => %{"en" => %{"tsx" => tsx("static")}, "de" => %{"tsx" => de}}
               }
             })

    assert compiled["locales"]["de"]["html"] =~ "Willkommen"
    assert compiled["locales"]["en"]["html"] =~ "Welcome"

    # CAN-SPAM still applies to the compiled output of a marketing email
    assert {:ok, %{valid: false, errors: errors}} =
             Ops.run("templates.validate", c.admin, %{
               project_id: c.project,
               channel: "email",
               category: "marketing",
               vars_schema: @schema,
               content: %{
                 "default_locale" => "en",
                 "locales" => %{"en" => %{"tsx" => tsx("static")}}
               }
             })

    assert Enum.any?(errors, &(&1.reason == "can_spam"))

    # the preview renders per locale
    {t, _} =
      create!(c, "bilingual", %{"en" => %{"tsx" => tsx("static")}, "de" => %{"tsx" => de}})

    env = Ket.Tenancy.get_environment(c.env)
    assert {:ok, %{message: m}} = Templates.preview(t, env, %{locale: "de"})
    assert m["html"] =~ "Willkommen, there"
  end

  test "a broadcast with a per-message template is throttled to the sandbox pool", c do
    {tp, _} = create!(c, "pm", %{"en" => %{"tsx" => tsx("per_message")}})
    {ts, _} = create!(c, "st", %{"en" => %{"tsx" => tsx("static")}})

    graph = fn t ->
      %{"nodes" => %{"s" => %{"type" => "send", "template_id" => t.id, "template_version" => 1}}}
    end

    assert {rate, true} = Broadcasts.rate(c.env, graph.(tp))
    assert rate == ReactEmail.capacity()
    assert {fast, false} = Broadcasts.rate(c.env, graph.(ts))
    assert fast >= rate
    assert Broadcasts.eta_seconds(1_000, rate) == ceil(1_000 / rate)
  end

  test "tokens: only the render's nonce decodes; text segments go in as data" do
    hex = Base.encode16("{{ user.id }}", case: :lower)
    text = "<p>[[keta1:#{hex}]] and [[KETA1:#{String.upcase(hex)}]] but [[ketb2:#{hex}]]</p>"

    assert ReactEmail.liquid(text, "a1") ==
             "<p>{{ user.id }} and {{ user.id }} but [[ketb2:#{hex}]]</p>"

    assert {src, segs} = ReactEmail.segmented(text, "a1", "h")

    assert src ==
             "{{ ketseg.h0 | raw }}{{ user.id }}{{ ketseg.h1 | raw }}{{ user.id }}" <>
               "{{ ketseg.h2 | raw }}{{ ketseg.h3 | raw }}{{ ketseg.h4 | raw }}"

    assert segs == %{
             "h0" => "<p>",
             "h1" => " and ",
             "h2" => " but ",
             "h3" => "[[ketb2:#{hex}]]",
             "h4" => "</p>"
           }
  end
end
