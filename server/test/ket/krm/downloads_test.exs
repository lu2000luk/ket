defmodule Ket.Krm.DownloadsTest do
  # 26 §11.4: /krm/v1/download/<os>/<arch> and its /sha256 through the listener, `krm_downloads.list`, and that the
  # install commands name what is served. Not async: the boot config and the instance settings.
  use Ket.RepoCase, async: false

  import Plug.Conn
  import Plug.Test

  alias Ket.{Actor, Krm, Ops, Tenancy}
  alias Ket.Tenancy.{Member, Membership}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, prj} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{project_id: prj.id, slug: "prod", name: "P", kind: :custom})

    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})
    boot!(krm_dist_dir: dir)
    boot = Application.get_env(:ket, :boot, [])
    on_exit(fn -> Application.put_env(:ket, :boot, boot) end)

    %{
      env: env,
      actor: %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r1"},
      # its own client address, so the hourly limit of one test never meets another
      ip: {10, :rand.uniform(250), :rand.uniform(250), :rand.uniform(250)}
    }
  end

  defp boot!(changes) do
    old = Application.get_env(:ket, :boot, [])
    on_exit(fn -> Application.put_env(:ket, :boot, old) end)
    Application.put_env(:ket, :boot, Keyword.merge(old, changes))
  end

  defp put!(dir, platform, bin \\ "krm", body \\ "binary of #{System.unique_integer()}") do
    File.mkdir_p!(Path.join(dir, platform))
    File.write!(Path.join([dir, platform, bin]), body)
    sha(body)
  end

  defp sha(body), do: :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)

  defp fetch(c, path, headers \\ [], method \\ :get) do
    conn = %{conn(method, "/krm/v1/download/" <> path) | remote_ip: c.ip}

    headers
    |> Enum.reduce(conn, fn {k, v}, conn -> put_req_header(conn, k, v) end)
    |> KetWeb.PathDispatch.call(KetWeb.PathDispatch.init([]))
  end

  defp run(name, c, params),
    do: Ops.run(name, c.actor, Map.put(params, "env_id", c.env.id))

  defp message(conn), do: Jason.decode!(conn.resp_body)["title"]

  test "a binary with its checksum, from SHA256SUMS or hashed", c do
    sum = put!(c.tmp_dir, "linux-x86_64", "krm", "the linux binary")
    gpu = put!(c.tmp_dir, "linux-x86_64-gpu")
    win = put!(c.tmp_dir, "windows-x86_64", "krm.exe")

    conn = fetch(c, "linux/x86_64")
    assert {200, "the linux binary"} = {conn.status, conn.resp_body}
    assert [^sum] = get_resp_header(conn, "x-checksum-sha256")
    assert ["application/octet-stream"] = get_resp_header(conn, "content-type")
    assert fetch(c, "linux/x86_64/sha256").resp_body == sum <> "\n"
    assert fetch(c, "linux/x86_64", [], :head).status == 200

    # the release's own list wins, so a file damaged on the disk fails the installer's check
    File.write!(Path.join(c.tmp_dir, "SHA256SUMS"), """
    #{gpu}  krm-1.4.0-linux-x86_64-gpu
    #{sum}  krm-1.4.0-linux-x86_64
    #{win} *krm-1.4.0-windows-x86_64.exe
    """)

    File.write!(Path.join([c.tmp_dir, "linux-x86_64", "krm"]), "damaged")
    assert fetch(c, "linux/x86_64/sha256").resp_body == sum <> "\n"

    assert {:ok, %{public: true, downloads: list}} = run("krm_downloads.list", c, %{})

    assert [
             {"linux", "x86_64", "1.4.0", ^sum},
             {"windows", "x86_64", "1.4.0", ^win},
             {"linux", "x86_64-gpu", "1.4.0", ^gpu}
           ] = Enum.map(list, &{&1.os, &1.arch, &1.version, &1.sha256})

    assert Enum.all?(list, &String.ends_with?(&1.url, "/krm/v1/download/#{&1.os}/#{&1.arch}"))
  end

  test "what is not there says how to get it, and no path leaves the folder", c do
    conn = fetch(c, "macos/aarch64")
    assert conn.status == 404
    assert message(conn) =~ "macos-aarch64/krm"
    assert message(conn) =~ "KET_KRM_DIST_DIR"
    refute message(conn) =~ c.tmp_dir
    assert message(fetch(c, "plan9/x86_64")) =~ "linux/x86_64"

    File.write!(Path.join(c.tmp_dir, "krm"), "secret")
    File.mkdir_p!(Path.join(c.tmp_dir, "linux-x86_64"))

    for path <- [
          "linux/..",
          "../linux",
          "linux/x86_64%2F..%2F..",
          "linux%2F..%2F../x",
          "linux/x86_64/..",
          "linux/x86_64/krm",
          # a folder is no binary
          "linux/x86_64"
        ] do
      conn = fetch(c, path)
      assert {path, 404} == {path, conn.status}
      refute conn.resp_body =~ "secret"
    end
  end

  test "public downloads off: a token as Bearer or Basic, and the commands send it", c do
    sum = put!(c.tmp_dir, "linux-x86_64")
    {:ok, _, _} = Krm.Self.update(%{"public_downloads" => false})
    {:ok, _} = run("krm_monitors.create", c, %{"name" => "web-1"})

    {:ok, %{token: token, commands: commands}} =
      run("krm_monitors.install_commands", c, %{"monitor" => "web-1", "mint_token" => true})

    conn = fetch(c, "linux/x86_64")
    assert conn.status == 401
    assert message(conn) =~ "public_downloads"
    assert ["Basic" <> _] = get_resp_header(conn, "www-authenticate")

    for auth <- ["Bearer " <> token, "Basic " <> Base.encode64("krm:" <> token)],
        path <- ["linux/x86_64", "linux/x86_64/sha256"] do
      conn = fetch(c, path, [{"authorization", auth}])
      assert {200, [^sum]} = {conn.status, get_resp_header(conn, "x-checksum-sha256")}
    end

    assert fetch(c, "linux/x86_64", [{"authorization", "Bearer ket_krm_nope"}]).status == 401

    for %{method: "service", os: os, command: command} <- commands do
      auth =
        case os do
          "windows" -> "Authorization = 'Bearer #{token}'"
          "freebsd" -> "HTTP_AUTH=\"basic:*:krm:#{token}\""
          _ -> "echo \"Authorization: Bearer #{token}\" | curl -fsSL -H @-"
        end

      # once for the binary, once for the checksum
      assert {os, 3} == {os, length(String.split(command, auth))}
    end
  end

  test "an hourly limit per client address, apart for binaries and checksums", c do
    put!(c.tmp_dir, "linux-x86_64")
    boot!(krm_downloads_per_hour: 2)
    assert [200, 200, 429] = for(_ <- 1..3, do: fetch(c, "linux/x86_64").status)
    conn = fetch(c, "linux/x86_64")
    assert message(conn) =~ "KET_KRM_DOWNLOADS_PER_HOUR"
    assert fetch(c, "linux/x86_64/sha256").status == 200
    assert fetch(%{c | ip: {10, 255, 0, 1}}, "linux/x86_64").status == 200
  end

  test "the install commands name what is served, the image and the chart that exist", c do
    put!(c.tmp_dir, "linux-x86_64")
    {:ok, _} = run("krm_monitors.create", c, %{"name" => "web-1"})

    commands = fn ->
      {:ok, %{commands: commands}} =
        run("krm_monitors.install_commands", c, %{"monitor" => "web-1"})

      commands
    end

    by = fn list, method, os, arch ->
      Enum.find(list, &(&1.method == method and &1.os == os and &1.arch == arch))
    end

    list = commands.()

    for %{method: "service", os: os, arch: arch, command: command, note: note} <- list do
      # every URL of the command is a route: it answers, or says what is missing like the note
      for [_, path] <- Regex.scan(~r{/krm/v1/download/([\w/]+)}, command) do
        conn = fetch(c, path)

        if {os, arch} == {"linux", "x86_64"},
          do: assert({conn.status, note} == {200, nil}),
          else: assert({conn.status, note} == {404, message(conn)})
      end
    end

    docker = by.(list, "docker", "linux", nil)
    v = Krm.bundled_version()
    assert docker.command =~ "ghcr.io/<owner>/ket-krm:#{v}"
    assert docker.note =~ "KET_KRM_IMAGE"

    helm = by.(list, "helm", nil, nil)
    assert helm.command =~ "helm upgrade ket deploy/helm/ket -n ket "
    assert File.exists?(Path.expand("../../../../deploy/helm/ket/Chart.yaml", __DIR__))

    boot!(krm_dist_dir: c.tmp_dir, krm_image: "ghcr.io/acme/ket-krm")
    docker = by.(commands.(), "docker", "linux", nil)
    assert docker.command =~ "ghcr.io/acme/ket-krm:#{v}\n" and docker.note == nil

    boot!(krm_dist_dir: c.tmp_dir, krm_image: "registry:5000/krm:mine")
    assert by.(commands.(), "docker", "linux", nil).command =~ "registry:5000/krm:mine\n"
  end
end
