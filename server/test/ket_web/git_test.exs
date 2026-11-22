defmodule KetWeb.GitTest do
  # 03 §21.5 end to end: smart HTTP through KetWeb.PathDispatch. The first part speaks the protocol by hand (no git
  # binary); the :git_interop part drives the real `git` client against a Bandit listener (skipped without git).
  # Shares the auth table and the key cache of the node: not async.
  use Ket.RepoCase, async: false

  import Ket.GitFixture

  alias Ket.Git.{Auth, Object, Pack, PktLine, RefLog, Store}
  alias Ket.Git.Jobs.GC
  alias Ket.Keys
  alias Ket.Tenancy
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  @pw "correct horse battery"
  @v2 {"git-protocol", "version=2"}

  setup do
    Auth.reset()
    root = Path.join(System.tmp_dir!(), "ket-git-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    Application.put_env(:ket, Ket.Storage, root: Path.join(root, "objects"))

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      Application.delete_env(:ket, KetWeb.Git)
      File.rm_rf(root)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, _env} =
      Tenancy.create_environment(%{
        project_id: prj.id,
        slug: "production",
        name: "P",
        kind: :production
      })

    dev = member(org, prj, "developer", "dev@example.com")
    viewer = member(org, prj, "viewer", "viewer@example.com")

    %{org: org, prj: prj, dev: dev, viewer: viewer, root: root}
  end

  defp member(org, prj, role, email) do
    m = Repo.insert!(%Member{email: email, name: role, password_hash: Argon2.hash_pwd_salt(@pw)})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: role})
    m
  end

  defp pat(org, m, surfaces \\ ["rest", "mcp", "git"]) do
    exp = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    {:ok, token, _} =
      Keys.issue(%{
        kind: :pat,
        org_id: org.id,
        member_id: m.id,
        name: "p",
        expires_at: exp,
        surfaces: surfaces
      })

    token
  end

  defp req(method, path, body \\ "", headers \\ []) do
    conn = Plug.Test.conn(method, path, body)
    conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))
  end

  defp basic(user, pass), do: {"authorization", "Basic " <> Base.encode64("#{user}:#{pass}")}
  defp dev, do: basic("dev@example.com", @pw)

  defp push(body, auth \\ nil),
    do: req(:post, "/acme/app.git/git-receive-pack", body, [auth || dev()])

  defp ls_refs(args \\ ["symrefs", "peel", "unborn"], auth \\ nil) do
    body =
      IO.iodata_to_binary([
        PktLine.line("command=ls-refs"),
        PktLine.delim(),
        Enum.map(args, &PktLine.line/1),
        PktLine.flush()
      ])

    conn = req(:post, "/acme/app.git/git-upload-pack", body, [auth || dev(), @v2])
    assert conn.status == 200
    lines(conn.resp_body)
  end

  defp fetch(wants, args) do
    body =
      IO.iodata_to_binary([
        PktLine.line("command=fetch"),
        PktLine.delim(),
        Enum.map(wants, &PktLine.line("want " <> Object.hex(&1))),
        Enum.map(args, &PktLine.line/1),
        PktLine.flush()
      ])

    req(:post, "/acme/app.git/git-upload-pack", body, [dev(), @v2])
  end

  # the commit the env refs of a new project's production were synthesized at
  defp env_hex(c),
    do: Object.hex(Store.ref(Store.get_repo(c.prj.id), "refs/heads/env/production").sha)

  # a commit with one file, its tree and blob, as objects
  defp one_commit(path, text, parents \\ []) do
    b = blob(text)
    t = tree([{"100644", path, sha(b)}])
    c = commit(sha(t), parents, "add #{path}\n")
    {sha(c), [c, t, b]}
  end

  describe "auth" do
    test "no credentials: 401 with a Basic challenge; wrong password 401; unknown repo 404" do
      conn = req(:get, "/acme/app.git/info/refs?service=git-upload-pack")
      assert conn.status == 401
      assert Plug.Conn.get_resp_header(conn, "www-authenticate") == [~s(Basic realm="Ket")]

      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [
               basic("dev@example.com", "nope")
             ]).status == 401

      assert req(:get, "/acme/nope.git/info/refs?service=git-upload-pack", "", [dev()]).status ==
               404

      # without valid credentials an unknown org or project answers like a known one: 401
      bad = basic("x@y.z", "nope")

      assert req(:get, "/acme/nope.git/info/refs?service=git-upload-pack", "", [bad]).status ==
               401

      assert req(:get, "/nope/app.git/info/refs?service=git-upload-pack", "", [bad]).status == 401

      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [dev(), @v2]).status ==
               200

      # the email is case-insensitive
      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [
               basic("DEV@example.com", @pw),
               @v2
             ]).status == 200
    end

    test "10 failures per IP and username in 5 minutes are rate limited" do
      for _ <- 1..10,
          do:
            assert(
              req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [
                basic("x@y.z", "bad")
              ]).status == 401
            )

      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [
               basic("x@y.z", "bad")
             ]).status == 429

      # another username from the same IP is not affected
      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [dev(), @v2]).status ==
               200
    end

    test "30 failures per IP over fresh usernames are rate limited before any hash" do
      for i <- 1..30,
          do:
            assert(
              req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [
                basic("u#{i}@y.z", "bad")
              ]).status == 401
            )

      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [dev(), @v2]).status ==
               429
    end

    test "a cached password login ends when the password changes or the member is disabled", c do
      status = fn ->
        req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [dev(), @v2]).status
      end

      assert status.() == 200
      dev = Repo.update!(Ecto.Changeset.change(c.dev, password_hash: Argon2.hash_pwd_salt("new")))
      assert status.() == 401

      Repo.update!(Ecto.Changeset.change(dev, password_hash: Argon2.hash_pwd_salt(@pw)))
      assert status.() == 200
      Repo.update!(Ecto.Changeset.change(c.dev, disabled_at: DateTime.utc_now()))
      assert status.() == 401
    end

    test "read needs scripts:read, push scripts:write" do
      viewer = basic("viewer@example.com", @pw)

      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [viewer, @v2]).status ==
               200

      assert req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [viewer]).status ==
               403

      assert req(:post, "/acme/app.git/git-receive-pack", "0000", [viewer]).status == 403

      assert req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [dev()]).status ==
               200
    end

    test "API keys: pat/sat with the git surface; the password is refused when the org requires 2FA or SSO",
         c do
      token = pat(c.org, c.dev)
      no_git = pat(c.org, c.dev, ["rest"])

      assert req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [basic("x", token)]).status ==
               200

      assert req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [
               basic("x", no_git)
             ]).status == 401

      {:ok, env} =
        Tenancy.create_environment(%{
          project_id: c.prj.id,
          slug: "dev",
          name: "D",
          kind: :development
        })

      {:ok, sk, _} = Keys.issue(%{kind: :sk, org_id: c.org.id, env_id: env.id, name: "sk"})

      assert req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [basic("x", sk)]).status ==
               401

      for setting <- ["require_2fa", "require_sso"] do
        {:ok, org} = Tenancy.update_org(c.org, %{settings: %{setting => true}})
        Auth.reset()
        conn = req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [dev()])
        assert conn.status == 401
        assert conn.resp_body =~ "2FA or SSO"

        assert req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [
                 basic("x", token)
               ]).status == 200

        {:ok, _} = Tenancy.update_org(org, %{settings: %{}})
      end

      # a key of another org does not open this org's repos
      {:ok, other} = Tenancy.create_org(%{slug: "other", name: "O"})
      m = Repo.insert!(%Member{email: "o@x.y"})
      Repo.insert!(%Membership{org_id: other.id, member_id: m.id, role: "owner"})

      assert req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [
               basic("x", pat(other, m))
             ]).status == 401
    end

    test "key grants (R-19): match.branch narrows pushes and visible refs; IP allowlist; read-only keys",
         c do
      {c1, objs} = one_commit("a.txt", "one\n")
      conn = push(push_body([{nil, c1, "refs/heads/main"}], pack: pack_of(objs)))
      assert lines(conn.resp_body, band: true) == ["unpack ok", "ok refs/heads/main"]

      sat = fn grants, extra ->
        {:ok, token, _} =
          Keys.issue(
            Map.merge(
              %{kind: :sat, org_id: c.org.id, name: "ci", grants: grants, surfaces: ["git"]},
              extra
            )
          )

        basic("ci", token)
      end

      feature =
        sat.([%{perm: "scripts:write", projects: [c.prj.id], match: %{branch: "feature/*"}}], %{})

      {c2, objs2} = one_commit("b.txt", "two\n", [c1])

      conn =
        push(
          push_body(
            [
              {nil, c2, "refs/heads/feature/a"},
              {c1, c2, "refs/heads/main"},
              {nil, c2, "refs/tags/v1"}
            ],
            pack: pack_of(objs2)
          ),
          feature
        )

      assert lines(conn.resp_body, band: true) == [
               "unpack ok",
               "ok refs/heads/feature/a",
               "ng refs/heads/main the key's grants do not cover this ref",
               "ng refs/tags/v1 the key's grants do not cover this ref"
             ]

      # the key sees only the branches it matches
      refs =
        for l <- ls_refs([], feature), [_, "refs/" <> _ = r | _] <- [String.split(l, " ")], do: r

      assert refs == ["refs/heads/feature/a"]

      # a read-only grant: clone yes, push no
      reader = sat.([%{perm: "scripts:read", projects: [c.prj.id]}], %{})

      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [reader, @v2]).status ==
               200

      assert req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [reader]).status ==
               403

      # a grant on another project, and the IP allowlist (Plug.Test peers are 127.0.0.1)
      {:ok, other} = Tenancy.create_project(%{org_id: c.org.id, slug: "other", name: "O"})
      elsewhere = sat.([%{perm: "scripts:write", projects: [other.id]}], %{})

      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [elsewhere, @v2]).status ==
               403

      grant = [%{perm: "scripts:read", projects: "*"}]
      far = sat.(grant, %{ip_allow: ["10.0.0.0/8"]})
      near = sat.(grant, %{ip_allow: ["127.0.0.0/8"]})

      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [far, @v2]).status ==
               401

      assert req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [near, @v2]).status ==
               200
    end
  end

  describe "protocol" do
    test "v2 advertisement; v0 fetch clients get an ERR line; dumb HTTP is refused" do
      body =
        req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [dev(), @v2]).resp_body

      assert lines(body) == [
               "version 2",
               "agent=ket/1",
               "ls-refs=unborn",
               "fetch=shallow",
               "server-option",
               "object-format=sha1"
             ]

      v0 = req(:get, "/acme/app.git/info/refs?service=git-upload-pack", "", [dev()])
      assert List.last(lines(v0.resp_body)) =~ "ERR Ket serves git protocol v2"
      assert req(:get, "/acme/app.git/info/refs", "", [dev()]).status == 403
      assert req(:get, "/acme/app.git/HEAD", "", [dev()]).status == 404
    end

    test "a new project: unborn HEAD, the synthesized env refs; receive-pack advertises them",
         c do
      refs = ls_refs()
      env = env_hex(c)

      assert refs == [
               "unborn HEAD symref-target:refs/heads/main",
               "#{env} refs/heads/env/production",
               "#{env} refs/ket/deployed/production"
             ]

      [_service, adv | _] =
        lines(
          req(:get, "/acme/app.git/info/refs?service=git-receive-pack", "", [dev()]).resp_body
        )

      assert adv =~ "#{env} refs/heads/env/production\0report-status side-band-64k atomic"
    end

    test "push, ls-refs (symrefs, peel, ref-prefix), fetch and include-tag", c do
      {c1, objs} = one_commit("a.txt", "one\n")

      tag =
        {:tag,
         "object #{Object.hex(c1)}\ntype commit\ntag v1\ntagger #{Object.ident("A", "a@b", 1)}\n\nv1\n"}

      conn =
        push(
          push_body([{nil, c1, "refs/heads/main"}, {nil, sha(tag), "refs/tags/v1"}],
            pack: pack_of([tag | objs])
          )
        )

      assert conn.status == 200

      assert lines(conn.resp_body, band: true) == [
               "unpack ok",
               "ok refs/heads/main",
               "ok refs/tags/v1"
             ]

      assert progress(conn.resp_body) =~ "Ket: stored 4 new objects"

      hex = Object.hex(c1)

      env = env_hex(c)

      assert ls_refs() == [
               "#{hex} HEAD symref-target:refs/heads/main",
               "#{env} refs/heads/env/production",
               "#{hex} refs/heads/main",
               "#{env} refs/ket/deployed/production",
               "#{Object.hex(sha(tag))} refs/tags/v1 peeled:#{hex}"
             ]

      assert ls_refs(["ref-prefix refs/tags/"]) == ["#{Object.hex(sha(tag))} refs/tags/v1"]

      conn = fetch([c1], ["include-tag", "done"])
      assert conn.status == 200
      assert {:ok, got} = Pack.read(packfile(conn.resp_body))
      assert MapSet.new(got, & &1.sha) == MapSet.new([tag | objs], &sha/1)
      assert progress(conn.resp_body) =~ "Enumerating objects: 4"

      # a second commit: haves negotiate (ACK + ready), only the new objects come
      {c2, objs2} = one_commit("a.txt", "two\n", [c1])
      conn = push(push_body([{c1, c2, "refs/heads/main"}], pack: pack_of(objs2)))
      assert lines(conn.resp_body, band: true) == ["unpack ok", "ok refs/heads/main"]

      conn = fetch([c2], ["have " <> hex])
      packets = lines(conn.resp_body)
      assert Enum.take(packets, 3) == ["acknowledgments", "ACK #{hex}", "ready"]
      assert {:ok, got} = Pack.read(packfile(conn.resp_body))
      assert MapSet.new(got, & &1.sha) == MapSet.new(objs2, &sha/1)

      # an unknown have: NAK and no pack yet
      conn = fetch([c2], ["have " <> String.duplicate("e", 40)])
      assert lines(conn.resp_body) == ["acknowledgments", "NAK"]

      # wants must be tips of visible refs
      conn = fetch([sha(hd(tl(objs)))], ["done"])
      assert hd(lines(conn.resp_body)) =~ "ERR not our ref"
      assert Store.ref(Store.repo(c.prj.id), "refs/heads/main").sha == c2
    end

    test "shallow fetches: deepen and deepen-since report the boundary" do
      {c1, o1} = one_commit("f", "1")
      {c2, o2} = one_commit("f", "2", [c1])
      {c3, o3} = one_commit("f", "3", [c2])
      push(push_body([{nil, c3, "refs/heads/main"}], pack: pack_of(o1 ++ o2 ++ o3)))

      conn = fetch([c3], ["deepen 1", "done"])
      packets = lines(conn.resp_body)
      assert Enum.take(packets, 2) == ["shallow-info", "shallow #{Object.hex(c3)}"]
      {:ok, got} = Pack.read(packfile(conn.resp_body))
      assert MapSet.new(got, & &1.sha) == MapSet.new(o3, &sha/1)

      # deepen by one more from that shallow clone: c3 is unshallowed, c2 becomes the boundary
      conn =
        fetch([c3], ["have #{Object.hex(c3)}", "shallow #{Object.hex(c3)}", "deepen 2", "done"])

      packets = lines(conn.resp_body)
      assert "shallow #{Object.hex(c2)}" in packets
      assert "unshallow #{Object.hex(c3)}" in packets
      {:ok, got} = Pack.read(packfile(conn.resp_body))

      assert MapSet.new(got, & &1.sha) ==
               MapSet.new(o2, &sha/1) |> MapSet.difference(MapSet.new(o3, &sha/1))

      # deepen-relative counts from the client's shallow commits: the same answer as deepen 2
      conn =
        fetch([c3], [
          "have #{Object.hex(c3)}",
          "shallow #{Object.hex(c3)}",
          "deepen 1",
          "deepen-relative",
          "done"
        ])

      packets = lines(conn.resp_body)
      assert "shallow #{Object.hex(c2)}" in packets and "unshallow #{Object.hex(c3)}" in packets

      conn = fetch([c3], ["deepen-not refs/heads/x", "done"])
      assert hd(lines(conn.resp_body)) =~ "ERR unsupported fetch argument deepen-not"
    end

    test "deltas and thin packs: OFS_DELTA in the pack, REF_DELTA against a stored blob" do
      {c1, objs} = one_commit("big.txt", "line one\n")
      push(push_body([{nil, c1, "refs/heads/main"}], pack: pack_of(objs)))

      text2 = "line one\nline two\n"
      b2 = blob(text2)
      t2 = tree([{"100644", "big.txt", sha(b2)}])
      cm2 = commit(sha(t2), [c1], "two\n")
      e_commit = whole(cm2)
      e_tree = whole(t2)
      # thin: the base blob "line one\n" is only on the server
      e_blob = ref_delta(sha(blob("line one\n")), append_delta("line one\n", "line two\n"))
      t3_text = text2 <> "three\n"
      e_blob3 = ofs_delta(byte_size(e_blob), append_delta(text2, "three\n"))
      p = pack([e_commit, e_tree, e_blob, e_blob3])
      conn = push(push_body([{c1, sha(cm2), "refs/heads/main"}], pack: p))
      assert lines(conn.resp_body, band: true) == ["unpack ok", "ok refs/heads/main"]
      assert {:ok, :blob, ^text2} = Store.body(c1_project(), sha(b2))
      # the unreachable third blob was not stored
      assert Store.existing(c1_project(), [Object.sha(:blob, t3_text)]) == MapSet.new()
    end

    test "rejections: fsck, missing objects, env and Ket refs, push options, atomic, non-fast-forward" do
      bad_tree = {:tree, IO.iodata_to_binary(["100644 .git", 0, sha(blob("x"))])}
      bad = commit(sha(bad_tree), [], "evil\n")

      conn =
        push(
          push_body([{nil, sha(bad), "refs/heads/main"}],
            pack: pack_of([bad, bad_tree, blob("x")])
          )
        )

      assert ["unpack invalid object " <> _, "ng refs/heads/main unpacker error"] =
               lines(conn.resp_body, band: true)

      {c1, objs} = one_commit("a", "a")
      conn = push(push_body([{nil, c1, "refs/heads/main"}], pack: pack_of(tl(objs))))

      assert lines(conn.resp_body, band: true) == [
               "unpack ok",
               "ng refs/heads/main missing necessary objects"
             ]

      conn =
        push(
          push_body(
            [
              {nil, c1, "refs/heads/main"},
              {nil, c1, "refs/heads/env/staging"},
              {nil, c1, "refs/ket/deployed/production"}
            ],
            pack: pack_of(objs)
          )
        )

      assert lines(conn.resp_body, band: true) == [
               "unpack ok",
               "ok refs/heads/main",
               "ng refs/heads/env/staging env branches are created with their environment",
               "ng refs/ket/deployed/production refs/ket/* is managed by Ket"
             ]

      conn = push(push_body([{nil, c1, "refs/heads/x"}], options: ["ket.nope=1"]))

      assert lines(conn.resp_body, band: true) == [
               "unpack ok",
               "ng refs/heads/x unknown push option ket.nope=1"
             ]

      conn =
        push(push_body([{nil, c1, "refs/heads/x"}], options: ["ket.message=ship it", "ci.skip"]))

      assert lines(conn.resp_body, band: true) == ["unpack ok", "ok refs/heads/x"]

      # atomic: the stale main fails, so the new branch is not created either
      conn =
        push(
          push_body([{nil, c1, "refs/heads/y"}, {nil, c1, "refs/heads/main"}],
            caps: "report-status side-band-64k atomic"
          )
        )

      assert lines(conn.resp_body, band: true) == [
               "unpack ok",
               "ng refs/heads/y atomic push failed",
               "ng refs/heads/main ref changed, fetch and retry"
             ]

      # without side-band the report is plain pkt-lines; a delete works
      conn = push(push_body([{c1, nil, "refs/heads/x"}], caps: "report-status delete-refs"))
      assert lines(conn.resp_body) == ["unpack ok", "ok refs/heads/x"]
    end

    test "objects over 64 KiB deflated live in Ket.Storage; fetch streams them; GC removes the file" do
      big = :crypto.strong_rand_bytes(100_000)
      {c1, objs} = one_commit("big.bin", big)
      conn = push(push_body([{nil, c1, "refs/heads/main"}], pack: pack_of(objs)))
      assert lines(conn.resp_body, band: true) == ["unpack ok", "ok refs/heads/main"]

      pid = c1_project()
      b = Object.sha(:blob, big)
      %{^b => row} = Store.rows(pid, [b])
      assert row.data == nil and row.storage_key == "git-objects/#{pid}/#{Object.hex(b)}"

      {:ok, got} = Pack.read(packfile(fetch([c1], ["done"]).resp_body))
      assert Enum.any?(got, &(&1.sha == b))

      # unreachable once main is force-pushed to an unrelated commit (the client decides forcing)
      {c2, objs2} = one_commit("small", "s")
      conn = push(push_body([{c1, c2, "refs/heads/main"}], pack: pack_of(objs2)))
      assert lines(conn.resp_body, band: true) == ["unpack ok", "ok refs/heads/main"]

      repo = Store.repo(pid)
      Repo.delete_all(from(l in RefLog, where: l.repo_id == ^repo.id))
      later = DateTime.add(DateTime.utc_now(), 2 * 86_400, :second)
      assert GC.collect(repo, now: later) >= 1
      assert {:error, _} = Ket.Storage.get(row.storage_key)
    end

    test "limits: object count, pack size, gzip bodies" do
      Application.put_env(:ket, KetWeb.Git, max_objects: 2, max_pack_bytes: 4096)
      {c1, objs} = one_commit("a", "a")
      conn = push(push_body([{nil, c1, "refs/heads/main"}], pack: pack_of(objs)))
      assert ["unpack pack has 3 objects, limit 2", _] = lines(conn.resp_body, band: true)

      big = pack_of([blob(:crypto.strong_rand_bytes(2 * 1024 * 1024))])
      assert push(push_body([{nil, c1, "refs/heads/main"}], pack: big)).status == 413

      body =
        IO.iodata_to_binary([
          PktLine.line("command=ls-refs"),
          PktLine.delim(),
          PktLine.line("unborn"),
          PktLine.line("symrefs"),
          PktLine.flush()
        ])

      conn =
        req(:post, "/acme/app.git/git-upload-pack", :zlib.gzip(body), [
          dev(),
          @v2,
          {"content-encoding", "gzip"}
        ])

      assert hd(lines(conn.resp_body)) == "unborn HEAD symref-target:refs/heads/main"
    end
  end

  defp c1_project do
    {:ok, _org, project} = Ket.Git.lookup("acme", "app")
    project.id
  end

  # --- the real git client ----------------------------------------------------------------------------------------

  describe "git interop" do
    @describetag :git_interop

    setup c do
      bandit =
        start_supervised!(
          {Bandit,
           plug: KetWeb.PathDispatch,
           port: 0,
           ip: :loopback,
           startup_log: false,
           thousand_island_options: [shutdown_timeout: 100]}
        )

      {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
      home = Path.join(c.root, "home")
      File.mkdir_p!(home)

      env = [
        {"HOME", home},
        {"GIT_CONFIG_NOSYSTEM", "1"},
        {"GIT_TERMINAL_PROMPT", "0"},
        {"GIT_AUTHOR_NAME", "Ada"},
        {"GIT_AUTHOR_EMAIL", "ada@example.com"},
        {"GIT_COMMITTER_NAME", "Ada"},
        {"GIT_COMMITTER_EMAIL", "ada@example.com"}
      ]

      url =
        "http://dev%40example.com:#{URI.encode(@pw, &URI.char_unreserved?/1)}@127.0.0.1:#{port}/acme/app.git"

      %{env: env, url: url, port: port}
    end

    defp git(c, dir, args) do
      System.cmd("git", ["-c", "init.defaultBranch=main", "-c", "protocol.version=2" | args],
        cd: dir,
        env: c.env,
        stderr_to_stdout: true
      )
    end

    defp git!(c, dir, args) do
      {out, code} = git(c, dir, args)
      assert code == 0, "git #{Enum.join(args, " ")} failed:\n#{out}"
      out
    end

    defp work(c, name) do
      dir = Path.join(c.root, name)
      File.mkdir_p!(dir)
      git!(c, dir, ["init", "-q"])
      dir
    end

    defp commit_file(c, dir, path, text) do
      File.mkdir_p!(Path.dirname(Path.join(dir, path)))
      File.write!(Path.join(dir, path), text)
      git!(c, dir, ["add", "-A"])
      git!(c, dir, ["commit", "-q", "-m", "change #{path}"])
      dir |> then(&git!(c, &1, ["rev-parse", "HEAD"])) |> String.trim()
    end

    test "clone of an empty repo, push, clone, fetch", c do
      empty = Path.join(c.root, "empty")
      git!(c, c.root, ["clone", "-q", c.url, empty])
      # nothing to check out: main is unborn until the first push (only the env refs exist)
      assert File.ls!(empty) == [".git"]

      a = work(c, "a")
      commit_file(c, a, "scripts/hello/index.ts", "export default {}\n")
      commit_file(c, a, "scripts/hello/script.json", ~s({"name":"hello"}\n))
      out = git!(c, a, ["push", "--progress", c.url, "main"])
      assert out =~ "Ket: stored"
      assert out =~ "[new branch]"

      b = Path.join(c.root, "b")
      git!(c, c.root, ["clone", "-q", c.url, b])
      assert File.read!(Path.join(b, "scripts/hello/index.ts")) == "export default {}\n"

      head = commit_file(c, a, "scripts/hello/index.ts", "export default { v: 2 }\n")
      git!(c, a, ["push", "-q", c.url, "main"])
      git!(c, b, ["fetch", "-q", "origin"])
      assert String.trim(git!(c, b, ["rev-parse", "origin/main"])) == head
      git!(c, b, ["fsck", "--strict"])
    end

    test "shallow clone, deepen, unshallow", c do
      a = work(c, "a")
      for i <- 1..4, do: commit_file(c, a, "f.txt", "#{i}\n")
      git!(c, a, ["push", "-q", c.url, "main"])

      s = Path.join(c.root, "s")
      git!(c, c.root, ["clone", "-q", "--depth", "1", c.url, s])
      assert String.trim(git!(c, s, ["rev-list", "--count", "HEAD"])) == "1"
      git!(c, s, ["fetch", "-q", "--deepen", "1"])
      assert String.trim(git!(c, s, ["rev-list", "--count", "HEAD"])) == "2"
      git!(c, s, ["fetch", "-q", "--unshallow"])
      assert String.trim(git!(c, s, ["rev-list", "--count", "HEAD"])) == "4"
    end

    test "atomic pushes, protected branches, force pushes, push options, tags, deletes", c do
      a = work(c, "a")
      commit_file(c, a, "f.txt", "1\n")
      git!(c, a, ["push", "-q", c.url, "main"])
      git!(c, a, ["push", "-q", c.url, "main:feature"])

      {:ok, _} =
        Ket.Ops.run(
          "git_settings.update",
          %Ket.Actor{kind: :system, id: "system", org_id: c.org.id},
          %{project_id: c.prj.id, protected: ["main"]}
        )

      git!(c, a, ["commit", "-q", "--amend", "-m", "rewritten"])
      {out, code} = git(c, a, ["push", "--atomic", "--force", c.url, "main", "main:other"])
      assert code != 0
      assert out =~ "non-fast-forward"
      refute Store.ref(Store.repo(c.prj.id), "refs/heads/other")

      # a free branch takes a force push
      git!(c, a, ["push", "-q", "--force", c.url, "main:feature"])

      git!(c, a, ["tag", "-a", "v1", "-m", "release"])
      out = git!(c, a, ["push", "-o", "ket.message=release v1", c.url, "v1"])
      assert out =~ "[new tag]"
      {out, code} = git(c, a, ["push", "-o", "ket.bogus=1", c.url, "main:third"])
      assert code != 0 and out =~ "unknown push option"

      out = git!(c, a, ["ls-remote", c.url])
      assert out =~ "refs/tags/v1^{}"
      git!(c, a, ["push", "-q", c.url, "--delete", "feature"])
      refute git!(c, a, ["ls-remote", c.url]) =~ "refs/heads/feature"
    end

    test "a push to env/production deploys; protected, it waits for a second member", c do
      a = Path.join(c.root, "a")
      git!(c, c.root, ["clone", "-q", c.url, a])
      git!(c, a, ["checkout", "-q", "-b", "work", "origin/env/production"])
      commit_file(c, a, "scripts/hello/index.ts", "// v1\n")
      out = git!(c, a, ["push", "--progress", c.url, "HEAD:env/production"])
      assert out =~ "remote: building scripts/hello ... ok"
      assert out =~ "remote: deployed scripts/hello in production"

      [env] = Tenancy.list_environments(c.prj.id)

      {:ok, _} =
        Tenancy.update_environment(env, %{settings: %{"require_approval" => ["scripts:deploy"]}})

      commit_file(c, a, "scripts/hello/index.ts", "// v2\n")
      out = git!(c, a, ["push", "-o", "ket.canary=10", c.url, "HEAD:env/production"])
      assert out =~ "remote: deploy to production waits for approval: "
      repo = Store.get_repo(c.prj.id)

      refute Store.ref(repo, "refs/heads/env/production").sha ==
               Store.ref(repo, "refs/ket/deployed/production").sha

      # an env branch moves fast-forward only, even forced
      git!(c, a, ["commit", "-q", "--amend", "-m", "rewritten"])
      {out, code} = git(c, a, ["push", "--force", c.url, "HEAD:env/production"])
      assert code != 0 and out =~ "non-fast-forward"
    end

    test "a pat as the password; bad credentials fail", c do
      token = pat(c.org, c.dev)
      url = "http://ci:#{token}@127.0.0.1:#{c.port}/acme/app.git"
      a = work(c, "a")
      commit_file(c, a, "f.txt", "1\n")
      git!(c, a, ["push", "-q", url, "main"])
      bad = "http://dev%40example.com:wrong@127.0.0.1:#{c.port}/acme/app.git"
      {out, code} = git(c, a, ["ls-remote", bad])
      assert code != 0 and out =~ "Authentication failed"
    end
  end
end
