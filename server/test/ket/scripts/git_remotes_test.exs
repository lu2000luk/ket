defmodule Ket.Scripts.GitRemotesTest do
  # Linked remotes (03 §21.6, roadmap #161) on both app DBs: a local bare repo served over smart HTTP v2 by the real
  # `git upload-pack` (Ket.Test.FakeGitRemote, no internet, no container), the three webhook presets through the
  # edge, polling, the subtree import, auto_deploy on env branches, deploy requests, mirrored branches, pausing and
  # failure alerts. Builds run Ket.Test.FakeBuilder. Oban, the edge tables and the app env are node-global: not async.
  use Ket.RepoCase, async: false

  @moduletag :capture_log

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Git.{Object, Remote, Remotes, Store}
  alias Ket.Ingest.RateLimit
  alias Ket.Scripts.{Deployment, DeployRequest, GitDeploy, GitRemotes}
  alias Ket.Scripts.Jobs.{PollRemotes, SyncRemote}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}
  alias Ket.Test.FakeGitRemote, as: Fake
  alias Ket.Webhooks.IncomingDelivery
  alias KetWeb.PathDispatch

  @git System.find_executable("git")

  setup do
    root = Path.join(System.tmp_dir!(), "ket-rmt-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:ket, Ket.Storage, root: Path.join(root, "objects"))
    Application.put_env(:ket, Ket.Git.Client, allow_http: true, allow_hosts: ["127.0.0.1"])

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      Application.delete_env(:ket, Ket.Git.Client)
      File.rm_rf(root)
    end)

    opts = Ket.Jobs.options(false, Ket.Application.jobs())
    start_supervised!({Oban, Keyword.put(opts, :testing, :manual)})
    :ets.delete_all_objects(RateLimit.table())

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    env = fn slug, kind ->
      {:ok, e} =
        Tenancy.create_environment(%{project_id: prj.id, slug: slug, name: slug, kind: kind})

      e
    end

    member = fn email, org_role, project_role ->
      m = Repo.insert!(%Member{email: email, name: hd(String.split(email, "@"))})
      Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: org_role})

      if project_role,
        do: Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: project_role})

      %Actor{kind: :member, id: m.id, org_id: org.id}
    end

    c = %{
      org: org,
      prj: prj,
      root: root,
      dev_env: env.("dev", :development),
      prod: env.("production", :production),
      admin: member.("admin@b.c", "admin", nil),
      dev: member.("dev@b.c", "member", "developer"),
      dev2: member.("dev2@b.c", "member", "developer")
    }

    if @git, do: Map.merge(c, remote(root)), else: c
  end

  defp remote(root) do
    work = Fake.repo!(root, "app.git")

    plug =
      {Fake,
       root: root,
       service_header: true,
       notify: self(),
       auth: [nil, basic("x-access-token", "tok"), basic("oauth2", "tok"), basic("ada", "tok")]}

    bandit =
      start_supervised!(
        {Bandit,
         plug: plug,
         port: 0,
         ip: :loopback,
         startup_log: false,
         thousand_island_options: [shutdown_timeout: 100]}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    %{work: work, url: "http://127.0.0.1:#{port}/app.git"}
  end

  # --- helpers -----------------------------------------------------------------------------------------------

  defp basic(user, pass), do: "Basic " <> Base.encode64("#{user}:#{pass}")

  defp link(c, actor, extra) do
    Ops.run(
      "git_remotes.create",
      actor,
      Map.merge(
        %{
          project_id: c.prj.id,
          url: c.url,
          kind: "github",
          auth_secret: "GH_TOKEN",
          token: "tok",
          path_prefix: "ket",
          branch_map: [%{remote: "main", local: "env/dev"}],
          auto_deploy: "stable",
          sync: false
        },
        extra
      )
    )
  end

  defp link!(c, extra \\ %{}) do
    {:ok, r} = link(c, c.admin, extra)
    r
  end

  defp sync!(c, r, actor \\ nil) do
    {:ok, s} = Ops.run("git_remotes.sync", actor || c.admin, %{project_id: c.prj.id, id: r.id})
    s
  end

  defp script(text), do: %{"ket/scripts/hello/index.ts" => text}

  defp repo(c), do: Store.get_repo(c.prj.id)
  defp head(c, branch), do: Store.ref(repo(c), "refs/heads/" <> branch)

  defp commit(c, sha) do
    {:ok, :commit, body} = Store.body(c.prj.id, sha)
    {:ok, parsed} = Object.parse_commit(body)
    parsed
  end

  defp live(env) do
    Repo.all(
      from(d in Deployment,
        where: d.env_id == ^env.id and d.status in ^Deployment.live(),
        order_by: [d.track]
      )
    )
  end

  defp post(id, body, headers) do
    headers
    |> Enum.reduce(conn(:post, "/i/v1/hooks/#{id}", body), fn {k, v}, conn ->
      put_req_header(conn, k, v)
    end)
    |> PathDispatch.call(PathDispatch.init([]))
  end

  defp hmac(secret, body),
    do: Base.encode16(:crypto.mac(:hmac, :sha256, secret, body), case: :lower)

  defp drain, do: Oban.drain_queue(queue: :default, with_scheduled: false)

  defp jobs(worker),
    do: Repo.all(from(j in Oban.Job, where: j.worker == ^worker, order_by: j.id))

  # the requests the fake git host saw since the last call
  defp seen(acc \\ []) do
    receive do
      {:fake_git, method, _path, auth, body} -> seen([{method, auth, body} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp state(r), do: Repo.get!(Remote, r.id).state

  # --- validation (no git needed) ----------------------------------------------------------------------------

  describe "links" do
    test "branch maps: first match, captures, env branches only as literals" do
      map = [
        %{"remote" => "main", "local" => "env/dev"},
        %{"remote" => "feature/*", "local" => "f/$1"},
        %{"remote" => "*", "local" => "$1"}
      ]

      assert Remotes.map_branch(map, "main") == "env/dev"
      assert Remotes.map_branch(map, "feature/a/b") == "f/a/b"
      assert Remotes.map_branch(map, "topic") == "topic"
      # a template never yields an env branch
      assert Remotes.map_branch(map, "env/production") == nil
      assert Remotes.preset_user(:github) == "x-access-token"
      assert Remotes.preset_user(:gitlab) == "oauth2"
      assert Remotes.kind_for("https://github.com/a/b.git") == :github
      assert Remotes.kind_for("https://gitlab.example.com/a/b.git") == :gitlab
      assert Remotes.kind_for("https://git.example.com/a/b.git") == :gitea
    end

    test "invalid links are refused; the token needs secrets:write", c do
      base = %{
        project_id: c.prj.id,
        url: "https://github.com/acme/app.git",
        branch_map: [%{remote: "main", local: "env/dev"}],
        sync: false,
        webhook: false
      }

      bad = fn extra ->
        assert {:error, %Ket.Error{code: :invalid_input}} =
                 Ops.run("git_remotes.create", c.admin, Map.merge(base, extra))
      end

      bad.(%{branch_map: [%{remote: "main", local: "env/nope"}]})
      bad.(%{branch_map: [%{remote: "a", local: "x"}, %{remote: "b", local: "x"}]})
      bad.(%{branch_map: [%{remote: "feature/*", local: "$2"}]})
      bad.(%{branch_map: [%{remote: "feature/*", local: "env/$1"}]})
      bad.(%{url: "https://user:pw@github.com/acme/app.git"})
      bad.(%{path_prefix: "../up"})
      bad.(%{poll_seconds: 5})
      bad.(%{token: "t"})

      Application.delete_env(:ket, Ket.Git.Client)
      bad.(%{url: "http://github.com/acme/app.git"})

      assert {:error, %Ket.Error{code: :forbidden}} =
               Ops.run(
                 "git_remotes.create",
                 c.dev,
                 Map.merge(base, %{auth_secret: "T", token: "t"})
               )

      assert {:ok, r} = Ops.run("git_remotes.create", c.dev, base)
      assert r.kind == "github" and r.env_id == c.prod.id and r.webhook == nil

      # one link owns a literal local branch
      assert {:error, %Ket.Error{code: :invalid_input}} =
               Ops.run("git_remotes.create", c.admin, base)

      assert {:ok, %{remotes: [_]}} =
               Ops.run("git_remotes.list", c.dev, %{project_id: c.prj.id})

      assert {:ok, _} = Ops.run("git_remotes.delete", c.admin, %{project_id: c.prj.id, id: r.id})
      assert {:ok, %{remotes: []}} = Ops.run("git_remotes.list", c.dev, %{project_id: c.prj.id})
    end

    test "sending an existing secret to a host needs secrets:reveal", c do
      base = %{
        project_id: c.prj.id,
        url: "https://github.com/acme/app.git",
        branch_map: [%{remote: "main", local: "env/dev"}],
        sync: false,
        webhook: false
      }

      {:ok, r} =
        Ops.run("git_remotes.create", c.admin, Map.merge(base, %{auth_secret: "TK", token: "t"}))

      forbidden = fn actor, op, input ->
        assert {:error, %Ket.Error{code: :forbidden, details: %{permission: "secrets:reveal"}}} =
                 Ops.run(op, actor, input)
      end

      upd = &Map.merge(%{project_id: c.prj.id, id: r.id}, &1)
      # pointing the link (and its secret) at another host, env, user or kind
      forbidden.(c.dev, "git_remotes.update", upd.(%{url: "https://attacker.example/x.git"}))
      forbidden.(c.dev, "git_remotes.update", upd.(%{env_id: c.dev_env.id}))
      forbidden.(c.dev, "git_remotes.update", upd.(%{username: "x"}))
      forbidden.(c.dev, "git_remotes.update", upd.(%{kind: "gitea"}))
      # naming an existing secret
      other = Map.merge(base, %{auth_secret: "TK", branch_map: [%{remote: "a", local: "a"}]})
      forbidden.(c.dev, "git_remotes.create", other)
      assert Repo.get!(Remote, r.id).url == base.url

      # other fields, and the admin
      assert {:ok, _} = Ops.run("git_remotes.update", c.dev, upd.(%{poll_seconds: 600}))
      assert {:ok, _} = Ops.run("git_remotes.create", c.admin, other)

      assert {:ok, %{url: "https://git.example.com/x.git"}} =
               Ops.run(
                 "git_remotes.update",
                 c.admin,
                 upd.(%{url: "https://git.example.com/x.git"})
               )
    end

    test "a new kind recreates the webhook with the new scheme", c do
      {:ok, r} =
        Ops.run("git_remotes.create", c.admin, %{
          project_id: c.prj.id,
          url: "https://git.company.com/acme/app.git",
          branch_map: [%{remote: "main", local: "env/dev"}],
          sync: false
        })

      assert %{kind: "gitea", webhook: %{id: old, scheme: "gitea"}} = r

      assert {:ok, %{webhook: %{id: new, scheme: "gitlab", secret: secret}}} =
               Ops.run("git_remotes.update", c.admin, %{
                 project_id: c.prj.id,
                 id: r.id,
                 kind: "gitlab"
               })

      assert new != old

      body = ~s({"ref":"refs/heads/main"})
      assert post(new, body, [{"x-gitlab-token", secret}]).status == 202
    end

    test "one sync per link at a time: a second answers busy, its job snoozes", c do
      {:ok, r} =
        Ops.run("git_remotes.create", c.admin, %{
          project_id: c.prj.id,
          url: "https://github.com/acme/app.git",
          branch_map: [%{remote: "main", local: "env/dev"}],
          sync: false,
          webhook: false
        })

      busy =
        :global.trans({{GitRemotes, r.id}, self()}, fn ->
          Task.async(fn ->
            {GitRemotes.sync(r.id, "poll"), SyncRemote.perform(%Oban.Job{args: %{"rmt" => r.id}})}
          end)
          |> Task.await()
        end)

      assert {{:ok, %{status: "busy", remote_id: id}}, {:snooze, _}} = busy
      assert id == r.id
    end
  end

  # --- syncs against the local bare repo ---------------------------------------------------------------------

  describe "sync" do
    @describetag :git_interop

    test "a GitHub webhook triggers a depth-1 fetch; the subtree becomes a Ket commit that deploys",
         c do
      sha =
        Fake.commit!(c.work, "main", %{
          "ket/scripts/hello/index.ts" => "export default {}\n",
          "ket/scripts/hello/script.json" => ~s({"name":"Hello"}\n),
          "README.md" => "not mirrored\n"
        })

      r = link!(c)
      assert %{webhook: %{id: whk, secret: secret, scheme: "github"}} = r
      seen()

      body = ~s({"ref":"refs/heads/main","after":"#{sha}"})

      conn =
        post(whk, body, [
          {"content-type", "application/json"},
          {"x-github-event", "push"},
          {"x-hub-signature-256", "sha256=" <> hmac(secret, body)}
        ])

      assert conn.status == 202

      assert [%{args: %{"rmt" => rid, "trigger" => "webhook"}}] =
               jobs("Ket.Scripts.Jobs.SyncRemote")

      assert rid == r.id
      assert %{success: 1} = drain()

      # ls-refs then a depth-1 fetch, with the GitHub token preset
      requests = seen()
      assert Enum.all?(requests, fn {_, auth, _} -> auth == basic("x-access-token", "tok") end)
      assert Enum.any?(requests, fn {m, _, b} -> m == "POST" and b =~ "deepen 1" end)

      %{sha: local} = head(c, "env/dev")
      cm = commit(c, local)
      short = String.slice(sha, 0, 12)
      assert cm.message =~ ~r/\Async #{Regex.escape(c.url)}@#{short}: change\n/
      assert cm.message =~ "Ket-Remote-Sha: #{sha}\n"
      assert cm.author =~ ~r/\AAda <ada@example.com> /
      assert Object.hex(cm.tree) == Fake.git!(c.work, ["rev-parse", "HEAD:ket"])
      # only the subtree's objects are stored
      {:ok, readme} = Object.from_hex(Fake.git!(c.work, ["rev-parse", "HEAD:README.md"]))
      assert MapSet.size(Store.existing(c.prj.id, [readme])) == 0

      assert [%{track: :stable, created_by: by}] = live(c.dev_env)
      assert by == c.admin.id
      deployed = Store.ref(repo(c), "refs/ket/deployed/dev").sha
      assert Map.keys(GitDeploy.dirs(c.prj.id, deployed)) == ["hello"]

      st = state(r)
      assert st["last_trigger"] == "webhook" and st["failures"] == 0 and st["error"] == nil
      assert %{"main" => %{"sha" => ^sha, "local" => "env/dev"}} = st["branches"]

      assert [%{status: :received}] =
               Repo.all(from(d in IncomingDelivery, where: d.endpoint_id == ^whk))

      assert Repo.exists?(
               from(a in Ket.Audit.Entry,
                 where: a.op == "git_remotes.sync" and a.resource_id == ^r.id
               )
             )

      # the same remote sha again: ls-refs only, nothing moves
      s = sync!(c, r)
      assert s.status == "ok" and s.branches == []
      refute Enum.any?(seen(), fn {m, _, b} -> m == "POST" and b =~ "command=fetch" end)

      # a change outside path_prefix: fetched, but no new commit
      Fake.commit!(c.work, "main", %{"README.md" => "still not mirrored\n"})
      assert %{branches: [%{status: "unchanged"}]} = sync!(c, r)
      assert head(c, "env/dev").sha == local
    end

    test "GitLab and Gitea presets verify their webhooks and use their token users; deliveries coalesce",
         c do
      Fake.commit!(c.work, "main", script("export default {}\n"))
      gl = link!(c, %{kind: "gitlab", branch_map: [%{remote: "main", local: "gl"}]})

      gt =
        link!(c, %{
          kind: "gitea",
          username: "ada",
          branch_map: [%{remote: "main", local: "gt"}],
          env_id: c.dev_env.id
        })

      assert gl.webhook.scheme == "gitlab" and gt.webhook.scheme == "gitea"
      body = ~s({"ref":"refs/heads/main"})

      assert post(gl.webhook.id, body, [{"x-gitlab-token", "wrong"}]).status == 401
      assert post(gl.webhook.id, body, [{"x-gitlab-token", gl.webhook.secret}]).status == 202

      assert post(gt.webhook.id, body, [{"x-gitea-signature", hmac("nope", body)}]).status == 401
      sig = hmac(gt.webhook.secret, body)
      assert post(gt.webhook.id, body, [{"x-gitea-signature", sig}]).status == 202
      # a second delivery while the sync waits is the same job
      assert post(gt.webhook.id, body <> " ", [
               {"x-gitea-signature", hmac(gt.webhook.secret, body <> " ")}
             ]).status ==
               202

      assert length(jobs("Ket.Scripts.Jobs.SyncRemote")) == 2

      assert [:duplicate, :received, :rejected] =
               Repo.all(
                 from(d in IncomingDelivery,
                   where: d.endpoint_id == ^gt.webhook.id,
                   select: d.status
                 )
               )
               |> Enum.sort()

      seen()
      assert %{success: 2} = drain()
      auths = seen() |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()
      assert auths == Enum.sort([basic("oauth2", "tok"), basic("ada", "tok")])
      assert head(c, "gl") && head(c, "gt")
    end

    test "polling: due links are queued; auto_deploy canary deploys a canary with the auto-steps",
         c do
      Fake.commit!(c.work, "main", script("// v1\n"))
      r = link!(c, %{webhook: false, poll_seconds: 60})
      assert %{branches: [%{status: "ok"}]} = sync!(c, r)
      assert [%{track: :stable}] = live(c.dev_env)

      {:ok, _} =
        Ops.run("git_remotes.update", c.admin, %{
          project_id: c.prj.id,
          id: r.id,
          auto_deploy: "canary",
          canary_percent: 20
        })

      Fake.commit!(c.work, "main", script("// v2\n"))
      # just synced: not due
      :ok = PollRemotes.perform(%Oban.Job{})
      assert jobs("Ket.Scripts.Jobs.SyncRemote") == []

      past = DateTime.add(DateTime.utc_now(), -120)
      Repo.update_all(from(x in Remote, where: x.id == ^r.id), set: [last_sync_at: past])
      :ok = PollRemotes.perform(%Oban.Job{})
      assert [%{args: %{"trigger" => "poll"}}] = jobs("Ket.Scripts.Jobs.SyncRemote")
      assert %{success: 1} = drain()

      ds = live(c.dev_env)
      assert Enum.map(ds, & &1.track) |> Enum.sort() == [:canary, :stable]
      assert %{rollout_bp: 2000, auto_rollback: auto} = Enum.find(ds, &(&1.track == :canary))

      assert auto["steps"] == [25, 50, 100]
      assert state(r)["last_trigger"] == "poll"
    end

    test "auto_deploy off and protected environments write deploy requests", c do
      Fake.commit!(c.work, "main", script("// v1\n"))
      off = link!(c, %{webhook: false, auto_deploy: "off"})
      assert %{branches: [b]} = sync!(c, off)
      assert b.status == "ok" and is_binary(b.deploy_request_id)
      assert Enum.any?(b.messages, &(&1 =~ "auto-deploy is off"))
      assert live(c.dev_env) == []

      d = Repo.get!(DeployRequest, b.deploy_request_id)

      assert {d.source, d.status, d.created_by, d.branch} ==
               {:remote, :pending, c.admin.id, "env/dev"}

      # the branch moved, the deployed ref did not
      assert head(c, "env/dev").sha != Store.ref(repo(c), "refs/ket/deployed/dev").sha

      {:ok, _} =
        Ops.run("environments.protection_update", c.admin, %{
          env_id: c.prod.id,
          require_approval: ["scripts:deploy"]
        })

      Fake.commit!(c.work, "release", script("// release\n"))

      prod =
        link!(c, %{
          webhook: false,
          auto_deploy: "stable",
          branch_map: [%{remote: "release", local: "env/production"}]
        })

      assert %{branches: [p]} = sync!(c, prod)
      assert p.messages |> hd() =~ "production requires approval"
      assert live(c.prod) == []

      # a second member approves; the deploy applies as the link creator's request
      assert {:ok, %{status: status}} =
               Ops.run("deploy_requests.approve", c.dev2, %{
                 env_id: c.prod.id,
                 id: p.deploy_request_id
               })

      assert to_string(status) == "applied"

      assert [%{approved_by: approver}] = live(c.prod)
      assert approver == c.dev2.id
    end

    test "mirrored branches refuse direct updates; template branches follow remote deletes", c do
      Fake.commit!(c.work, "main", script("// main\n"))
      Fake.commit!(c.work, "feature/x", script("// x\n"))

      r =
        link!(c, %{
          webhook: false,
          branch_map: [%{remote: "main", local: "env/dev"}, %{remote: "feature/*", local: "$1"}]
        })

      assert %{branches: bs} = sync!(c, r)

      assert Enum.map(bs, &{&1.remote, &1.local, &1.status}) == [
               {"feature/x", "x", "ok"},
               {"main", "env/dev", "ok"}
             ]

      commit = fn branch ->
        Ops.run("git_commits.create", c.admin, %{
          project_id: c.prj.id,
          branch: branch,
          message: "direct",
          files: [%{path: "scripts/hello/index.ts", content: "// direct\n"}]
        })
      end

      url = c.url

      assert {:error, %Ket.Error{code: :conflict, message: "mirrored from " <> ^url}} =
               commit.("env/dev")

      assert {:error, %Ket.Error{code: :conflict, message: "mirrored from " <> _}} = commit.("x")
      assert {:ok, _} = commit.("free")

      Fake.delete_branch!(c.work, "feature/x")
      assert %{branches: [%{remote: "feature/x", status: "deleted"}]} = sync!(c, r)
      assert head(c, "x") == nil
      refute Map.has_key?(state(r)["branches"], "feature/x")
      assert {:ok, _} = commit.("x")

      # an unlinked repo takes pushes again
      {:ok, _} = Ops.run("git_remotes.delete", c.admin, %{project_id: c.prj.id, id: r.id})
      assert {:ok, _} = commit.("env/dev")
    end

    test "templates never take over other links' or users' branches; only imported heads are deleted",
         c do
      for b <- ~w(main free feature-y), do: Fake.commit!(c.work, b, script("// #{b}\n"))
      a = link!(c, %{webhook: false, branch_map: [%{remote: "main", local: "main"}]})
      assert %{branches: [%{local: "main", status: "ok"}]} = sync!(c, a)
      main = head(c, "main").sha

      commit = fn branch ->
        Ops.run("git_commits.create", c.admin, %{
          project_id: c.prj.id,
          branch: branch,
          message: "direct",
          files: [%{path: "scripts/hello/index.ts", content: "// direct\n"}]
        })
      end

      assert {:ok, _} = commit.("free")
      free = head(c, "free").sha

      b = link!(c, %{webhook: false, branch_map: [%{remote: "*", local: "$1"}]})
      %{status: "ok", branches: bs} = sync!(c, b)

      assert Enum.sort(Enum.map(bs, &{&1.remote, &1.status})) == [
               {"feature-y", "ok"},
               {"free", "skipped"},
               {"main", "skipped"}
             ]

      assert head(c, "main").sha == main and head(c, "free").sha == free
      assert Map.keys(state(b)["branches"]) == ["feature-y"]
      # the user's branch still takes pushes
      assert {:ok, _} = commit.("free")

      # a branch with other commits on top survives the remote delete
      upd = fn extra ->
        Ops.run(
          "git_remotes.update",
          c.admin,
          Map.merge(%{project_id: c.prj.id, id: b.id}, extra)
        )
      end

      {:ok, _} = upd.(%{enabled: false})
      assert {:ok, _} = commit.("feature-y")
      {:ok, _} = upd.(%{enabled: true})
      Fake.delete_branch!(c.work, "feature-y")
      assert %{branches: gone} = sync!(c, b)
      assert %{status: "forgotten"} = Enum.find(gone, &(&1.remote == "feature-y"))
      assert head(c, "feature-y")

      # a branch that only stops mapping is forgotten, not deleted
      Fake.commit!(c.work, "feature-z", script("// z\n"))
      assert %{branches: [%{remote: "feature-z", status: "ok"} | _]} = sync!(c, b)
      {:ok, _} = upd.(%{branch_map: [%{remote: "other/*", local: "$1"}]})
      assert %{branches: [%{remote: "feature-z", status: "forgotten"}]} = sync!(c, b)
      assert head(c, "feature-z")
    end

    test "a creator without scripts:write pauses the link; enabling it again hands it over", c do
      Fake.commit!(c.work, "main", script("// v1\n"))

      {:ok, r} =
        Ops.run("git_remotes.create", c.dev, %{
          project_id: c.prj.id,
          url: c.url,
          path_prefix: "ket",
          branch_map: [%{remote: "main", local: "env/dev"}],
          sync: false
        })

      # an unknown host is the Gitea preset; no token: a public repository
      assert r.kind == "gitea" and r.webhook.scheme == "gitea"
      assert %{status: "ok"} = sync!(c, r)

      Repo.delete_all(from(g in ProjectGrant, where: g.member_id == ^c.dev.id))
      Fake.commit!(c.work, "main", script("// v2\n"))
      moved = head(c, "env/dev").sha

      # the webhook still answers; its sync reports the pause
      sig = hmac(r.webhook.secret, "{}")
      assert post(r.webhook.id, "{}", [{"x-gitea-signature", sig}]).status == 202

      assert %{success: 1} = drain()
      paused = Repo.get!(Remote, r.id)
      assert paused.enabled == false and paused.state["paused_reason"] =~ "scripts:write"
      assert head(c, "env/dev").sha == moved
      assert %{status: "paused"} = sync!(c, r)

      assert {:ok, %{enabled: true, created_by: by, paused_reason: nil}} =
               Ops.run("git_remotes.update", c.admin, %{
                 project_id: c.prj.id,
                 id: r.id,
                 enabled: true
               })

      assert by == c.admin.id
      assert %{status: "ok", branches: [%{status: "ok"}]} = sync!(c, r)
    end

    test "failures are recorded; the third alerts, the next clean sync recovers", c do
      test = self()

      :telemetry.attach_many(
        "rmt-test",
        [[:ket, :git, :remote, :failing], [:ket, :git, :remote, :recovered]],
        fn event, m, _, _ -> send(test, {:telemetry, event, m}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach("rmt-test") end)

      Fake.commit!(c.work, "main", script("// v1\n"))
      r = link!(c, %{webhook: false, token: "bad"})

      for n <- 1..3 do
        assert %{status: "error", error: e} = sync!(c, r)
        assert e =~ "refused the credentials"
        assert state(r)["failures"] == n
      end

      assert_received {:telemetry, [:ket, :git, :remote, :failing], %{failures: 3}}
      # script.deployed: the recovered sync deploys
      types = fn ->
        for j <- jobs("Ket.Webhooks.Dispatch"),
            j.args["type"] != "script.deployed",
            do: j.args["type"]
      end

      assert types.() == ["git_remote.failing"]

      {:ok, _} =
        Ops.run("git_remotes.update", c.admin, %{project_id: c.prj.id, id: r.id, token: "tok"})

      assert %{status: "ok"} = sync!(c, r)
      assert state(r)["failures"] == 0
      assert_received {:telemetry, [:ket, :git, :remote, :recovered], _}
      assert types.() == ["git_remote.failing", "git_remote.recovered"]

      # a failed build and a missing path_prefix are per-branch errors; the branch does not move
      before = head(c, "env/dev").sha
      Fake.commit!(c.work, "main", script("// fail: boom\n"))
      assert %{status: "error", branches: [%{status: "ng", reason: why}]} = sync!(c, r)
      assert why =~ "build failed: scripts/hello"
      assert head(c, "env/dev").sha == before
      assert state(r)["branches"]["main"]["error"] =~ "build failed"

      Fake.commit!(c.work, "main", %{"ket" => nil, "other/x.txt" => "x\n"})

      assert %{branches: [%{status: "ng", reason: "ket is not a directory in " <> _}]} =
               sync!(c, r)
    end
  end
end
