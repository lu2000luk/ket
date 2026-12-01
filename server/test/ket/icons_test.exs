defmodule Ket.IconsTest do
  # Entity icons (owner item 3n): the icon type, the SVG allowlist, uploads served by KetWeb.Icons and the `icon` of
  # every entity's update Op. The storage root is app env: not async.
  use Ket.RepoCase, async: false

  import Plug.Test

  alias Ket.{Actor, Error, Ops, Tenancy}
  alias Ket.Icons.Svg
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Types.Icon
  alias KetWeb.PathDispatch

  @png <<0x89, "PNG\r\n", 0x1A, "\n", 0, 0, 0, 13, "IHDR", 1::32, 1::32, 8, 6, 0, 0, 0>>

  setup do
    prev = Application.get_env(:ket, Ket.Storage)
    root = Path.join(System.tmp_dir!(), "ket-icons-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:ket, Ket.Storage, root: root)

    on_exit(fn ->
      File.rm_rf(root)

      if prev,
        do: Application.put_env(:ket, Ket.Storage, prev),
        else: Application.delete_env(:ket, Ket.Storage)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: p.id, slug: "stg", name: "S", kind: :staging})

    mem = Repo.insert!(%Member{email: "a#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: mem.id, role: "admin"})
    %{p: p, env: env.id, actor: %Actor{kind: :member, id: mem.id, org_id: org.id}}
  end

  defp op(c, name, params), do: Ops.run(name, c.actor, params)

  describe "Ket.Types.Icon" do
    test "emoji: one emoji grapheme, ZWJ sequences, skin tones, flags and keycaps" do
      for e <- ["🚀", "👍🏽", "🏳️‍🌈", "👩🏻‍💻", "🇮🇹", "1️⃣"],
          do:
            assert(
              {:ok, %{"type" => "emoji", "value" => ^e}} = Icon.cast(%{type: "emoji", value: e})
            )

      for bad <- ["a", "ab", "🚀🚀", "", String.duplicate("é", 40)],
          do: assert({:error, _} = Icon.cast(%{type: "emoji", value: bad}))
    end

    test "icon: a Lucide name and an optional theme color; image: a content address" do
      assert {:ok, %{"type" => "icon", "value" => "chart-line", "color" => "chart-3"}} =
               Icon.cast(%{"type" => "icon", "value" => "chart-line", "color" => "chart-3"})

      assert {:ok, i} = Icon.cast(%{"type" => "icon", "value" => "rocket", "color" => nil})
      refute Map.has_key?(i, "color")
      assert {:error, _} = Icon.cast(%{type: "icon", value: "Rocket"})
      assert {:error, _} = Icon.cast(%{type: "icon", value: "rocket", color: "#ff0000"})
      sha = String.duplicate("ab", 32)
      assert {:ok, _} = Icon.cast(%{type: "image", value: "#{sha}.webp"})
      assert {:error, _} = Icon.cast(%{type: "image", value: "../#{sha}.png"})
      assert {:error, _} = Icon.cast(%{type: "sticker", value: "x"})
      assert {:error, _} = Icon.cast("🚀")
    end
  end

  describe "Ket.Icons.Svg" do
    test "keeps shapes and drops scripts, handlers, external references and foreign content" do
      svg = """
      <?xml version="1.0"?>
      <!-- exported -->
      <svg viewBox="0 0 24 24" onload="alert(1)" width="24">
        <script>alert(1)</script>
        <defs><linearGradient id="g"><stop offset="0" stop-color="#f00"/></linearGradient></defs>
        <path d="M0 0h24v24H0z" fill="url(#g)" onclick="x()"/>
        <rect width="4" height="4" fill="url(https://evil.test/x)" style="fill:url('http://e')"/>
        <rect width="2" height="2" style="fill:u&#114;l(//evil.test/x)"/>
        <use href="#g"/><use xlink:href="https://evil.test/s.svg#x"/>
        <foreignObject><div xmlns="http://www.w3.org/1999/xhtml">hi<script>x</script></div></foreignObject>
        <a href="javascript:alert(1)"><circle r="2"/></a>
        <title>Logo &amp; mark</title>
      </svg>
      """

      assert {:ok, out} = Svg.sanitize(svg)
      assert out =~ ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" width="24">)
      assert out =~ ~s|<path d="M0 0h24v24H0z" fill="url(#g)"/>|
      assert out =~ ~s(<rect width="4" height="4"/>)
      assert out =~ ~s(<rect width="2" height="2"/>)
      assert out =~ ~s(<use href="#g"/><use/>)
      assert out =~ "<title>Logo &amp; mark</title>"

      for gone <- ~w(script onload onclick foreignObject evil javascript circle <?xml <!--),
          do: refute(out =~ gone)
    end

    test "refuses DOCTYPEs and entities, broken markup and non-SVG input" do
      assert {:error, "an SVG with a DOCTYPE, entities or CDATA is refused"} =
               Svg.sanitize(~s(<!DOCTYPE svg [<!ENTITY x "y">]><svg>&x;</svg>))

      assert {:error, "the SVG does not parse"} = Svg.sanitize("<svg><g></svg>")
      assert {:error, :not_svg} = Svg.sanitize("hello")
      assert {:error, :not_svg} = Svg.sanitize("<g><svg></svg></g>")
      assert {:error, :not_svg} = Svg.sanitize(<<0xFF, 0xFE, "<svg>">>)
    end
  end

  describe "update Ops" do
    test "dashboards and insights: set an emoji, upload an image served by /api/v1/icons, null removes",
         c do
      {:ok, %{id: id, icon: nil}} = op(c, "dashboards.create", %{project_id: c.p.id, name: "D"})

      assert {:ok, %{icon: %{"type" => "emoji", "value" => "📈"}}} =
               op(c, "dashboards.update", %{
                 project_id: c.p.id,
                 id: id,
                 icon: %{type: "emoji", value: "📈"}
               })

      assert {:ok, %{icon: %{"value" => "📈"}, name: "D"}} =
               op(c, "dashboards.get", %{project_id: c.p.id, id: id})

      assert {:ok, %{icon: %{"type" => "image", "value" => file}}} =
               op(c, "dashboards.update", %{
                 project_id: c.p.id,
                 id: id,
                 icon: %{type: "image", data: Base.encode64(@png)}
               })

      assert file =~ ~r/\A[0-9a-f]{64}\.png\z/
      conn = :get |> conn("/api/v1/icons/#{file}") |> PathDispatch.call(PathDispatch.init([]))
      assert conn.status == 200
      assert conn.resp_body == @png
      assert ["image/png"] = Plug.Conn.get_resp_header(conn, "content-type")
      assert [cache] = Plug.Conn.get_resp_header(conn, "cache-control")
      assert cache =~ "immutable"

      missing = String.duplicate("0", 64) <> ".png"
      conn = :get |> conn("/api/v1/icons/#{missing}") |> PathDispatch.call(PathDispatch.init([]))
      assert conn.status == 404
      conn = :get |> conn("/api/v1/icons/..%2Fx.png") |> PathDispatch.call(PathDispatch.init([]))
      assert conn.status == 404

      # an uploaded image can be reused by its value in the same project
      {:ok, %{id: ins}} =
        op(c, "insights.create", %{
          project_id: c.p.id,
          name: "I",
          query: %{kind: "sql", query: "SELECT 1"},
          icon: %{type: "image", value: file}
        })

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "insights.update", %{
                 project_id: c.p.id,
                 id: ins,
                 icon: %{type: "image", value: missing}
               })

      assert {:ok, %{icon: %{"type" => "icon", "value" => "rocket", "color" => "brand"}}} =
               op(c, "insights.update", %{
                 project_id: c.p.id,
                 id: ins,
                 icon: %{type: "icon", value: "rocket", color: "brand"}
               })

      assert {:ok, %{icon: nil, name: "D"}} =
               op(c, "dashboards.update", %{project_id: c.p.id, id: id, icon: nil})
    end

    test "uploads: SVGs are sanitized, other files and oversized ones refused", c do
      {:ok, %{id: id}} = op(c, "dashboards.create", %{project_id: c.p.id, name: "D"})

      up = fn data ->
        op(c, "dashboards.update", %{
          project_id: c.p.id,
          id: id,
          icon: %{type: "image", data: data}
        })
      end

      assert {:ok, %{icon: %{"value" => file}}} =
               up.(
                 Base.encode64(
                   ~s(<svg viewBox="0 0 1 1"><script>x</script><path d="M0 0"/></svg>)
                 )
               )

      assert String.ends_with?(file, ".svg")
      conn = :get |> conn("/api/v1/icons/#{file}") |> PathDispatch.call(PathDispatch.init([]))

      assert conn.resp_body ==
               ~s(<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1 1"><path d="M0 0"/></svg>)

      assert [csp] = Plug.Conn.get_resp_header(conn, "content-security-policy")
      assert csp =~ "sandbox"

      assert {:error, %Error{code: :invalid_input}} = up.(Base.encode64("GIF89a....."))
      assert {:error, %Error{code: :invalid_input}} = up.("not base64!")

      assert {:error, %Error{code: :payload_too_large}} =
               up.(Base.encode64(@png <> :binary.copy("x", Ket.Icons.max_bytes())))
    end

    test "flags: an icon alone is display only (no new version); events: the definition takes it",
         c do
      {:ok, _} =
        op(c, "flags.create", %{project_id: c.p.id, key: "f", name: "F", value_type: "boolean"})

      {:ok, %{version: v}} = op(c, "flags.get", %{env_id: c.env, key: "f"})

      assert {:ok, %{icon: %{"value" => "🚩"}, name: "F"}} =
               op(c, "flags.update_definition", %{
                 project_id: c.p.id,
                 key: "f",
                 icon: %{type: "emoji", value: "🚩"}
               })

      assert {:ok, %{version: ^v, icon: %{"value" => "🚩"}}} =
               op(c, "flags.get", %{env_id: c.env, key: "f"})

      assert {:ok, %{flags: [%{icon: %{"value" => "🚩"}}]}} = op(c, "flags.list", %{env_id: c.env})

      assert {:ok, %{name: "G", icon: nil}} =
               op(c, "flags.update_definition", %{
                 project_id: c.p.id,
                 key: "f",
                 name: "G",
                 icon: nil
               })

      assert {:ok, %{definition: %{icon: %{"type" => "icon", "value" => "mouse-pointer-click"}}}} =
               op(c, "events.update_definition", %{
                 project_id: c.p.id,
                 name: "click",
                 icon: %{type: "icon", value: "mouse-pointer-click"}
               })

      assert {:ok, %{definitions: [%{name: "click", icon: %{"value" => "mouse-pointer-click"}}]}} =
               op(c, "events.list_definitions", %{project_id: c.p.id, search: "click"})

      assert {:error, %Error{code: :invalid_input}} =
               op(c, "events.update_definition", %{
                 project_id: c.p.id,
                 name: "click",
                 icon: %{type: "emoji", value: "no"}
               })
    end

    test "experiments: the icon is set in any status", c do
      {:ok, _} =
        op(c, "flags.create", %{project_id: c.p.id, key: "f", name: "F", value_type: "boolean"})

      {:ok, _} =
        op(c, "flags.update", %{
          env_id: c.env,
          key: "f",
          rules: [%{expr: "true", split: [["off", 50_000], ["on", 50_000]]}]
        })

      {:ok, _} =
        op(c, "metrics.create", %{
          project_id: c.p.id,
          key: "purchase",
          name: "Purchase",
          kind: "conversion",
          definition: %{event: "purchase"}
        })

      {:ok, %{id: id}} =
        op(c, "experiments.create", %{
          env_id: c.env,
          key: "exp",
          name: "Exp",
          flag: "f",
          rule_id: "r1",
          primary_metric: "purchase"
        })

      {:ok, _} = Ket.Experiments.archive(c.env, id)

      assert {:ok, %{icon: %{"value" => "🧪"}, status: :archived}} =
               op(c, "experiments.update", %{
                 env_id: c.env,
                 id: id,
                 icon: %{type: "emoji", value: "🧪"}
               })

      assert {:ok, %{experiments: [%{icon: %{"value" => "🧪"}}]}} =
               op(c, "experiments.list", %{env_id: c.env})
    end
  end
end
