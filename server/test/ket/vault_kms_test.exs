defmodule Ket.VaultKMSTest do
  # The KMS/Vault KEK backend (01 §13, OD-25) against protocol-level fakes of HashiCorp Vault transit, AWS KMS
  # (SigV4 checked) and GCP KMS (metadata-server token), the 10 min data-key cache and the keyring -> KMS move.
  # Touches the :ket Vault env and OS env vars: not async.
  use ExUnit.Case, async: false
  # KMS failures are logged (without key material)
  @moduletag :capture_log

  alias Ket.Vault
  alias Ket.Vault.KMS

  @arn "arn:aws:kms:eu-west-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab"
  @gcp "projects/p/locations/global/keyRings/r/cryptoKeys/k"

  defmodule Fake do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @server_key :binary.copy(<<5>>, 32)

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      Agent.update(:kms_fake, &[{conn.request_path, body} | &1])

      if Agent.get(:kms_fake_fail, & &1),
        do: send_resp(conn, 500, "{}"),
        else: route(conn, conn.request_path, body)
    end

    # Vault transit
    defp route(conn, "/v1/transit/" <> action, body) do
      if get_req_header(conn, "x-vault-token") != ["vtok"] do
        send_resp(conn, 403, "{}")
      else
        b = Jason.decode!(body)

        case action do
          "encrypt/ket" ->
            json(conn, %{
              data: %{ciphertext: "vault:v2:" <> Base.encode64(x(Base.decode64!(b["plaintext"])))}
            })

          "decrypt/ket" ->
            "vault:v2:" <> ct = b["ciphertext"]
            json(conn, %{data: %{plaintext: Base.encode64(x(Base.decode64!(ct)))}})
        end
      end
    end

    # GCP metadata server and KMS
    defp route(conn, "/token", _),
      do:
        if(get_req_header(conn, "metadata-flavor") == ["Google"],
          do: json(conn, %{access_token: "gtok", expires_in: 3600}),
          else: send_resp(conn, 403, "{}")
        )

    defp route(conn, "/v1/projects/" <> rest, body) do
      true = get_req_header(conn, "authorization") == ["Bearer gtok"]
      b = Jason.decode!(body)

      cond do
        String.ends_with?(rest, ":encrypt") ->
          json(conn, %{
            name: "projects/p/locations/global/keyRings/r/cryptoKeys/k/cryptoKeyVersions/3",
            ciphertext: Base.encode64("g" <> x(Base.decode64!(b["plaintext"])))
          })

        String.ends_with?(rest, ":decrypt") ->
          "g" <> ct = Base.decode64!(b["ciphertext"])
          json(conn, %{plaintext: Base.encode64(x(ct))})
      end
    end

    # AWS KMS: the signature is recomputed from what arrived
    defp route(conn, "/", body) do
      [auth] = get_req_header(conn, "authorization")
      [date] = get_req_header(conn, "x-amz-date")

      {:ok, now} =
        NaiveDateTime.from_iso8601(
          String.replace(
            date,
            ~r/(\d{4})(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)Z/,
            "\\1-\\2-\\3T\\4:\\5:\\6"
          )
        )

      headers =
        for h <- ["content-type", "x-amz-target"], [v] = get_req_header(conn, h), do: {h, v}

      url = "http://127.0.0.1:#{conn.port}/"

      creds = %{
        access_key: "AKID",
        secret_key: "SECRET",
        token: "STOK",
        region: "eu-west-1",
        service: "kms"
      }

      {"authorization", expected} =
        List.last(
          KMS.sigv4("POST", url, headers, body, creds, DateTime.from_naive!(now, "Etc/UTC"))
        )

      b = Jason.decode!(body)

      cond do
        auth != expected ->
          send_resp(conn, 403, "{}")

        get_req_header(conn, "x-amz-target") == ["TrentService.Encrypt"] ->
          json(conn, %{
            CiphertextBlob: Base.encode64("a" <> x(Base.decode64!(b["Plaintext"]))),
            KeyId: b["KeyId"]
          })

        get_req_header(conn, "x-amz-target") == ["TrentService.Decrypt"] ->
          "a" <> ct = Base.decode64!(b["CiphertextBlob"])
          json(conn, %{Plaintext: Base.encode64(x(ct))})
      end
    end

    defp x(bin), do: :crypto.exor(bin, @server_key)

    defp json(conn, map),
      do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(map))
  end

  setup do
    old = Application.get_env(:ket, Vault)

    env =
      for k <-
            ~w(VAULT_TOKEN AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_ENDPOINT_URL_KMS),
          do: {k, System.get_env(k)}

    on_exit(fn ->
      Application.put_env(:ket, Vault, old)
      for {k, v} <- env, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    start_supervised!(%{
      id: :kms_fake,
      start: {Agent, :start_link, [fn -> [] end, [name: :kms_fake]]}
    })

    start_supervised!(%{
      id: :kms_fake_fail,
      start: {Agent, :start_link, [fn -> false end, [name: :kms_fake_fail]]}
    })

    bandit = start_supervised!({Bandit, plug: Fake, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    Vault.Cache.clear()
    %{port: port}
  end

  defp calls, do: length(Agent.get(:kms_fake, & &1))

  defp vault_env(extra),
    do: Application.put_env(:ket, Vault, [keys: [{"k1", :binary.copy(<<1>>, 32)}]] ++ extra)

  test "Vault transit: v2 envelope, kid with the key version, data keys cached", %{port: port} do
    System.put_env("VAULT_TOKEN", "vtok")
    vault_env(kms_uri: "vault+http://127.0.0.1:#{port}/transit/keys/ket")

    assert Vault.backend() == :kms
    assert {:ok, ct, "kms:vault:v2"} = Vault.encrypt("top secret", "aad")
    assert <<2, _::binary>> = ct
    refute ct =~ "top secret"
    assert calls() == 1
    # the wrap put the data key in the cache: no unwrap call
    assert Vault.decrypt(ct, "aad") == {:ok, "top secret"}
    assert calls() == 1

    Vault.Cache.clear()
    assert Vault.decrypt(ct, "aad") == {:ok, "top secret"}
    assert Vault.decrypt(ct, "aad") == {:ok, "top secret"}
    assert calls() == 2
    assert Vault.decrypt(ct, "other") == {:error, :invalid}

    # a wrong token is a KMS error, never a crash
    Vault.Cache.clear()
    System.put_env("VAULT_TOKEN", "nope")
    assert Vault.decrypt(ct, "aad") == {:error, :kms_error}
    assert Vault.encrypt("x", "a") == {:error, :kms_error}
  end

  test "AWS KMS: SigV4-signed Encrypt/Decrypt", %{port: port} do
    System.put_env("AWS_ACCESS_KEY_ID", "AKID")
    System.put_env("AWS_SECRET_ACCESS_KEY", "SECRET")
    System.put_env("AWS_SESSION_TOKEN", "STOK")
    System.put_env("AWS_ENDPOINT_URL_KMS", "http://127.0.0.1:#{port}")
    vault_env(kms_uri: "awskms://" <> @arn)

    assert {:ok, ct, "kms:aws"} = Vault.encrypt("aws secret", "aad")
    Vault.Cache.clear()
    assert Vault.decrypt(ct, "aad") == {:ok, "aws secret"}

    System.put_env("AWS_SECRET_ACCESS_KEY", "WRONG")
    Vault.Cache.clear()
    assert Vault.decrypt(ct, "aad") == {:error, :kms_error}
  end

  test "GCP KMS: metadata-server token, kid with the key version", %{port: port} do
    vault_env(
      kms_uri: "gcpkms://" <> @gcp,
      kms_endpoint: "http://127.0.0.1:#{port}",
      gcp_metadata_url: "http://127.0.0.1:#{port}/token"
    )

    assert {:ok, ct, "kms:gcp:v3"} = Vault.encrypt("gcp secret", "aad")
    Vault.Cache.clear()
    assert Vault.decrypt(ct, "aad") == {:ok, "gcp secret"}
  end

  test "keyring -> KMS: rewrap moves the data key, the old keyring entry can then go", %{
    port: port
  } do
    System.put_env("VAULT_TOKEN", "vtok")
    vault_env([])
    {:ok, ct, "k1"} = Vault.encrypt("moving", "aad")

    vault_env(kms_uri: "vault+http://127.0.0.1:#{port}/transit/keys/ket")
    refute Vault.current?("k1")
    assert Vault.current?("kms:vault:v2")
    assert Vault.decrypt(ct, "aad") == {:ok, "moving"}
    assert {:ok, re, "kms:vault:v2"} = Vault.rewrap(ct)

    Application.put_env(:ket, Vault, kms_uri: "vault+http://127.0.0.1:#{port}/transit/keys/ket")
    Vault.Cache.clear()
    assert Vault.decrypt(re, "aad") == {:ok, "moving"}
    assert Vault.decrypt(ct, "aad") == {:error, :unknown_kid}

    # KMS kids without a configured KMS are unknown, and a KMS outage fails closed
    Application.put_env(:ket, Vault, keys: [{"k1", :binary.copy(<<1>>, 32)}])
    Vault.Cache.clear()
    refute Vault.known?("kms:vault:v2")
    assert Vault.decrypt(re, "aad") == {:error, :unknown_kid}

    vault_env(kms_uri: "vault+http://127.0.0.1:#{port}/transit/keys/ket")
    Agent.update(:kms_fake_fail, fn _ -> true end)
    assert Vault.decrypt(re, "aad") == {:error, :kms_error}
  end

  test "SigV4 matches the AWS documentation example (IAM ListUsers)" do
    headers =
      KMS.sigv4(
        "GET",
        "https://iam.amazonaws.com/?Action=ListUsers&Version=2010-05-08",
        [{"content-type", "application/x-www-form-urlencoded; charset=utf-8"}],
        "",
        %{
          access_key: "AKIDEXAMPLE",
          secret_key: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY",
          token: nil,
          region: "us-east-1",
          service: "iam"
        },
        ~U[2015-08-30 12:36:00Z]
      )

    assert {"authorization",
            "AWS4-HMAC-SHA256 Credential=AKIDEXAMPLE/20150830/us-east-1/iam/aws4_request, " <>
              "SignedHeaders=content-type;host;x-amz-date, " <>
              "Signature=5d672d79c15b13162d9279b0855cfba6789a8edb4c82c400e06b5924a6f2b5d7"} =
             List.last(headers)
  end

  test "KET_KMS_URI forms; Ket.Config refuses a bad one" do
    assert {:ok,
            %KMS{provider: :aws, region: "eu-west-1", base: "https://kms.eu-west-1.amazonaws.com"}} =
             KMS.parse("awskms://" <> @arn)

    assert {:ok, %KMS{provider: :aws}} = KMS.parse("awskms://arn:aws:kms:us-east-1:1:alias/ket")
    assert {:ok, %KMS{provider: :gcp, key: @gcp}} = KMS.parse("gcpkms://" <> @gcp)

    assert {:ok,
            %KMS{
              provider: :vault,
              base: "https://vault.internal:8200",
              mount: "transit",
              name: "ket"
            }} =
             KMS.parse("vault://vault.internal:8200/transit/keys/ket")

    assert {:ok, %KMS{mount: "ns/transit", base: "http://v"}} =
             KMS.parse("vault+http://v/ns/transit/keys/k")

    for bad <- [
          "awskms://key-id",
          "gcpkms://projects/p",
          "vault://h/transit/k",
          "s3://x",
          "vault:///transit/keys/k"
        ],
        do: assert(KMS.parse(bad) == :error, bad)

    assert {:ok, c} = Ket.Config.from_env(%{"KET_KMS_URI" => "awskms://" <> @arn})
    assert c[:kms_uri] == "awskms://" <> @arn
    assert {:error, msg} = Ket.Config.from_env(%{"KET_KMS_URI" => "kms://nope"})
    assert msg =~ "KET_KMS_URI"
  end
end
