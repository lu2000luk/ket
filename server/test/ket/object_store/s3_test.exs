defmodule Ket.ObjectStore.S3Test do
  # The SigV4 client against Ket.Test.FakeS3 (13 §6.2, #252) in its plain, R2 (equal parts) and HF (path style, no
  # trailing checksums, 302 to a CDN host) modes: multipart in fixed parts with the first part uploaded last, retries,
  # abort on failure, the redirect followed without Authorization, ranged reads, a resumed download and listing.
  # The app env is node-global: not async.
  use ExUnit.Case, async: false

  alias Ket.ObjectStore.S3
  alias Ket.Test.FakeS3

  @moduletag :tmp_dir

  setup do
    prev = Application.get_env(:ket, Ket.ObjectStore)

    Application.put_env(:ket, Ket.ObjectStore,
      allow_hosts: ["localhost", "127.0.0.1"],
      retry_base_ms: 1
    )

    on_exit(fn ->
      if prev,
        do: Application.put_env(:ket, Ket.ObjectStore, prev),
        else: Application.delete_env(:ket, Ket.ObjectStore)
    end)
  end

  defp fake(mode) do
    f = FakeS3.start(mode: mode, min_part: 1024)
    on_exit(fn -> FakeS3.stop(f) end)
    profile = %{plain: "s3", r2: "r2", hf: "hf"}[mode]

    s3 =
      S3.new(%{
        "profile" => profile,
        "bucket" => "ket",
        "key" => "AKTEST",
        "secret" => "secret",
        "endpoint" => f.endpoint,
        "path_style" => true,
        "prefix" => "/bk/"
      })

    {f, s3}
  end

  defp file(dir, size) do
    data = :crypto.strong_rand_bytes(size)
    path = Path.join(dir, "f-#{size}.bin")
    File.write!(path, data)
    {path, data}
  end

  defp parts(f), do: for({:upload_part, %{query: q}} <- FakeS3.log(f), do: q["partNumber"])

  for mode <- [:plain, :r2, :hf] do
    test "#{mode}: multipart in fixed parts, the first part last, then read back", %{tmp_dir: dir} do
      {f, s3} = fake(unquote(mode))
      assert s3.prefix == "bk"
      {path, data} = file(dir, 5000)
      key = S3.key(s3, "2026/12/a.ketbak")

      assert {:ok, %{size: 5000, parts: 5}} =
               S3.upload_file(s3, key, path, multipart: true, part_size: 1024)

      assert FakeS3.objects(f)["ket/bk/2026/12/a.ketbak"] == data
      assert FakeS3.uploads(f) == %{}

      numbers = parts(f)
      assert Enum.sort(numbers) == ~w(1 2 3 4 5)
      assert List.last(numbers) == "1"

      assert {:ok, ^data} = S3.get_object(s3, key)
      assert {:ok, part} = S3.get_object(s3, key, range: {10, 19})
      assert part == binary_part(data, 10, 10)
      assert {:ok, %{size: 5000}} = S3.head(s3, key)

      # no request carries aws-chunked framing or a trailing checksum (the HF gateway refuses them)
      for {_op, %{headers: h}} <- FakeS3.log(f), is_map_key(h, "x-amz-content-sha256") do
        refute String.starts_with?(h["x-amz-content-sha256"], "STREAMING-")
        refute Map.has_key?(h, "x-amz-trailer")
      end
    end
  end

  test "hf: a GetObject 302 is followed to the CDN host without Authorization", %{tmp_dir: dir} do
    {f, s3} = fake(:hf)
    assert s3.region == "us-east-1" and s3.path_style
    {path, data} = file(dir, 3000)
    assert {:ok, _} = S3.upload_file(s3, "bk/x", path)
    assert {:ok, ^data} = S3.get_object(s3, "bk/x")

    assert [%{host: "127.0.0.1", headers: h}] = for({:cdn_get, d} <- FakeS3.log(f), do: d)
    refute Map.has_key?(h, "authorization")
    refute Enum.any?(Map.keys(h), &String.starts_with?(&1, "x-amz-"))
  end

  test "transient failures are retried; a failing part aborts the upload", %{tmp_dir: dir} do
    {f, s3} = fake(:plain)
    {path, data} = file(dir, 4096)

    FakeS3.fail(f, :upload_part, 2, 503)
    FakeS3.fail(f, :complete, 1, 500)

    assert {:ok, %{parts: 4}} =
             S3.upload_file(s3, "bk/retry", path, multipart: true, part_size: 1024)

    assert FakeS3.objects(f)["ket/bk/retry"] == data
    assert length(parts(f)) == 6

    FakeS3.fail(f, :upload_part, 1000, 500)

    assert {:error, %Ket.Error{code: :upstream_error}} =
             S3.upload_file(s3, "bk/broken", path, multipart: true, part_size: 1024)

    assert Enum.any?(FakeS3.log(f), &match?({:abort, _}, &1))
    assert FakeS3.uploads(f) == %{}
    refute Map.has_key?(FakeS3.objects(f), "ket/bk/broken")

    # 403 is not retried
    FakeS3.fail(f, :put_object, 1, 403)
    before = length(FakeS3.log(f))
    assert {:error, %Ket.Error{code: :forbidden}} = S3.put_object(s3, "bk/denied", "x")
    assert length(FakeS3.log(f)) == before + 1
  end

  test "r2: a completion with unequal parts is refused", %{tmp_dir: dir} do
    {_f, s3} = fake(:r2)
    {path, _} = file(dir, 3000)
    assert {:ok, id} = S3.create_multipart(s3, "bk/uneven")
    assert {:ok, e1} = S3.upload_part(s3, "bk/uneven", id, 1, path, 0, 1024)
    assert {:ok, e2} = S3.upload_part(s3, "bk/uneven", id, 2, path, 1024, 1500)
    assert {:ok, e3} = S3.upload_part(s3, "bk/uneven", id, 3, path, 2524, 476)

    assert {:error, %Ket.Error{}} =
             S3.complete_multipart(s3, "bk/uneven", id, [{1, e1}, {2, e2}, {3, e3}])

    assert :ok = S3.abort_multipart(s3, "bk/uneven", id)
  end

  test "a download resumes from an offset with Range; list pages and a missing key", %{
    tmp_dir: dir
  } do
    {f, s3} = fake(:plain)
    data = :crypto.strong_rand_bytes(2000)
    for i <- 1..3, do: FakeS3.put(f, "ket", "bk/d#{i}.ketbak", data)
    FakeS3.put(f, "ket", "other/x", "x")

    out = Path.join(dir, "out.bin")
    File.write!(out, binary_part(data, 0, 700))
    assert {:ok, 2000} = S3.download(s3, "bk/d1.ketbak", out, offset: 700)
    assert File.read!(out) == data

    assert {:get_object, %{headers: %{"range" => "bytes=700-"}}} =
             f |> FakeS3.log() |> Enum.filter(&match?({:get_object, _}, &1)) |> List.last()

    # a store that answers the ranged GET with the whole object: the download restarts from 0
    FakeS3.ignore_range(f)
    File.write!(out, binary_part(data, 0, 700))

    assert {:error, %Ket.Error{details: %{range_ignored: true}}} =
             S3.stream(s3, "bk/d1.ketbak", 0, fn d, n -> n + byte_size(d) end, range: {700, nil})

    assert {:ok, 2000} = S3.download(s3, "bk/d1.ketbak", out, offset: 700)
    assert File.read!(out) == data

    assert {:ok, listed} = S3.list(s3, "bk/")
    assert Enum.map(listed, & &1.key) |> Enum.sort() == ~w(bk/d1.ketbak bk/d2.ketbak bk/d3.ketbak)
    assert Enum.all?(listed, &(&1.size == 2000))
    assert {:ok, [_]} = S3.list(s3, "bk/", max: 1)

    assert {:error, %Ket.Error{code: :not_found}} = S3.get_object(s3, "bk/missing")
    assert :ok = S3.delete(s3, "bk/missing")
    assert byte_size(S3.presign_get(s3, "bk/d1.ketbak", 600)) > 0
  end

  test "part sizes are fixed per upload: 64 MiB, 256 MiB for HF, doubled to stay under 9000 parts" do
    mib = 1_048_576
    assert S3.part_size(S3.new(%{"bucket" => "b"}), 10 * mib) == 64 * mib

    assert S3.part_size(S3.new(%{"profile" => "hf", "namespace" => "n", "bucket" => "b"}), mib) ==
             256 * mib

    big = 64 * mib * 9000 + 1
    assert S3.part_size(S3.new(%{"bucket" => "b"}), big) == 128 * mib
    assert S3.part_ranges(2500, 1000) == [{1, 0, 1000}, {2, 1000, 1000}, {3, 2000, 500}]
    assert S3.part_ranges(0, 1000) == [{1, 0, 0}]
  end
end
