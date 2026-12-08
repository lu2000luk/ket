defmodule Ket.AdSpend.TemplatesTest do
  # The script source pack catalog (22 §9.7, #543): the six templates and their headers, the repo copy's status
  # (missing, current, edited) through `ad_spend_sources.templates`, the named secrets set per env, and
  # `ad_spend_sources.create` with `template`. The scripts themselves run in template_scripts_test.exs.
  use Ket.RepoCase, async: false

  alias Ket.AdSpend.Templates
  alias Ket.Git.{Object, Store}
  alias Ket.GitFixture, as: G
  alias Ket.{Ops, Secrets}
  alias Ket.Scripts.{GitDeploy, Schedules}
  alias Ket.Test.ConnectorsFixture

  setup do
    ConnectorsFixture.tenancy()
  end

  test "six templates, each self-contained, with headers that match what the script uses" do
    assert Templates.ids() ==
             ~w(tiktok_ads microsoft_ads reddit_ads snapchat_ads pinterest_ads x_ads)

    for t <- Templates.list() do
      refute t.content =~ "/*@common*/"
      assert t.content =~ ~s|const SOURCE = "#{t.id}";|
      assert t.content =~ ~s|capabilities({ adSpend: "write" });|
      assert t.content =~ "async function sync("
      assert t.path == "scripts/#{t.script}/index.ts"
      assert t.job == "adSpend"
      assert {:ok, _} = Schedules.parse(t.cron)
      assert t.version >= 1 and is_binary(t.title) and is_binary(t.api)
      assert t.sha == Templates.sha(t.content)

      # every secret the script reads is in the header, and every header secret is read
      read = for [_, n] <- Regex.scan(~r/secrets\.get\("([A-Z0-9_]+)"\)/, t.content), do: n
      named = for [_, n] <- Regex.scan(~r/"([A-Z][A-Z0-9_]+)"/, t.content), n in t.secrets, do: n
      assert read -- t.secrets == [], "#{t.id} reads secrets missing from its header"
      assert Enum.sort(Enum.uniq(named)) == Enum.sort(t.secrets), "#{t.id}: unused header secrets"

      used =
        for [_, k] <- Regex.scan(~r/setting\(ctx, "([A-Z0-9_]+)"/, t.content), uniq: true, do: k

      assert used -- t.config == [], "#{t.id} reads config vars missing from its header"
    end
  end

  test "status: missing, current, update_available (an older shipped version), edited" do
    {:ok, t} = Templates.get("tiktok_ads")
    assert Templates.status(t, nil) == "missing"
    assert Templates.status(t, t.content) == "current"
    assert Templates.status(t, t.content <> "// mine\n") == "edited"

    # an older shipped version, byte for byte, may be replaced
    old = "// tiktok_ads v0\n"
    Application.put_env(:ket, Templates, history: %{"tiktok_ads" => [Templates.sha(old)]})
    on_exit(fn -> Application.delete_env(:ket, Templates) end)
    assert Templates.status(t, old) == "update_available"
    assert {:error, %{code: :invalid_input}} = Templates.get("nope")
  end

  test "ad_spend_sources.templates compares the repo copy and lists the secrets set in the env",
       c do
    in_env = fn -> Ops.run("ad_spend_sources.templates", c.admin, %{env_id: c.env}) end
    assert {:ok, %{ref: "env/prod", templates: list}} = in_env.()
    assert length(list) == 6
    assert Enum.all?(list, &(&1.status == "missing" and &1.content == nil))

    {:ok, _} =
      Secrets.create(
        %{org_id: c.org, project_id: c.project},
        %{name: "TIKTOK_ADS_ACCESS_TOKEN", values: %{c.env => "tt"}},
        "test"
      )

    # set in staging only: not set in this env
    {:ok, _} =
      Secrets.create(
        %{org_id: c.org, project_id: c.project},
        %{name: "TIKTOK_ADS_ADVERTISER_IDS", values: %{c.staging => "1"}},
        "test"
      )

    {:ok, t} = Templates.get("tiktok_ads")
    current = c |> commit("tpl-current", t.path, t.content) |> Object.hex()
    commit(c, "tpl-edited", t.path, t.content <> "// mine\n")

    one = fn ref ->
      {:ok, %{templates: [v]}} =
        Ops.run("ad_spend_sources.templates", c.admin, %{
          env_id: c.env,
          id: "tiktok_ads",
          ref: ref,
          content: true
        })

      v
    end

    v = one.("tpl-current")
    assert %{status: "current", repo_content: nil, source_id: nil} = v
    assert v.content == t.content and v.repo_sha == t.sha

    assert v.secrets == [
             %{name: "TIKTOK_ADS_ACCESS_TOKEN", set: true},
             %{name: "TIKTOK_ADS_ADVERTISER_IDS", set: false}
           ]

    # the commit compared with, for git_commits.create `parent` (409 when the branch moved)
    assert {:ok, %{commit: ^current}} =
             Ops.run("ad_spend_sources.templates", c.admin, %{env_id: c.env, ref: "tpl-current"})

    assert {:ok, %{commit: nil}} =
             Ops.run("ad_spend_sources.templates", c.admin, %{
               env_id: c.env,
               ref: "no-such-branch"
             })

    assert %{status: "edited", repo_content: mine} = one.("tpl-edited")
    assert mine == t.content <> "// mine\n"
    assert %{status: "missing"} = one.("no-such-branch")

    # a source made from the template: kind, name, platform, script and job come from it
    assert {:ok, s} =
             Ops.run("ad_spend_sources.create", c.admin, %{env_id: c.env, template: "tiktok_ads"})

    assert %{
             name: "tiktok_ads",
             kind: "script",
             platform: "tiktok_ads",
             script: "ad-spend-tiktok",
             job: "adSpend",
             template: "tiktok_ads"
           } = s

    assert one.("tpl-current").source_id == s.id

    assert {:error, %{code: :invalid_input}} =
             Ops.run("ad_spend_sources.create", c.admin, %{
               env_id: c.env,
               template: "x_ads",
               kind: "upload"
             })

    # the script writes to SOURCE = "<template id>": another name would never get rows
    assert {:error, %{code: :invalid_input}} =
             Ops.run("ad_spend_sources.create", c.admin, %{
               env_id: c.env,
               template: "x_ads",
               name: "X EU"
             })

    # template cannot be set on a plain source or changed later
    assert {:ok, %{template: nil}} =
             Ops.run("ad_spend_sources.create", c.admin, %{
               env_id: c.env,
               name: "plain",
               kind: "script",
               script: "spend",
               job: "j"
             })

    assert {:ok, %{template: "tiktok_ads"}} =
             Ops.run("ad_spend_sources.update", c.admin, %{
               env_id: c.env,
               id: s.id,
               schedule_hours: 12
             })
  end

  # a commit with one file on branch `name`, written straight to the store (no build)
  defp commit(c, name, path, content) do
    [dir, slug, file] = String.split(path, "/")
    blob = G.blob(content)
    inner = G.tree([{"100644", file, G.sha(blob)}])
    mid = G.tree([{"40000", slug, G.sha(inner)}])
    root = G.tree([{"40000", dir, G.sha(mid)}])
    cm = G.commit(G.sha(root), [], "template\n")
    {:ok, _} = Store.write(c.project, [blob, inner, mid, root, cm])
    repo = GitDeploy.repo(c.project)
    :ok = Store.cas(repo, "refs/heads/" <> name, nil, G.sha(cm), "test")
    G.sha(cm)
  end
end
