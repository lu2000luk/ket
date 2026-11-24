defmodule Ket.VaultKMSAwsCredsTest do
  # The AWS credential chain of Ket.Vault.KMS (01 §13, #96): static env keys, web identity (IRSA, STS
  # AssumeRoleWithWebIdentity), the ECS/EKS container endpoint and the EC2 instance role over IMDSv2, against one
  # protocol-level fake; role credentials are cached and used to SigV4-sign KMS calls.
  # Touches OS env vars and the :ket Vault env: not async.
  use ExUnit.Case, async: false
  @moduletag :capture_log

  alias Ket.Vault
  alias Ket.Vault.{Cache, KMS}

  @vars ~w(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_WEB_IDENTITY_TOKEN_FILE AWS_ROLE_ARN
    AWS_ROLE_SESSION_NAME AWS_ENDPOINT_URL_STS AWS_CONTAINER_CREDENTIALS_RELATIVE_URI
    AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_CONTAINER_AUTHORIZATION_TOKEN AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE
    AWS_EC2_METADATA_DISABLED AWS_EC2_METADATA_SERVICE_ENDPOINT AWS_ENDPOINT_URL_KMS)

  defmodule Fake do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    def init(o), do: o

    def call(conn, _) do
      {:ok, body, conn} = read_body(conn)
      Agent.update(:aws_fake, &(&1 ++ [{conn.method, conn.request_path}]))
      route(conn, conn.method, conn.request_path, body)
    end

    @exp DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

    # IMDSv2
    defp route(conn, "PUT", "/latest/api/token", _) do
      if get_req_header(conn, "x-aws-ec2-metadata-token-ttl-seconds") == ["21600"],
        do: send_resp(conn, 200, "imds-token"),
        else: send_resp(conn, 400, "")
    end

    defp route(conn, "GET", "/latest/meta-data/iam/security-credentials/" <> role, _) do
      cond do
        get_req_header(conn, "x-aws-ec2-metadata-token") != ["imds-token"] ->
          send_resp(conn, 401, "")

        role == "" ->
          send_resp(conn, 200, "ket-role\n")

        role == "ket-role" ->
          json(conn, creds("IMDS"))
      end
    end

    # ECS / EKS Pod Identity container endpoint
    defp route(conn, "GET", "/v2/credentials/abc", _) do
      if get_req_header(conn, "authorization") in [[], ["ctok"]],
        do: json(conn, creds("ECS")),
        else: send_resp(conn, 401, "")
    end

    # STS AssumeRoleWithWebIdentity (XML)
    defp route(conn, "POST", "/", body) do
      q = URI.decode_query(body)

      if q["Action"] == "AssumeRoleWithWebIdentity" and q["WebIdentityToken"] == "jwt-1" and
           q["RoleArn"] == "arn:aws:iam::111122223333:role/ket" do
        send_resp(conn, 200, """
        <AssumeRoleWithWebIdentityResponse><AssumeRoleWithWebIdentityResult><Credentials>
        <AccessKeyId>ASIAWEB</AccessKeyId><SecretAccessKey>websecret</SecretAccessKey>
        <SessionToken>webtoken</SessionToken><Expiration>#{@exp}</Expiration>
        </Credentials></AssumeRoleWithWebIdentityResult></AssumeRoleWithWebIdentityResponse>
        """)
      else
        send_resp(conn, 403, "")
      end
    end

    # KMS: proves which credentials signed the call
    defp route(conn, "POST", "/kms/", body) do
      [auth] = get_req_header(conn, "authorization")
      [tok] = get_req_header(conn, "x-amz-security-token")
      "AWS4-HMAC-SHA256 Credential=" <> rest = auth
      [akid | _] = String.split(rest, "/")
      b = Jason.decode!(body)
      Agent.update(:aws_fake, &(&1 ++ [{:kms, akid, tok}]))

      case get_req_header(conn, "x-amz-target") do
        ["TrentService.Encrypt"] -> json(conn, %{CiphertextBlob: b["Plaintext"]})
        ["TrentService.Decrypt"] -> json(conn, %{Plaintext: b["CiphertextBlob"]})
      end
    end

    defp creds(tag),
      do: %{
        Code: "Success",
        AccessKeyId: "ASIA" <> tag,
        SecretAccessKey: "secret-" <> tag,
        Token: "token-" <> tag,
        Expiration: @exp
      }

    defp json(conn, map),
      do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(map))
  end

  setup do
    saved = for k <- @vars, do: {k, System.get_env(k)}
    old = Application.get_env(:ket, Vault)
    for k <- @vars, do: System.delete_env(k)

    on_exit(fn ->
      Application.put_env(:ket, Vault, old)
      for {k, v} <- saved, do: if(v, do: System.put_env(k, v), else: System.delete_env(k))
    end)

    start_supervised!(%{
      id: :aws_fake,
      start: {Agent, :start_link, [fn -> [] end, [name: :aws_fake]]}
    })

    Cache.clear()
    bandit = start_supervised!({Bandit, plug: Fake, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_, port}} = ThousandIsland.listener_info(bandit)
    base = "http://127.0.0.1:#{port}"
    Application.put_env(:ket, Vault, aws_metadata_url: base, aws_container_url: base)
    %{base: base}
  end

  defp calls, do: Agent.get(:aws_fake, & &1)

  test "static env keys win" do
    System.put_env("AWS_ACCESS_KEY_ID", "AKID")
    System.put_env("AWS_SECRET_ACCESS_KEY", "S")

    assert {:ok, %{access_key: "AKID", secret_key: "S", token: nil}} =
             KMS.aws_credentials("eu-west-1")

    assert calls() == []
  end

  test "web identity (IRSA) via STS", %{base: base} do
    file = Path.join(System.tmp_dir!(), "ket-wi-#{System.unique_integer([:positive])}")
    File.write!(file, "jwt-1\n")
    on_exit(fn -> File.rm(file) end)
    System.put_env("AWS_WEB_IDENTITY_TOKEN_FILE", file)
    System.put_env("AWS_ROLE_ARN", "arn:aws:iam::111122223333:role/ket")
    System.put_env("AWS_ENDPOINT_URL_STS", base)

    assert {:ok, %{access_key: "ASIAWEB", secret_key: "websecret", token: "webtoken"}} =
             KMS.aws_credentials("eu-west-1")
  end

  test "ECS container endpoint, with its authorization token" do
    System.put_env("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI", "/v2/credentials/abc")
    System.put_env("AWS_CONTAINER_AUTHORIZATION_TOKEN", "ctok")
    assert {:ok, %{access_key: "ASIAECS", token: "token-ECS"}} = KMS.aws_credentials("eu-west-1")
    System.put_env("AWS_CONTAINER_AUTHORIZATION_TOKEN", "wrong")
    Cache.clear()
    assert {:error, :kms_error} = KMS.aws_credentials("eu-west-1")

    # the failure is cached briefly: no second round trip to a broken endpoint
    n = length(calls())
    assert {:error, :kms_error} = KMS.aws_credentials("eu-west-1")
    assert length(calls()) == n
  end

  test "EC2 instance role over IMDSv2, cached, signs the KMS calls", %{base: base} do
    assert {:ok, %{access_key: "ASIAIMDS", secret_key: "secret-IMDS", token: "token-IMDS"}} =
             KMS.aws_credentials("eu-west-1")

    assert [
             {"PUT", "/latest/api/token"},
             {"GET", "/latest/meta-data/iam/security-credentials/"},
             {"GET", "/latest/meta-data/iam/security-credentials/ket-role"}
           ] = calls()

    # cached: no second metadata round trip
    assert {:ok, %{access_key: "ASIAIMDS"}} = KMS.aws_credentials("eu-west-1")
    assert length(calls()) == 3

    System.put_env("AWS_ENDPOINT_URL_KMS", base <> "/kms")

    Application.put_env(:ket, Vault,
      aws_metadata_url: base,
      kms_uri:
        "awskms://arn:aws:kms:eu-west-1:111122223333:key/1234abcd-12ab-34cd-56ef-1234567890ab"
    )

    assert {:ok, ct, "kms:aws"} = Vault.encrypt("secret", "aad")
    Cache.clear()
    assert {:ok, "secret"} = Vault.decrypt(ct, "aad")

    assert [{:kms, "ASIAIMDS", "token-IMDS"}, {:kms, "ASIAIMDS", "token-IMDS"}] =
             for({:kms, _, _} = k <- calls(), do: k)

    System.put_env("AWS_EC2_METADATA_DISABLED", "true")
    Cache.clear()
    assert {:error, :kms_error} = KMS.aws_credentials("eu-west-1")
  end
end
