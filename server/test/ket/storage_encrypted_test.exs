defmodule Ket.StorageEncryptedTest do
  # 06 §5.8 object encryption at rest: the KENC STREAM format, sealing through Ket.Storage, per-env data key
  # rotation, keyring rotation (rewrap), crypto-shredding on env deletion and the presigned download of a sealed
  # object. Touches the :ket Vault env: not async.
  use Ket.RepoCase, async: false

  alias Ket.{Storage, Tenancy, Vault}
  alias Ket.Storage.{DataKeys, Encrypted}

  setup do
    {:ok, org} = Tenancy.create_org(%{slug: "acme", name: "Acme"})
    {:ok, p} = Tenancy.create_project(%{org_id: org.id, slug: "app", name: "App"})

    {:ok, env} =
      Tenancy.create_environment(%{
        project_id: p.id,
        slug: "production",
        name: "P",
        kind: :production
      })

    old = Application.get_env(:ket, Vault)
    on_exit(fn -> Application.put_env(:ket, Vault, old) end)
    scope = %{org_id: org.id, project_id: p.id, env_id: env.id}
    %{env: env, scope: scope, key: fn id -> Storage.key(scope, "exports", id, "csv") end}
  end

  defp raw(key), do: File.read!(Path.join(Storage.root(), key))

  describe "format" do
    @key :binary.copy(<<3>>, 32)

    defp sealed(plain, size),
      do: plain |> List.wrap() |> Encrypted.seal("env_x:1", @key, size) |> Enum.join()

    defp open(bin), do: Encrypted.open(bin, fn "env_x:1" -> {:ok, @key} end)

    test "round trips at every chunk boundary, the header is the documented layout" do
      for n <- [0, 1, 15, 16, 17, 31, 32, 33, 100] do
        plain = :crypto.strong_rand_bytes(n)
        bin = sealed(plain, 16)

        assert <<"KENC", 1, 7, "env_x:1", _prefix::binary-7, 16::32, body::binary>> = bin
        # ceil(n / 16) chunks (at least one), each with a 16-byte tag
        assert byte_size(body) == n + 16 * max(div(n + 15, 16), 1)
        assert open(bin) == {:ok, plain}

        streamed =
          bin
          |> :binary.bin_to_list()
          |> Enum.chunk_every(7)
          |> Enum.map(&:binary.list_to_bin/1)
          |> Encrypted.open_stream(fn _ -> {:ok, @key} end)
          |> Enum.join()

        assert streamed == plain
      end
    end

    test "each object's chunks are sealed under HMAC(data key, label || nonce prefix)" do
      bin = sealed("hello", 16)
      <<"KENC", 1, 7, "env_x:1", prefix::binary-7, 16::32, ct::binary-5, tag::binary-16>> = bin
      header = binary_part(bin, 0, 24)
      sub = :crypto.mac(:hmac, :sha256, @key, "KENC1 object key" <> prefix)
      nonce = <<prefix::binary, 0::32, 1>>

      assert :crypto.crypto_one_time_aead(:aes_256_gcm, sub, nonce, ct, header, tag, false) ==
               "hello"

      assert :crypto.crypto_one_time_aead(:aes_256_gcm, @key, nonce, ct, header, tag, false) ==
               :error
    end

    test "a stream of pieces seals like one binary" do
      plain = :crypto.strong_rand_bytes(100)
      pieces = for <<c::binary-10 <- plain>>, do: c

      assert pieces |> Encrypted.seal("env_x:1", @key, 16) |> Enum.join() |> open() ==
               {:ok, plain}
    end

    test "truncation, reordering, tampering and a wrong key fail" do
      bin = sealed(:crypto.strong_rand_bytes(64), 16)
      header = binary_part(bin, 0, 17 + 7)
      <<^header::binary, c0::binary-32, c1::binary-32, rest::binary>> = bin

      # dropped last chunk: the new last chunk was sealed as "not last"
      assert open(header <> c0 <> c1) == {:error, :invalid}
      assert open(header <> c1 <> c0 <> rest) == {:error, :invalid}
      <<b, tail::binary>> = c0
      assert open(header <> <<Bitwise.bxor(b, 1)>> <> tail <> c1 <> rest) == {:error, :invalid}
      # the header is the AAD: another chunk size or kid fails too
      assert Encrypted.open(bin, fn _ -> {:ok, :binary.copy(<<4>>, 32)} end) == {:error, :invalid}
      assert open("not sealed") == {:error, :invalid}

      assert_raise ArgumentError, fn ->
        [header <> c0 <> c1] |> Encrypted.open_stream(fn _ -> {:ok, @key} end) |> Enum.to_list()
      end
    end
  end

  test "Ket.Storage seals personal-data kinds, opens them, and leaves the rest alone", c do
    key = c.key.("exr_a")
    assert {:ok, 8} = Storage.put(key, "a,b\r\n1,2")
    stored = raw(key)
    assert <<"KENC", 1, _::binary>> = stored
    refute stored =~ "a,b"
    assert {:ok, "a,b\r\n1,2"} = Storage.get(key)
    assert {:error, :sealed} = Storage.local_path(key)
    assert {:ok, s} = Storage.stream(key)
    assert Enum.join(s) == "a,b\r\n1,2"

    # streamed puts are sealed chunk by chunk and still report the plaintext size
    big = :crypto.strong_rand_bytes(200_000)
    key2 = c.key.("exr_b")
    pieces = for <<chunk::binary-1000 <- big>>, do: chunk
    assert {:ok, 200_000} = Storage.put(key2, Stream.map(pieces, & &1))
    assert {:ok, ^big} = Storage.get(key2)

    # a kind that is not personal data stays plain
    plain_key = Storage.key(c.scope, "script-ctx", "inv_1", "json")
    assert {:ok, 2} = Storage.put(plain_key, "{}")
    assert raw(plain_key) == "{}"
    assert {:ok, _} = Storage.local_path(plain_key)

    # a plaintext object that only looks sealed (another env's kid) is returned as stored
    lookalike = "KENC" <> <<1, 7>> <> "env_y:1" <> :binary.copy(<<0>>, 11) <> "data"
    assert {:ok, _} = Storage.put(plain_key, lookalike)
    assert {:ok, ^lookalike} = Storage.get(plain_key)

    assert [%{kid: kid, state: :active}] = Storage.data_keys(c.env.id)
    assert kid == c.env.id <> ":1"
  end

  test "key rotation: new objects use the new key, old ones stay readable", c do
    k1 = c.key.("exr_1")
    {:ok, _} = Storage.put(k1, "one")
    assert {:ok, kid2} = Storage.rotate_data_key(c.env.id)
    assert kid2 == c.env.id <> ":2"
    k2 = c.key.("exr_2")
    {:ok, _} = Storage.put(k2, "two")

    assert raw(k1) =~ c.env.id <> ":1"
    assert raw(k2) =~ kid2
    assert {:ok, "one"} = Storage.get(k1)
    assert {:ok, "two"} = Storage.get(k2)

    assert [%{kid: ^kid2, state: :active}, %{state: :retired}] = Storage.data_keys(c.env.id)

    # the Op does the same, audited, needing compliance:admin
    owner = owner(c)

    assert {:ok, %{kid: kid3}} =
             Ket.Ops.run("env_data_keys.rotate", owner, %{"env_id" => c.env.id})

    assert kid3 == c.env.id <> ":3"

    assert {:ok, %{keys: [%{state: "active"}, %{state: "retired"}, %{state: "retired"}]}} =
             Ket.Ops.run("env_data_keys.list", owner, %{"env_id" => c.env.id})

    assert {:ok, "one"} = Storage.get(k1)

    # a concurrent rotate that took the same kid first: :conflict, rolled back (no raise, kid3 stays active)
    Repo.insert!(%DataKeys{
      env_id: c.env.id,
      kid: c.env.id <> ":4",
      n: 0,
      wrapped_key: <<0>>,
      wrap_kid: "none",
      state: :retired
    })

    assert {:error, :conflict} = DataKeys.rotate(c.env.id)
    assert {:ok, ^kid3, _} = DataKeys.active(c.env.id)
  end

  test "keyring rotation: rewrap moves the data keys to the new KEK without touching objects",
       c do
    k = c.key.("exr_r")
    {:ok, _} = Storage.put(k, "payload")
    before = raw(k)
    old = Application.get_env(:ket, Vault)
    [{"test", test_key}] = old[:keys]

    Application.put_env(:ket, Vault, keys: [{"k2", :binary.copy(<<8>>, 32)}, {"test", test_key}])
    assert %{rewrapped: 1, failed: 0, remaining: 0} = Storage.rewrap_data_keys(100)
    assert [%{wrap_kid: "k2"}] = Storage.data_keys(c.env.id)
    assert %{rewrapped: 0, remaining: 0} = Storage.rewrap_data_keys(100)

    # the old KEK can go: the object (unchanged bytes) still opens
    Application.put_env(:ket, Vault, keys: [{"k2", :binary.copy(<<8>>, 32)}])
    assert raw(k) == before
    assert {:ok, "payload"} = Storage.get(k)
  end

  test "deleting the environment crypto-shreds its objects", c do
    k = c.key.("exr_s")
    {:ok, _} = Storage.put(k, "personal data")
    assert {:ok, _} = Tenancy.delete_environment(c.env)

    assert {:error, :destroyed} = Storage.get(k)
    assert {:error, :destroyed} = Storage.stream(k)
    assert [%{state: :destroyed}] = Storage.data_keys(c.env.id)
    # no new key for a shredded environment
    assert {:error, :destroyed} = Storage.put(c.key.("exr_t"), "x")
    assert {:error, :destroyed} = Storage.rotate_data_key(c.env.id)
  end

  test "deleting a project shreds even environments that never sealed anything", c do
    assert {:ok, _} = Tenancy.delete_project(Tenancy.get_project(c.scope.project_id))
    assert {:error, :destroyed} = Storage.put(c.key.("exr_u"), "x")
  end

  test "the presigned download of a sealed export is opened and audited", c do
    k = c.key.("exr_d")
    body = :binary.copy("a,b\r\n", 30_000)
    {:ok, _} = Storage.put(k, body)
    {:ok, "http" <> _ = url} = Storage.presign_get(k, 60, filename: "report.csv")
    token = url |> String.split("/api/v1/objects/") |> List.last()

    plug = KetWeb.PathDispatch.init(roles: [:api])
    conn = Plug.Test.conn(:get, "/api/v1/objects/" <> token) |> KetWeb.PathDispatch.call(plug)
    assert conn.status == 200
    assert conn.resp_body == body

    assert [%{op: "read:objects.download", actor_kind: "link", resource_type: "exports"} = e] =
             Repo.all(Ket.Audit.Entry)

    assert e.org_id == c.scope.org_id and e.env_id == c.env.id
  end

  defp owner(c) do
    m = Repo.insert!(%Ket.Tenancy.Member{email: "o#{System.unique_integer([:positive])}@b.c"})
    Repo.insert!(%Ket.Tenancy.Membership{org_id: c.scope.org_id, member_id: m.id, role: "owner"})
    %Ket.Actor{kind: :member, id: m.id, org_id: c.scope.org_id, request_id: "req-1"}
  end
end
