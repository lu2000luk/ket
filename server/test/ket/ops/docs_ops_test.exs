defmodule Ket.Ops.DocsOpsTest do
  # 30 §14.5 (#611): the docs Ops through Ket.Ops.run (permissions, audit, shapes) and MCP (docs profile, public
  # docs). Node-global app env and the docs store: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, MCP, Ops, Tenancy}
  alias Ket.Agent.Tools
  alias Ket.Audit.Entry
  alias Ket.Docs.{Bundle, Bundles, Remote, Store}
  alias Ket.DocsFixture, as: Fx
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    boot = Application.get_env(:ket, :boot, [])
    docs = Application.get_env(:ket, Ket.Docs)
    storage = Application.get_env(:ket, Ket.Storage)

    File.mkdir_p!(Path.join(tmp, "bundled/guides"))
    File.write!(Path.join(tmp, "bundled/README.md"), "# Bundled\n")
    File.write!(Path.join(tmp, "bundled/guides/README.md"), "# Guides\n\nHow-tos.\n")
    File.write!(Path.join(tmp, "bundled/guides/one.md"), "# One\n\nThe first guide.\n")

    Application.put_env(:ket, Ket.Docs,
      root: Path.join(tmp, "bundled"),
      data_dir: Path.join(tmp, "data"),
      allow_hosts: ["127.0.0.1"]
    )

    Application.put_env(:ket, Ket.Storage, root: Path.join(tmp, "objects"))
    {:ok, _} = Store.swap(nil)
    Remote.reset()

    start_supervised!(
      {Oban, Keyword.put(Ket.Jobs.options(false, Ket.Application.jobs()), :testing, :manual)}
    )

    on_exit(fn ->
      Store.swap(nil)
      Remote.reset()
      Application.put_env(:ket, :boot, boot)
      restore(Ket.Docs, docs)
      restore(Ket.Storage, storage)
      Application.delete_env(:ket, Fx.BundleServer)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})

    member = fn email, role ->
      m = Repo.insert!(%Member{email: email})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: role})
      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    %{org: org.id, owner: member.("o@b.c", "owner"), plain: member.("p@b.c", "member")}
  end

  defp restore(key, nil), do: Application.delete_env(:ket, key)
  defp restore(key, v), do: Application.put_env(:ket, key, v)

  test "docs reads: sections, source and version on every answer", c do
    assert {:ok,
            %{
              path: "guides",
              sections: [%{path: "guides/one.md", title: "One"}],
              source: "local",
              version: v
            }} =
             Ops.run("docs.sections", c.plain, %{"org_id" => c.org, "path" => "guides"})

    assert v == Bundles.line()

    assert {:ok, %{source: "local", markdown: "# One" <> _}} =
             Ops.run("docs.read", c.plain, %{"org_id" => c.org, "path" => "guides/one.md"})

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("docs.search", c.plain, %{
               "org_id" => c.org,
               "query" => "x",
               "source" => "web"
             })

    assert {:error, %Ket.Error{code: :not_found}} =
             Ops.run("docs.sections", c.plain, %{"org_id" => c.org, "path" => "nope"})
  end

  test "the admin Ops need instance admin", c do
    for {op, input} <- [
          {"docs.mcp_test", %{"url" => "public"}},
          {"docs.refresh", %{}},
          {"docs.bundles_list", %{}},
          {"docs.activate", %{"bundle_id" => "bundled"}},
          {"docs.bundles_delete", %{"bundle_id" => "dcb_01h455vb4pex5vsknk084sn02q"}}
        ] do
      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run(op, c.plain, Map.put(input, "org_id", c.org)),
             op
    end

    assert {:ok, %{local: %{source: "bundled", files: 3}}} =
             Ops.run("docs.status", c.plain, %{"org_id" => c.org})
  end

  test "docs.status shows configured URLs without credentials or query", c do
    Application.put_env(
      :ket,
      :boot,
      Keyword.merge(Application.get_env(:ket, :boot, []),
        docs_mcp: "https://user:tok@docs.internal/mcp?key=s3",
        docs_public_url: "https://u:p@docs.example.com/?t=1",
        docs_bundle_url: "https://a:b@cdn.example.com/bundles"
      )
    )

    assert {:ok, %{remote: remote, site: site, auto_refresh: auto}} =
             Ops.run("docs.status", c.plain, %{"org_id" => c.org})

    assert remote.setting == "https://docs.internal/mcp"
    assert remote.url == "https://docs.internal/mcp"
    assert site.public_url == "https://docs.example.com/"
    assert site.url == "https://docs.example.com/"
    assert auto.source_url == "https://cdn.example.com/bundles"
  end

  test "refresh, list, activate and delete through the Ops, audited", c do
    {_srv, base} = Fx.serve(Fx.BundleServer)
    gz = Fx.tar_gz(Fx.good_entries())

    Application.put_env(:ket, Fx.BundleServer,
      files: %{
        "/b/index.json" => Jason.encode!([Fx.entry(gz, Bundles.line())]),
        "/b/ket-docs-#{Bundles.line()}.tar.gz" => gz
      }
    )

    assert {:ok, %{bundle: %{id: id, status: "downloading"}, skipped: false}} =
             Ops.run("docs.refresh", c.owner, %{
               "org_id" => c.org,
               "source_url" => base <> "/b",
               "activate" => false
             })

    assert [%Oban.Job{args: %{"bundle_id" => ^id, "activate" => false}}] =
             Repo.all(from(j in Oban.Job, where: j.worker == "Ket.Docs.Jobs.Refresh"))

    {:ok, %Bundle{status: :ready}} = Bundles.run(id, false, nil)

    assert {:ok, %{bundles: [%{id: ^id, status: "ready", file_count: 4}], next: nil}} =
             Ops.run("docs.bundles_list", c.owner, %{"org_id" => c.org})

    assert {:ok, %{active: %{id: ^id, status: "active"}, previous: "bundled"}} =
             Ops.run("docs.activate", c.owner, %{"org_id" => c.org, "bundle_id" => id})

    assert {:ok, %{local: %{source: "bundle", bundle_id: ^id, files: 4}}} =
             Ops.run("docs.status", c.owner, %{"org_id" => c.org})

    assert {:error, %Ket.Error{code: :conflict}} =
             Ops.run("docs.bundles_delete", c.owner, %{"org_id" => c.org, "bundle_id" => id})

    assert {:ok, %{active: nil, previous: ^id}} =
             Ops.run("docs.activate", c.owner, %{"org_id" => c.org, "bundle_id" => "bundled"})

    assert {:ok, %{id: ^id}} =
             Ops.run("docs.bundles_delete", c.owner, %{"org_id" => c.org, "bundle_id" => id})

    ops = Repo.all(from(e in Entry, select: e.op))
    assert "docs.refresh" in ops and "docs.activate" in ops and "docs.bundles_delete" in ops
  end

  test "mcp_test resolves the setting forms", c do
    Application.put_env(:ket, Fx.McpServer, mode: :ok)
    {_srv, base} = Fx.serve(Fx.McpServer)

    assert {:ok, %{ok: true, server: "ket-docs", url: url}} =
             Ops.run("docs.mcp_test", c.owner, %{"org_id" => c.org, "url" => base <> "/mcp"})

    assert url == base <> "/mcp"

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("docs.mcp_test", c.owner, %{"org_id" => c.org, "url" => "instance"})

    assert {:error, %Ket.Error{code: :invalid_input}} =
             Ops.run("docs.mcp_test", c.owner, %{"org_id" => c.org})

    Application.delete_env(:ket, Fx.McpServer)
  end

  test "public docs (no actor) list and call only the docs reads" do
    ctx = %{actor: nil, era: :modern, version: "2026-07-28", profile: :docs}

    req = fn method, params ->
      %{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params}
    end

    assert {:reply, %{"result" => %{"tools" => tools}}} = MCP.handle(req.("tools/list", %{}), ctx)

    assert Enum.map(tools, & &1["name"]) |> Enum.sort() ==
             ~w(docs_read docs_script_api docs_search docs_sections)

    assert {:reply, %{"error" => %{"code" => -32_602}}} =
             MCP.handle(
               req.("tools/call", %{
                 "name" => "docs_activate",
                 "arguments" => %{"bundle_id" => "bundled"}
               }),
               ctx
             )

    assert {:reply,
            %{"result" => %{"structuredContent" => %{"source" => "local", "sections" => [_]}}}} =
             MCP.handle(req.("tools/call", %{"name" => "docs_sections", "arguments" => %{}}), ctx)
  end

  test "the agent offers the four docs reads, not the admin Ops", c do
    {tools, _} = Tools.definitions(:propose, c.owner)
    names = for t <- tools, do: t["function"]["name"]
    assert ~w(docs_read docs_script_api docs_search docs_sections) -- names == []
    refute Enum.any?(~w(docs_refresh docs_activate docs_status docs_mcp_test), &(&1 in names))
    # the docs tools' share of the tool budget, at 4 bytes per token
    docs = Enum.filter(tools, &String.starts_with?(&1["function"]["name"], "docs_"))
    assert div(byte_size(Jason.encode!(docs)), 4) <= 1_500
  end
end
