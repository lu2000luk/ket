# Shared setup of the git budget harnesses (03 §17 R17–R19): an org, a project, a developer with a PAT, a repo of
# `scripts` script directories pushed through the real receive-pack path, and request helpers that call
# `KetWeb.PathDispatch` in process (no socket, so the numbers are Ket's own work). Loaded by advertise/push/clone.exs.
defmodule Ket.Bench.Git do
  @moduledoc false
  import Ket.GitFixture

  alias Ket.{Keys, Repo, Tenancy}
  alias Ket.Git.{Object, PktLine}
  alias Ket.Tenancy.{Member, Membership, ProjectGrant}

  def opts(extra \\ []) do
    quick? = "quick" in System.argv()

    Keyword.merge(
      [
        warmup: if(quick?, do: 0.05, else: 2),
        time: if(quick?, do: 0.2, else: 10),
        memory_time: if(quick?, do: 0, else: 1)
      ],
      extra
    )
  end

  def start! do
    :persistent_term.get({Repo, :impl}, nil) ||
      raise "set KET_APP_DB_URL so the app starts its repo"

    dir = Path.join(System.tmp_dir!(), "ket-bench-git-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: Path.join(dir, "objects"))
    suffix = System.unique_integer([:positive])
    {:ok, org} = Tenancy.create_org(%{slug: "bench-#{suffix}", name: "Bench"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})
    m = Repo.insert!(%Member{email: "bench#{suffix}@example.com"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "member"})
    Repo.insert!(%ProjectGrant{project_id: prj.id, member_id: m.id, role: "developer"})
    exp = DateTime.utc_now() |> DateTime.add(86_400) |> DateTime.truncate(:second)

    {:ok, token, _} =
      Keys.issue(%{kind: :pat, org_id: org.id, member_id: m.id, name: "bench", expires_at: exp})

    %{
      org: org,
      prj: prj,
      path: "/#{org.slug}/app.git",
      auth: "Basic " <> Base.encode64("ci:" <> token)
    }
  end

  def req(ctx, method, path, body, headers \\ []) do
    conn =
      Plug.Test.conn(method, ctx.path <> path, body)
      |> Plug.Conn.put_req_header("authorization", ctx.auth)
      |> Plug.Conn.put_req_header("git-protocol", "version=2")

    conn = Enum.reduce(headers, conn, fn {k, v}, c -> Plug.Conn.put_req_header(c, k, v) end)
    conn = KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))
    200 = conn.status
    conn.resp_body
  end

  @doc "A tree of `n` script dirs (`scripts/s<i>/index.ts` of `bytes` each; `salt` changes s1 only): `{root, objects}`."
  def scripts_tree(n, bytes, salt \\ "") do
    {entries, objs} =
      Enum.map_reduce(1..n, [], fn i, acc ->
        b =
          blob(
            "// s#{i} #{if i == 1, do: salt}\n" <> :binary.copy("x", max(bytes - 20, 0)) <> "\n"
          )

        t = tree([{"100644", "index.ts", sha(b)}])
        {{"40000", "s#{i}", sha(t)}, [b, t | acc]}
      end)

    scripts = tree(entries)
    root = tree([{"40000", "scripts", sha(scripts)}])
    {sha(root), [root, scripts | objs]}
  end

  @doc "Pushes `objects` with `commit` onto refs/heads/main (from `old`); returns the report lines."
  def push!(ctx, old, commit, objects) do
    body = push_body([{old, sha(commit), "refs/heads/main"}], pack: pack_of([commit | objects]))
    lines = lines(req(ctx, :post, "/git-receive-pack", body), band: true)
    ["unpack ok", "ok refs/heads/main"] = lines
    sha(commit)
  end

  def ls_refs_body,
    do:
      IO.iodata_to_binary([
        PktLine.line("command=ls-refs"),
        PktLine.delim(),
        PktLine.line("symrefs"),
        PktLine.line("peel"),
        PktLine.flush()
      ])

  def fetch_body(want),
    do:
      IO.iodata_to_binary([
        PktLine.line("command=fetch"),
        PktLine.delim(),
        PktLine.line("want " <> Object.hex(want)),
        PktLine.line("no-progress"),
        PktLine.line("done"),
        PktLine.flush()
      ])

  def write_stats(suite, name) do
    stats =
      Map.new(suite.scenarios, fn s ->
        st = s.run_time_data.statistics
        {s.name, %{"median_ns" => st.median, "p99_ns" => st.percentiles[99]}}
      end)

    out = System.get_env("KET_BENCH_OUT", "tmp/bench/git/#{name}.json")
    File.mkdir_p!(Path.dirname(out))
    File.write!(out, Jason.encode!(stats))
    stats
  end
end
