defmodule KetWeb.BackupTransferTest do
  # Backup files over presigned URLs (13 §6.6, #252): a chunked upload for restore resumes after an interrupted chunk
  # (status query, 308 + Range, 409 on a wrong offset), registers the file as `source: upload` and then downloads
  # with Range resume; a file that does not check out is refused and dropped. The app env is node-global.
  use Ket.RepoCase, async: false

  alias Ket.{Actor, Ops, Tenancy}
  alias Ket.Backups.Backup
  alias Ket.Tenancy.{Member, Membership}
  alias Ket.Test.BackupFixtures

  setup do
    prev = Application.get_env(:ket, Ket.Backups)
    staging = BackupFixtures.staging()
    Application.put_env(:ket, Ket.Backups, staging_dir: staging)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.Backups, prev),
        else: Application.delete_env(:ket, Ket.Backups)
    end)

    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    m = Repo.insert!(%Member{email: "o@b.c"})
    Repo.insert!(%Membership{org_id: org.id, member_id: m.id, role: "owner"})

    %{
      org: org.id,
      staging: staging,
      owner: %Actor{kind: :member, id: m.id, org_id: org.id, request_id: "r"}
    }
  end

  defp token(url, route), do: url |> String.split(route) |> List.last()

  defp put(token, body, range) do
    conn = Plug.Test.conn(:put, "/api/v1/uploads/" <> token, body)
    conn = if range, do: Plug.Conn.put_req_header(conn, "content-range", range), else: conn
    KetWeb.Uploads.call(conn, token)
  end

  defp get(token, range) do
    conn = Plug.Test.conn(:get, "/api/v1/objects/" <> token)
    conn = if range, do: Plug.Conn.put_req_header(conn, "range", range), else: conn
    KetWeb.Objects.call(conn, token)
  end

  defp upload_url(c) do
    assert {:ok, %{url: url, upload_id: "upl_" <> _, max_chunk_bytes: 67_108_864}} =
             Ops.run("backups.upload_url", c.owner, %{"org_id" => c.org})

    token(url, "/api/v1/uploads/")
  end

  test "a 3-chunk upload resumes after an interrupted chunk, then downloads with Range", c do
    data = File.read!(Path.join(BackupFixtures.dir(), "gzip-none.ketbak"))
    total = byte_size(data)
    t = upload_url(c)
    a = div(total, 3)
    b = 2 * a

    # nothing yet: no Range header
    conn = put(t, "", "bytes */#{total}")
    assert conn.status == 308 and Plug.Conn.get_resp_header(conn, "range") == []

    conn = put(t, binary_part(data, 0, a), "bytes 0-#{a - 1}/#{total}")
    assert conn.status == 308 and Plug.Conn.get_resp_header(conn, "range") == ["bytes=0-#{a - 1}"]

    # the second chunk breaks off after 1000 bytes
    conn = put(t, binary_part(data, a, 1000), "bytes #{a}-#{b - 1}/#{total}")
    assert conn.status == 308
    got = a + 1000

    conn = put(t, "", "bytes */#{total}")
    assert conn.status == 308 and Jason.decode!(conn.resp_body) == %{"received" => got}
    assert Plug.Conn.get_resp_header(conn, "range") == ["bytes=0-#{got - 1}"]

    # a chunk at the wrong offset is refused with the offset to resume at
    conn = put(t, binary_part(data, b, total - b), "bytes #{b}-#{total - 1}/#{total}")
    assert conn.status == 409
    assert %{"details" => %{"received" => ^got}} = Jason.decode!(conn.resp_body)

    conn = put(t, binary_part(data, got, b - got), "bytes #{got}-#{b - 1}/#{total}")
    assert conn.status == 308

    conn = put(t, binary_part(data, b, total - b), "bytes #{b}-#{total - 1}/#{total}")
    assert conn.status == 201
    assert %{"backup_id" => id, "received" => ^total} = Jason.decode!(conn.resp_body)

    assert %Backup{source: "upload", status: "ok", scope: "instance", org_id: org} =
             row = Repo.get!(Backup, id)

    assert org == c.org and row.location == id <> ".ketbak"
    assert File.read!(Path.join(c.staging, row.location)) == data

    # the link is spent: the upload's state is gone
    assert put(t, "", "bytes */#{total}").status == 404

    assert {:ok, %{url: url, size: ^total}} =
             Ops.run("backups.download", c.owner, %{"org_id" => c.org, "backup_id" => id})

    d = token(url, "/api/v1/objects/")
    whole = get(d, nil)
    assert whole.status == 200 and whole.resp_body == data
    assert Plug.Conn.get_resp_header(whole, "accept-ranges") == ["bytes"]

    part = get(d, "bytes=0-4095")
    assert part.status == 206 and part.resp_body == binary_part(data, 0, 4096)
    rest = get(d, "bytes=4096-")
    assert rest.status == 206 and part.resp_body <> rest.resp_body == data

    assert Plug.Conn.get_resp_header(rest, "content-range") == [
             "bytes 4096-#{total - 1}/#{total}"
           ]

    assert get(d, "bytes=#{total}-").status == 416
    assert get(d, "bytes=-10").resp_body == binary_part(data, total - 10, 10)
  end

  test "the minute tick deletes the files of uploads past their 24 h token", c do
    _ = upload_url(c)
    dir = Path.join(c.staging, "uploads")
    assert [_, _] = File.ls!(dir)
    assert Ket.Backups.Transfer.expire_uploads(DateTime.utc_now()) == 0
    assert Ket.Backups.Transfer.expire_uploads(DateTime.add(DateTime.utc_now(), 86_401)) == 1
    assert File.ls!(dir) == []
  end

  test "a whole-file upload that is not a backup file is refused and dropped", c do
    t = upload_url(c)
    conn = put(t, :binary.copy("x", 70_000), nil)
    assert conn.status in 400..422
    assert Repo.all(Backup) == []
    assert put(t, "", "bytes */70000").status == 404
  end
end
