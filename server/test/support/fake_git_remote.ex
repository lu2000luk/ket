defmodule Ket.Test.FakeGitRemote do
  @moduledoc """
  A smart-HTTP git host for linked-remote tests and the R20 harness (no container, Milestone B ruling): bare
  repositories under `root`, served by the real `git upload-pack --stateless-rpc` with `GIT_PROTOCOL=version=2`
  (what `git http-backend` runs), as a Plug for Bandit on 127.0.0.1 port 0.

  Plug opts: `root`, `auth` (a list of accepted `authorization` header values; none = public), `service_header`
  (prefix the advertisement with `# service=git-upload-pack` like GitHub), `notify` (a pid that gets
  `{:fake_git, method, path, authorization, body}` per request). Helpers create bare repos and commit to them
  through a work tree.
  """
  use Boundary, check: [in: false, out: false]
  @behaviour Plug

  import Plug.Conn

  alias Ket.Git.PktLine

  @impl true
  def init(opts), do: Map.new(opts)

  @impl true
  def call(conn, o) do
    auth = conn |> get_req_header("authorization") |> List.first()
    {:ok, body, conn} = read_body(conn, length: 64_000_000)
    if o[:notify], do: send(o.notify, {:fake_git, conn.method, conn.request_path, auth, body})

    if o[:auth] && auth not in o.auth,
      do:
        conn |> put_resp_header("www-authenticate", ~s(Basic realm="fake")) |> send_resp(401, ""),
      else: serve(conn, o, body)
  end

  defp serve(%{method: "GET", path_info: path} = conn, o, _body) do
    with {repo, ["info", "refs"]} <- Enum.split(path, -2),
         {:ok, dir} <- repo_dir(o, repo) do
      {out, 0} = upload_pack(["--advertise-refs", dir], nil)

      head =
        if o[:service_header],
          do: [PktLine.line("# service=git-upload-pack"), "0000"],
          else: []

      conn
      |> put_resp_content_type("application/x-git-upload-pack-advertisement", nil)
      |> send_resp(200, [head, out])
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  defp serve(%{method: "POST", path_info: path} = conn, o, body) do
    with {repo, ["git-upload-pack"]} <- Enum.split(path, -1),
         {:ok, dir} <- repo_dir(o, repo) do
      {out, 0} = upload_pack([dir], body)

      conn
      |> put_resp_content_type("application/x-git-upload-pack-result", nil)
      |> send_resp(200, out)
    else
      _ -> send_resp(conn, 404, "")
    end
  end

  defp serve(conn, _o, _body), do: send_resp(conn, 405, "")

  defp repo_dir(o, segments) do
    dir = Path.join([o.root | segments])

    if File.dir?(dir) and Enum.all?(segments, &(&1 not in ["..", "."])),
      do: {:ok, dir},
      else: :error
  end

  # stdin through a file: System.cmd cannot close a port's stdin
  defp upload_pack(args, input) do
    file = Path.join(System.tmp_dir!(), "fake-git-#{System.unique_integer([:positive])}")
    File.write!(file, input || "")

    try do
      System.cmd(
        "sh",
        ["-c", ~s(git upload-pack --stateless-rpc "$@" < "#{file}" 2>/dev/null), "sh" | args],
        env: [{"GIT_PROTOCOL", "version=2"} | env()]
      )
    after
      File.rm(file)
    end
  end

  # -- helpers ------------------------------------------------------------------------------------------------------

  @doc "The isolated git environment (no user or system config)."
  def env,
    do: [
      {"HOME", System.tmp_dir!()},
      {"GIT_CONFIG_NOSYSTEM", "1"},
      {"GIT_CONFIG_GLOBAL", "/dev/null"},
      {"GIT_TERMINAL_PROMPT", "0"},
      {"GIT_AUTHOR_NAME", "Ada"},
      {"GIT_AUTHOR_EMAIL", "ada@example.com"},
      {"GIT_COMMITTER_NAME", "Ada"},
      {"GIT_COMMITTER_EMAIL", "ada@example.com"}
    ]

  @doc "Runs git in `dir`; raises with its output on failure."
  def git!(dir, args) do
    {out, code} =
      System.cmd("git", ["-c", "init.defaultBranch=main" | args],
        cd: dir,
        env: env(),
        stderr_to_stdout: true
      )

    if code != 0, do: raise("git #{Enum.join(args, " ")} failed:\n#{out}")
    String.trim(out)
  end

  @doc "Creates bare repo `<root>/<name>` and a work tree `<root>/<name>.work` pushing to it; returns the work dir."
  def repo!(root, name) do
    bare = Path.join(root, name)
    work = bare <> ".work"
    File.mkdir_p!(bare)
    File.mkdir_p!(work)
    git!(bare, ["init", "-q", "--bare"])
    git!(work, ["init", "-q"])
    git!(work, ["remote", "add", "origin", bare])
    work
  end

  @doc "Writes `files` (path => text, nil deletes) in `work`, commits on `branch` and pushes it; returns the commit."
  def commit!(work, branch, files, message \\ "change") do
    switch(work, branch)

    for {path, text} <- files do
      full = Path.join(work, path)

      if text do
        File.mkdir_p!(Path.dirname(full))
        File.write!(full, text)
      else
        File.rm_rf!(full)
      end
    end

    git!(work, ["add", "-A"])
    git!(work, ["commit", "-q", "--allow-empty", "-m", message])
    git!(work, ["push", "-q", "-f", "origin", "HEAD:refs/heads/" <> branch])
    git!(work, ["rev-parse", "HEAD"])
  end

  defp switch(work, branch) do
    {_, born} = System.cmd("git", ["rev-parse", "--verify", "-q", "HEAD"], cd: work, env: env())

    cond do
      born != 0 -> git!(work, ["symbolic-ref", "HEAD", "refs/heads/" <> branch])
      git!(work, ["branch", "--list", branch]) != "" -> git!(work, ["checkout", "-q", branch])
      true -> git!(work, ["checkout", "-q", "-b", branch])
    end
  end

  @doc "Deletes `branch` on the bare repo behind `work`."
  def delete_branch!(work, branch),
    do: git!(work, ["push", "-q", "origin", ":refs/heads/" <> branch])
end
