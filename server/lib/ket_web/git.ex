defmodule KetWeb.Git do
  @moduledoc """
  Git smart HTTP (03 §21.5, R-18) on the public listener (`api` role), routed by `KetWeb.PathDispatch` for
  `/<org>/<project>.git/...`:

  | Request | Answer |
  |---|---|
  | `GET info/refs?service=git-upload-pack` | protocol v2 capability advertisement (`Ket.Git.UploadPack`) |
  | `POST git-upload-pack` | `ls-refs`, `fetch` |
  | `GET info/refs?service=git-receive-pack` | v0 ref advertisement (`Ket.Git.ReceivePack`) |
  | `POST git-receive-pack` | commands + pack → the `git_refs.update` Op (`Ket.Git.Apply`), `report-status` |

  Auth is HTTP Basic (`Ket.Git.Auth`): 401 with `WWW-Authenticate: Basic realm="Ket"` without valid credentials
  (or for an unknown org), 429 after 10 failures in 5 minutes per IP + username or 30 per IP. Reading needs `scripts:read`, pushing `scripts:write`
  (403 otherwise); an unknown org or project is 404 for an authenticated caller.

  Limits (`config :ket, KetWeb.Git`): `max_pack_bytes` (50 MiB, 413 above), `max_request_bytes` for upload-pack
  (8 MiB), `push_timeout_ms` (120 s from the request start), and the pack limits of `Ket.Git.Pack`
  (`max_objects` 100,000, `max_depth` 50). A push past `push_timeout_ms` is refused if its ref update has not
  started yet; one already updating refs runs to the end. Request bodies may be gzip-compressed (`content-encoding: gzip`).
  """
  import Plug.Conn

  require Logger

  alias Ket.{Error, Git, Ops}
  alias Ket.Git.{Auth, Object, PktLine, ReceivePack, UploadPack}
  alias Ket.Scripts.GitDeploy
  alias KetWeb.Plugs.ClientIP

  @defaults [
    max_pack_bytes: 50 * 1024 * 1024,
    max_request_bytes: 8 * 1024 * 1024,
    push_timeout_ms: 120_000,
    max_objects: 100_000,
    max_depth: 50
  ]

  defp config(key),
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), key, @defaults[key])

  @doc "Serves one git request; `repo_seg` is the `<project>.git` path segment, `rest` the path after it."
  @spec call(Plug.Conn.t(), String.t(), String.t(), [String.t()]) :: Plug.Conn.t()
  def call(conn, org_slug, repo_seg, rest) do
    started = System.monotonic_time(:millisecond)
    slug = binary_part(repo_seg, 0, byte_size(repo_seg) - 4)
    conn = fetch_query_params(conn)

    case {conn.method, rest, conn.query_params["service"]} do
      {"GET", ["info", "refs"], svc} when svc in ["git-upload-pack", "git-receive-pack"] ->
        with_repo(conn, org_slug, slug, svc, &info_refs(&1, &2, svc))

      {"POST", ["git-upload-pack"], _} ->
        with_repo(conn, org_slug, slug, "git-upload-pack", &upload_pack/2)

      {"POST", ["git-receive-pack"], _} ->
        with_repo(conn, org_slug, slug, "git-receive-pack", &receive_pack(&1, &2, started))

      {"GET", ["info", "refs"], _} ->
        text(conn, 403, "Ket serves smart HTTP only (git >= 2.26)\n")

      _ ->
        text(conn, 404, "not found\n")
    end
  end

  defp text(conn, status, body) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(status, body)
  end

  defp challenge(conn, body) do
    conn
    |> put_resp_header("www-authenticate", ~s(Basic realm="Ket"))
    |> text(401, body)
  end

  # credentials first (git retries with them after the 401), then the repo, then the permission: an unknown org is
  # 401 and an unknown project 404 only once authenticated, so slugs cannot be probed without credentials
  defp with_repo(conn, org_slug, slug, service, fun) do
    header = conn |> get_req_header("authorization") |> List.first()

    with {:header, true} <- {:header, header != nil},
         {:auth, %{} = org} <- {:auth, Git.lookup_org(org_slug)},
         {:auth, {:ok, actor}} <-
           {:auth, Ket.Trace.span("git.auth", fn -> Auth.authenticate(header, org, ip(conn)) end)},
         {:repo, {:ok, _org, project}} <- {:repo, Git.lookup(org_slug, slug)},
         {:perm, true} <- {:perm, allowed?(service, actor, project)} do
      actor = %{actor | request_id: request_id(conn)}
      # 13 §15.2 `git.upload_pack` / `git.receive_pack` (the deploy gates inside it)
      name = "git." <> (service |> String.replace_prefix("git-", "") |> String.replace("-", "_"))
      repo = %{actor: actor, project: project, repo: GitDeploy.repo(project.id)}
      Ket.Trace.span(name, fn -> fun.(conn, repo) end)
    else
      {:header, false} ->
        challenge(conn, "authentication required\n")

      {:repo, :error} ->
        text(conn, 404, "repository not found\n")

      {:auth, {:error, :rate_limited}} ->
        conn |> put_resp_header("retry-after", "300") |> text(429, "too many failed logins\n")

      {:auth, {:error, :password_refused}} ->
        challenge(
          conn,
          "this org requires 2FA or SSO: use a ket_pat_ or ket_sat_ key with the git surface as the password\n"
        )

      {:auth, _} ->
        challenge(conn, "invalid credentials\n")

      {:perm, false} ->
        text(
          conn,
          403,
          "#{if service == "git-receive-pack", do: "scripts:write", else: "scripts:read"} is required\n"
        )
    end
  end

  defp allowed?("git-receive-pack", actor, project), do: Git.can_write?(actor, project)
  defp allowed?(_service, actor, project), do: Git.can_read?(actor, project)

  defp ip(conn),
    do: ClientIP.ip(conn)

  defp request_id(conn),
    do: KetWeb.RequestId.id(conn) || conn |> get_req_header("x-request-id") |> List.first()

  defp v2?(conn),
    do: Enum.any?(get_req_header(conn, "git-protocol"), &String.contains?(&1, "version=2"))

  defp git_resp(conn, kind, status \\ 200) do
    conn
    |> put_resp_header("content-type", "application/x-#{kind}")
    |> put_resp_header("cache-control", "no-cache, max-age=0, must-revalidate")
    |> send_chunked(status)
  end

  defp send_all(conn, chunks) do
    Enum.reduce_while(chunks, conn, fn data, conn ->
      case chunk(conn, data) do
        {:ok, conn} -> {:cont, conn}
        {:error, _} -> {:halt, conn}
      end
    end)
  end

  @v2_only "Ket serves git protocol v2 for fetch: use git >= 2.26 or -c protocol.version=2"

  defp info_refs(conn, _ctx, "git-upload-pack") do
    body =
      if v2?(conn),
        do: UploadPack.advertise(),
        else: [
          PktLine.line("# service=git-upload-pack"),
          PktLine.flush(),
          PktLine.line("ERR " <> @v2_only)
        ]

    conn |> git_resp("git-upload-pack-advertisement") |> send_all([body])
  end

  defp info_refs(conn, ctx, "git-receive-pack") do
    refs = for r <- Git.visible_refs(ctx.actor, ctx.project, ctx.repo), do: {r.name, r.sha}
    conn |> git_resp("git-receive-pack-advertisement") |> send_all([ReceivePack.advertise(refs)])
  end

  defp upload_pack(conn, ctx) do
    with true <- v2?(conn) || {:error, Error.new(:invalid_input, @v2_only)},
         {:ok, body, conn} <- body(conn, config(:max_request_bytes)) do
      refs = Git.visible_refs(ctx.actor, ctx.project, ctx.repo)

      conn
      |> git_resp("git-upload-pack-result")
      |> send_all(UploadPack.handle(ctx.project, ctx.repo, refs, body))
    else
      {:error, %Error{} = e} -> text(conn, e.status, e.message <> "\n")
      {:error, %Error{} = e, conn} -> text(conn, e.status, e.message <> "\n")
    end
  end

  # -- push ---------------------------------------------------------------------------------------------------------

  defp receive_pack(conn, ctx, started) do
    deadline = started + config(:push_timeout_ms)

    case body(conn, config(:max_pack_bytes) + 1024 * 1024) do
      {:ok, body, conn} ->
        case ReceivePack.parse(body) do
          {:ok, req} ->
            out = run_push(conn, ctx, req, deadline)
            conn |> git_resp("git-receive-pack-result") |> send_all([out])

          {:error, reason} ->
            text(conn, 400, "malformed push: #{reason}\n")
        end

      {:error, %Error{} = e, conn} ->
        text(conn, e.status, e.message <> "\n")
    end
  end

  # indexing and the ref update run in a task bounded by the push deadline; the temp dir holds spilled objects
  # tmp is a random private temp dir
  # sobelow_skip ["Traversal.FileModule"]
  defp run_push(conn, ctx, req, deadline) do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "ket-git-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      )

    File.mkdir_p!(tmp)
    meta = [ip: ip(conn), user_agent: conn |> get_req_header("user-agent") |> List.first()]
    # 0 = ref update not started, 1 = started (runs to the end), 2 = cancelled by the deadline
    gate = :atomics.new(1, [])
    task = Task.async(fn -> push(Map.put(ctx, :gate, gate), req, deadline, tmp, meta) end)
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    try do
      case Task.yield(task, left) || stop(task, gate) do
        {:ok, out} ->
          out

        _ ->
          ReceivePack.report(
            req.caps,
            {:error, "push took too long"},
            ng_all(req, "push took too long")
          )
      end
    after
      File.rm_rf(tmp)
    end
  end

  # past the deadline: cancel a push whose ref update has not started; once it has, let it finish so the report
  # matches what happened
  defp stop(task, gate) do
    if :atomics.compare_exchange(gate, 1, 0, 2) == :ok,
      do: Task.shutdown(task, :brutal_kill),
      else: Task.yield(task, :infinity)
  end

  defp push(ctx, req, deadline, tmp, meta) do
    push!(ctx, req, deadline, tmp, meta)
  rescue
    # the exception can carry SQL: it goes to the log, never to the client
    e ->
      Logger.error("git push failed: " <> Exception.format(:error, e, __STACKTRACE__))
      ReceivePack.report(req.caps, {:error, "internal error"}, ng_all(req, "internal error"))
  end

  defp push!(ctx, req, deadline, tmp, meta) do
    limits = [
      max_objects: config(:max_objects),
      max_depth: config(:max_depth),
      deadline: deadline,
      tmp_dir: tmp
    ]

    with {:options, {:ok, options}} <- {:options, ReceivePack.push_options(req.options)},
         {:unpack, {:ok, %{objects: n, missing: missing}}} <-
           {:unpack, ReceivePack.ingest(ctx.project.id, req, limits)} do
      progress = ReceivePack.progress(req.caps, "Ket: stored #{n} new objects\n")
      {results, built, lines} = update_refs(ctx, req, options, missing, meta)

      [
        progress,
        Enum.map(built, &ReceivePack.progress(req.caps, &1 <> "\n")),
        Enum.map(lines, &ReceivePack.message(req.caps, &1 <> "\n")),
        ReceivePack.report(req.caps, :ok, results)
      ]
    else
      {:options, {:error, reason}} ->
        ReceivePack.report(req.caps, :ok, ng_all(req, reason))

      {:unpack, {:error, reason}} ->
        ReceivePack.report(req.caps, {:error, reason}, ng_all(req, "unpacker error"))
    end
  end

  defp update_refs(ctx, req, options, missing, meta) do
    atomic = "atomic" in req.caps
    {lost, cmds} = Enum.split_with(req.commands, &(&1.name in missing))

    {by_name, built} =
      if (atomic and lost != []) or cmds == [],
        do: {%{}, []},
        else: run_update(ctx, cmds, atomic, options, meta)

    # a ref left out of the update: its objects are missing, or (atomic) another ref's are
    fallback =
      if atomic and lost != [], do: "atomic push failed", else: "missing necessary objects"

    results =
      for c <- req.commands do
        reason = if c in lost, do: "missing necessary objects", else: fallback
        Map.get(by_name, c.name, %{name: c.name, status: "ng", reason: reason})
      end

    # build progress, and what each ref's update did (deploys, deploy requests): `remote:` lines
    {results, built, for(r <- results, m <- Map.get(r, :messages, []), do: m)}
  end

  defp run_update(ctx, cmds, atomic, options, meta) do
    if :atomics.compare_exchange(ctx.gate, 1, 0, 1) == :ok do
      update(ctx, cmds, atomic, options, meta)
    else
      {Map.new(cmds, &{&1.name, %{name: &1.name, status: "ng", reason: "push took too long"}}),
       []}
    end
  end

  defp update(ctx, cmds, atomic, options, meta) do
    params = %{
      project_id: ctx.project.id,
      refs: for(c <- cmds, do: %{name: c.name, old: hex(c.old), new: hex(c.new)}),
      atomic: atomic,
      force: true,
      options: options
    }

    case Ops.run("git_refs.update", ctx.actor, params, [via: :push] ++ meta) do
      {:ok, %{refs: refs, messages: built}} ->
        {Map.new(refs, &{&1.name, &1}), built}

      {:error, %Error{details: %{refs: refs}}} ->
        {Map.new(refs, &{&1.name, &1}), []}

      {:error, %Error{message: m}} ->
        {Map.new(cmds, &{&1.name, %{name: &1.name, status: "ng", reason: m}}), []}
    end
  end

  defp ng_all(req, reason),
    do: for(c <- req.commands, do: %{name: c.name, status: "ng", reason: reason})

  # the zero id stands for "absent", as on the wire
  defp hex(nil), do: Object.hex(Object.zero())
  defp hex(sha), do: Object.hex(sha)

  # -- bodies -------------------------------------------------------------------------------------------------------

  defp body(conn, max) do
    case read_all(conn, max, []) do
      {:ok, raw, conn} ->
        if get_req_header(conn, "content-encoding") == ["gzip"],
          do: gunzip(raw, max, conn),
          else: {:ok, raw, conn}

      error ->
        error
    end
  end

  defp read_all(conn, left, acc) do
    case read_body(conn,
           length: min(left + 1, 8_000_000),
           read_length: 1_000_000,
           read_timeout: 30_000
         ) do
      {:ok, data, conn} -> within(conn, left, data, acc, :ok)
      {:more, data, conn} -> within(conn, left, data, acc, :more)
      {:error, _} -> {:error, Error.new(:request_timeout, "the request body timed out"), conn}
    end
  end

  defp within(conn, left, data, _acc, _) when byte_size(data) > left,
    do: {:error, too_large(), conn}

  defp within(conn, _left, data, acc, :ok), do: {:ok, IO.iodata_to_binary([acc | data]), conn}

  defp within(conn, left, data, acc, :more),
    do: read_all(conn, left - byte_size(data), [acc | data])

  # bounded: a small gzip body must not inflate past the limit
  defp gunzip(raw, max, conn) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31)

      case gunzip_loop(z, :zlib.safeInflate(z, raw), max, [], 0, 0) do
        {:ok, data} -> {:ok, data, conn}
        {:error, e} -> {:error, e, conn}
      end
    rescue
      ErlangError -> {:error, Error.new(:invalid_input, "bad gzip body"), conn}
    after
      :zlib.close(z)
    end
  end

  defp gunzip_loop(_z, {:finished, out}, max, acc, n, _idle) do
    if n + IO.iodata_length(out) > max,
      do: {:error, too_large()},
      else: {:ok, IO.iodata_to_binary([acc | out])}
  end

  defp gunzip_loop(_z, {:continue, []}, _max, _acc, _n, 2),
    do: {:error, Error.new(:invalid_input, "truncated gzip body")}

  defp gunzip_loop(z, {:continue, out}, max, acc, n, idle) do
    n = n + IO.iodata_length(out)

    cond do
      n > max -> {:error, too_large()}
      out == [] -> gunzip_loop(z, :zlib.safeInflate(z, []), max, acc, n, idle + 1)
      true -> gunzip_loop(z, :zlib.safeInflate(z, []), max, [acc | out], n, 0)
    end
  end

  defp too_large, do: Error.new(:payload_too_large, "request body over the limit")
end
