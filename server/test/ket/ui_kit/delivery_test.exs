defmodule Ket.UiKit.DeliveryTest do
  # Lazy delivery of custom UIs (roadmap #375, 19 §7, §11, §13.6): descriptors of the deployed, bound items with
  # variants and locales resolved per user, include: ["ui"] on /f/v1/evaluate and /f/v1/bootstrap, the immutable
  # /u/v1/<pk>/<file> files (404 for a file the env does not use), the iframe host page and preview links. The
  # compiler runs against the fixture vendor lock and the stand-in Tailwind (no network). Not async: esbuild and
  # the Storage root are node-global.
  use Ket.RepoCase, async: false

  @moduletag :esbuild

  import Plug.Conn
  import Plug.Test

  alias Ket.Flags.Store
  alias Ket.{Keys, Ops}
  alias Ket.Test.{ConnectorsFixture, UiVendor}
  alias Ket.UiKit.{Delivery, Version}

  @banner_tsx """
  import type { ConsentUiProps } from "@ket/ui-kit";

  export default function Banner({ strings, actions }: ConsentUiProps) {
    return (
      <div class="shadow">
        <button onClick={() => actions.grantAll()}>{strings.ok}</button>
        <button onClick={() => actions.denyAll()}>{strings.deny}</button>
      </div>
    );
  }
  """

  setup do
    c = ConnectorsFixture.tenancy()
    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})

    root = Path.join(System.tmp_dir!(), "ket-uid-#{System.unique_integer([:positive])}")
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

    {:ok, pk, _} = Keys.issue(%{kind: :pk, org_id: c.org, env_id: c.env, name: "pk"})
    {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org, env_id: c.env, name: "sk"})
    Map.merge(c, %{pk: pk, sk: sk})
  end

  defp banner(platforms) do
    pl = if platforms, do: ~s("platforms": #{Jason.encode!(platforms)}, ), else: ""

    files = %{
      "ui.json" =>
        ~s({#{pl}"title": "Soft", "locales": {"default": "en", "rtl": ["ar"]}, "motion": {"enter": "fade"},
            "variants": {"bold": {"props": {"accent": "red"}}}}),
      "index.tsx" => @banner_tsx,
      "strings/en.json" => ~s({"ok": "OK", "deny": "No"}),
      "strings/de.json" => ~s({"ok": "Gut"}),
      "strings/ar.json" => ~s({"ok": "حسنا", "deny": "لا"}),
      "variants/calm/strings/en.json" => ~s({"ok": "Fine", "deny": "No thanks"})
    }

    for {p, b} <- files, do: %{path: "ui/consent_banner/soft/" <> p, content: b}
  end

  defp deploy!(c, platforms \\ nil) do
    {:ok, _} =
      Ops.run("git_commits.create", c.admin, %{
        project_id: c.project,
        branch: "env/prod",
        message: "t",
        files: banner(platforms)
      })

    {:ok, _} =
      Store.create(
        c.project,
        %{key: "banner-test", name: "B", value_type: "boolean"},
        %Ket.Actor{kind: :system}
      )

    {:ok, _} =
      Ops.run("ui_kit.bind", c.admin, %{
        env_id: c.env,
        slot: "consent_banner",
        item: "ui/consent_banner/soft",
        variants: %{flag: "banner-test", map: %{on: "calm", off: nil}}
      })

    [v] = Repo.all(Version)
    v
  end

  defp dispatch(conn), do: KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))

  defp get_file(key, file), do: conn(:get, "/u/v1/#{key}/#{file}") |> dispatch()

  describe "descriptors" do
    test "the deployed version of a bound slot: files with SRI, variants, locales", c do
      v = deploy!(c)
      b = v.output["build"]
      assert %{"calm" => calm} = b["variants"]
      assert Map.keys(b["strings"]) |> Enum.sort() == ["ar", "de", "en"]

      assert %{"consent_banner" => d} = Delivery.descriptors(c.env)

      assert %{
               "kind" => "consent_banner",
               "v" => vid,
               "rt" => "preact@11.2.0",
               "js" => entry,
               "sandbox" => "shadow",
               "prefetch" => "eager",
               "props" => "static",
               "modal" => false,
               "motion" => %{"enter" => "fade"},
               "locale" => "en",
               "dir" => "ltr",
               "str" => [str, "sha384-" <> _]
             } = d

      assert vid == v.id and entry == b["entry"]
      refute Map.has_key?(d, "variant")
      assert d["sri"]["js"] == b["integrity"][entry]
      # the static graph: the runtime chunks, then the entry, each with its SRI
      assert List.last(d["pre"]) == [entry, b["integrity"][entry]]
      assert Enum.all?(d["pre"], fn [_, s] -> String.starts_with?(s, "sha384-") end)
      assert length(d["pre"]) == length(b["runtime"]["files"]) + 1

      {:ok, en} = Delivery.file(c.project, str)
      assert Jason.decode!(en) == %{"ok" => "OK", "deny" => "No"}

      # the language of de-AT; missing keys come from the default locale
      de = Delivery.descriptors(c.env, locale: "de-AT")["consent_banner"]
      assert de["locale"] == "de"
      {:ok, bin} = Delivery.file(c.project, hd(de["str"]))
      assert Jason.decode!(bin) == %{"ok" => "Gut", "deny" => "No"}

      assert %{"locale" => "ar", "dir" => "rtl"} =
               Delivery.descriptors(c.env, locale: "ar")["consent_banner"]

      # the flag's variant through the binding's map: the overlay's own build and strings
      on = Delivery.descriptors(c.env, variant: fn "banner-test" -> "on" end)["consent_banner"]
      assert on["variant"] == "calm"
      {:ok, bin} = Delivery.file(c.project, hd(on["str"]))
      assert Jason.decode!(bin) == %{"ok" => "Fine", "deny" => "No thanks"}
      assert hd(on["str"]) == calm["strings"]["en"]["file"]

      off = Delivery.descriptors(c.env, variant: fn _ -> "off" end)["consent_banner"]
      refute Map.has_key?(off, "variant")

      # a props-only variant of ui.json carries its props as data
      d = Delivery.descriptor(Repo.get!(Ket.UiKit.Item, v.item_id), v, "bold", nil)
      assert %{"variant" => "bold", "data" => %{"accent" => "red"}} = d

      assert Delivery.variant_flags(c.env) == ["banner-test"]
      assert Delivery.descriptors(c.staging) == %{}
    end

    test "a shown kind's entry exports the kit runtime's mount; the runtime chunk is the real kit",
         c do
      v = deploy!(c)
      b = v.output["build"]
      {:ok, entry} = Delivery.file(c.project, b["entry"])
      assert entry =~ "__ket_mount"

      kit =
        Enum.find_value(b["runtime"]["files"], fn f ->
          {:ok, bin} = Delivery.file(c.project, f)
          if bin =~ "attachShadow", do: bin
        end)

      assert kit =~ "adoptedStyleSheets" and kit =~ "data-ket-action"
    end
  end

  describe "include: [\"ui\"] and /u/v1" do
    test "evaluate and bootstrap return descriptors; files are immutable and per env", c do
      v = deploy!(c)
      entry = v.output["build"]["entry"]

      conn =
        conn(
          :post,
          "/f/v1/evaluate",
          Jason.encode!(%{
            "context" => %{"user" => %{"anonymousId" => "a1"}, "locale" => "ar"},
            "keys" => [],
            "exposures" => "none",
            "include" => ["ui"]
          })
        )
        |> put_req_header("authorization", "Bearer " <> c.pk)
        |> dispatch()

      assert conn.status == 200, conn.resp_body
      body = Jason.decode!(conn.resp_body)
      assert %{"consent_banner" => %{"js" => ^entry, "dir" => "rtl"}} = body["ui"]
      assert Map.has_key?(body, "ui_look")

      # without include: no ui keys
      conn =
        conn(:post, "/f/v1/evaluate", Jason.encode!(%{"context" => %{}, "keys" => []}))
        |> put_req_header("authorization", "Bearer " <> c.pk)
        |> dispatch()

      refute Map.has_key?(Jason.decode!(conn.resp_body), "ui")

      conn =
        conn(:get, "/f/v1/bootstrap?include=ui&anonymous_id=a1&locale=de")
        |> put_req_header("authorization", "Bearer " <> c.pk)
        |> dispatch()

      assert %{"ui" => %{"consent_banner" => %{"locale" => "de"}}, "banner" => _} =
               Jason.decode!(conn.resp_body)

      conn = get_file(c.pk, entry)
      assert conn.status == 200
      assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
      assert get_resp_header(conn, "cross-origin-resource-policy") == ["cross-origin"]
      assert get_resp_header(conn, "access-control-allow-origin") == ["*"]
      assert [ct] = get_resp_header(conn, "content-type")
      assert ct =~ "text/javascript"
      assert {:ok, conn.resp_body} == Delivery.file(c.project, entry)

      for f <- v.output["build"]["runtime"]["files"], do: assert(get_file(c.pk, f).status == 200)

      # a file of no version the env uses, a bad name, a secret key in the URL
      assert get_file(c.pk, String.duplicate("a", 64) <> ".js").status == 404
      assert get_file(c.pk, "x.js").status == 404
      assert get_file(c.sk, entry).status == 401
      assert get_file("nope", entry).status == 401

      # the staging env deployed nothing
      {:ok, spk, _} = Keys.issue(%{kind: :pk, org_id: c.org, env_id: c.staging, name: "s"})
      assert get_file(spk, entry).status == 404

      conn = get_file(c.pk, "frame.html")
      assert conn.status == 200 and conn.resp_body =~ ~s(src="frame.js")
      assert get_file(c.pk, "frame.js").resp_body =~ "ket-ui:init"
    end
  end

  describe "cache" do
    test "descriptors and the file set come from the cache; a miss never reloads; writes invalidate",
         c do
      v = deploy!(c)
      entry = v.output["build"]["entry"]
      assert Delivery.served?(c.env, entry)
      assert %{"consent_banner" => _} = Delivery.descriptors(c.env)

      # rows changed behind the cache's back stay unseen until an invalidation
      rows = Repo.all(Ket.UiKit.EnvVersion)
      Repo.delete_all(Ket.UiKit.EnvVersion)
      assert Delivery.served?(c.env, entry)
      assert %{"consent_banner" => _} = Delivery.descriptors(c.env)
      assert Delivery.variant_flags(c.env) == ["banner-test"]

      :ok = Delivery.invalidate(c.env)
      refute Delivery.served?(c.env, entry)
      assert Delivery.descriptors(c.env) == %{}

      # an unknown name (and here the entry) is a miss in the cached set, not a reload
      Repo.insert_all(
        Ket.UiKit.EnvVersion,
        Enum.map(rows, &Map.take(&1, [:env_id, :item_id, :version_id, :commit_sha, :updated_at]))
      )

      refute Delivery.served?(c.env, String.duplicate("b", 64) <> ".js")
      refute Delivery.served?(c.env, entry)

      # unbind invalidates
      assert {:ok, _} = Ket.UiKit.unbind(c.env, "consent_banner")
      assert Delivery.served?(c.env, entry)
      assert Delivery.descriptors(c.env) == %{}
    end
  end

  defp ui_for(c, platform) do
    body = %{"context" => %{}, "keys" => [], "include" => ["ui"], "ui_platform" => platform}

    conn(:post, "/f/v1/evaluate", Jason.encode!(body))
    |> put_req_header("authorization", "Bearer " <> c.pk)
    |> dispatch()
  end

  defp boot_for(c, platform) do
    conn(:get, "/f/v1/bootstrap?include=ui&anonymous_id=a1&ui_platform=#{platform}")
    |> put_req_header("authorization", "Bearer " <> c.pk)
    |> dispatch()
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
    |> Map.fetch!("ui")
  end

  describe "ui_platform (19 §7.7)" do
    test "a web-only item is left out for android clients; a bad platform is refused", c do
      deploy!(c)
      assert %{"consent_banner" => _} = Jason.decode!(ui_for(c, "web").resp_body)["ui"]
      assert Jason.decode!(ui_for(c, "android").resp_body)["ui"] == %{}
      assert boot_for(c, "android") == %{}
      # an unknown bootstrap value is the web
      assert %{"consent_banner" => _} = boot_for(c, "ios")
      assert ui_for(c, "ios").status == 400
    end

    test "an item whose platforms include android is served to both", c do
      deploy!(c, ["web", "android"])
      assert %{"consent_banner" => d} = Jason.decode!(ui_for(c, "android").resp_body)["ui"]
      assert %{"consent_banner" => ^d} = Jason.decode!(ui_for(c, "web").resp_body)["ui"]
      assert %{"consent_banner" => _} = boot_for(c, "android")
      assert get_file(c.pk, d["js"]).status == 200
    end
  end

  describe "preview links" do
    test "create, show in place of the slot, list, revoke; the version's files are served", c do
      v = deploy!(c)
      link = &Ops.run("ui_kit.preview_link", c.admin, Map.merge(%{env_id: c.env}, &1))

      assert {:ok, %{id: "uip_" <> _ = id, version_id: vid, param: param, bookmarklet: bm}} =
               link.(%{item: "ui/consent_banner/soft", variant: "calm"})

      assert vid == v.id and param == "ket_ui_preview=" <> id
      assert bm =~ "javascript:" and bm =~ id

      assert %{"consent_banner" => %{"preview" => true, "variant" => "calm"}} =
               Delivery.descriptors(c.env, preview: id)

      # a token of another env, or a bad one, shows the env's own UI
      refute Delivery.descriptors(c.staging, preview: id)["consent_banner"]
      refute Delivery.descriptors(c.env, preview: "uip_x")["consent_banner"]["preview"]

      assert {:ok, %{links: [%{id: ^id, item_path: "ui/consent_banner/soft"}]}} =
               Ops.run("ui_kit.preview_links", c.admin, %{env_id: c.env})

      assert {:error, %{code: :invalid_input}} =
               link.(%{item: "ui/consent_banner/soft", variant: "nope"})

      assert {:error, %{code: :invalid_input}} =
               link.(%{item: "ui/consent_banner/soft", ttl_minutes: 5000})

      assert {:error, %{code: :not_found}} = link.(%{item: "ui/survey/none"})

      # the staging env serves a preview link's version
      {:ok, spk, _} = Keys.issue(%{kind: :pk, org_id: c.org, env_id: c.staging, name: "s"})
      entry = v.output["build"]["entry"]
      assert get_file(spk, entry).status == 404

      assert {:ok, %{id: sid}} =
               Ops.run("ui_kit.preview_link", c.admin, %{
                 env_id: c.staging,
                 item: "ui/consent_banner/soft"
               })

      assert get_file(spk, entry).status == 200

      assert {:ok, %{id: ^id}} =
               Ops.run("ui_kit.revoke_preview_link", c.admin, %{env_id: c.env, id: id})

      refute Delivery.descriptors(c.env, preview: id)["consent_banner"]["preview"]
      assert {:ok, %{links: []}} = Ops.run("ui_kit.preview_links", c.admin, %{env_id: c.env})

      assert {:error, %{code: :not_found}} =
               Ops.run("ui_kit.revoke_preview_link", c.admin, %{env_id: c.env, id: id})

      assert {:ok, _} =
               Ops.run("ui_kit.revoke_preview_link", c.admin, %{env_id: c.staging, id: sid})
    end
  end
end
