defmodule Ket.Vault.KMS do
  @moduledoc """
  The KMS/Vault KEK backend of `Ket.Vault` (01 §13, OD-25): a 32-byte data key is wrapped and unwrapped by an
  external key, `KET_KMS_URI`:

    * `vault://<host>[:port]/<mount>/keys/<name>` (HashiCorp Vault transit, HTTPS; `vault+http://` for a dev
      server). Token: `VAULT_TOKEN`, optional `VAULT_NAMESPACE`. Kid `kms:vault:v<key version>`.
    * `awskms://<key-arn>` (or an alias ARN). Region from the ARN; credentials `AWS_ACCESS_KEY_ID`,
      `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN`; endpoint `AWS_ENDPOINT_URL_KMS` / `AWS_ENDPOINT_URL`
      when set (requests are SigV4-signed, `sigv4/6`). Kid `kms:aws`.
    * `gcpkms://projects/<p>/locations/<l>/keyRings/<r>/cryptoKeys/<k>`. Token: `GOOGLE_OAUTH_ACCESS_TOKEN`, else
      the service-account key file in `GOOGLE_APPLICATION_CREDENTIALS` (JWT bearer grant), else the GCE/GKE
      metadata server; tokens are cached until a minute before they expire. Kid `kms:gcp:v<key version>`.

  `config :ket, Ket.Vault, kms_endpoint: "http://127.0.0.1:port"` replaces the provider's endpoint (tests, a
  private endpoint). Calls go through `Ket.Egress` to the configured host only (an operator setting, so private
  and loopback hosts are allowed), 10 s timeout. Errors are `{:error, :kms_error}`, logged without key material.

  shortcut: AWS instance-role / IRSA credentials are not fetched; pass static or session credentials in env vars
  until an install needs the role chain.
  """
  alias Ket.Vault.Cache

  require Logger

  @enforce_keys [:provider, :key]
  defstruct [:provider, :key, :base, :mount, :name, :region]

  @type t :: %__MODULE__{}

  @doc "Parses a `KET_KMS_URI`."
  @spec parse(String.t()) :: {:ok, t()} | :error
  def parse("awskms://" <> arn) do
    case String.split(arn, ":") do
      ["arn", partition, "kms", region, _acct, "key/" <> _ | _] when region != "" ->
        {:ok, aws(arn, partition, region)}

      ["arn", partition, "kms", region, _acct, "alias/" <> _ | _] when region != "" ->
        {:ok, aws(arn, partition, region)}

      _ ->
        :error
    end
  end

  def parse("gcpkms://" <> name) do
    if Regex.match?(~r{\Aprojects/[^/]+/locations/[^/]+/keyRings/[^/]+/cryptoKeys/[^/]+\z}, name),
      do: {:ok, %__MODULE__{provider: :gcp, key: name, base: "https://cloudkms.googleapis.com"}},
      else: :error
  end

  def parse("vault" <> _ = uri) do
    with %URI{scheme: scheme, host: host, port: port, path: path}
         when scheme in ["vault", "vault+http"] and is_binary(host) and host != "" <-
           URI.parse(uri),
         [_ | _] = parts <- String.split(path || "", "/", trim: true),
         [name, "keys" | mount] when mount != [] <- Enum.reverse(parts) do
      http = if scheme == "vault", do: "https", else: "http"
      port = if port in [nil, 443, 80], do: "", else: ":#{port}"

      {:ok,
       %__MODULE__{
         provider: :vault,
         key: uri,
         base: "#{http}://#{host}#{port}",
         mount: mount |> Enum.reverse() |> Enum.join("/"),
         name: name
       }}
    else
      _ -> :error
    end
  end

  def parse(_), do: :error

  defp aws(arn, partition, region) do
    domain =
      if String.starts_with?(partition, "aws-cn"), do: "amazonaws.com.cn", else: "amazonaws.com"

    %__MODULE__{
      provider: :aws,
      key: arn,
      region: region,
      base: "https://kms.#{region}.#{domain}"
    }
  end

  @doc "Wraps `dek`: `{:ok, kid, wrapped}`."
  @spec wrap(t(), binary()) :: {:ok, String.t(), binary()} | {:error, :kms_error}
  def wrap(%__MODULE__{provider: :vault} = k, dek) do
    case vault(k, "encrypt", %{plaintext: Base.encode64(dek)}) do
      {:ok, %{"data" => %{"ciphertext" => "vault:v" <> rest = ct}}} ->
        [ver | _] = String.split(rest, ":", parts: 2)
        {:ok, "kms:vault:v" <> ver, ct}

      other ->
        failed(k, "encrypt", other)
    end
  end

  def wrap(%__MODULE__{provider: :aws} = k, dek) do
    with {:ok, %{"CiphertextBlob" => b64}} <-
           aws_call(k, "Encrypt", %{"KeyId" => k.key, "Plaintext" => Base.encode64(dek)}),
         {:ok, blob} <- Base.decode64(b64) do
      {:ok, "kms:aws", blob}
    else
      other -> failed(k, "Encrypt", other)
    end
  end

  def wrap(%__MODULE__{provider: :gcp} = k, dek) do
    with {:ok, %{"ciphertext" => b64} = r} <- gcp(k, "encrypt", %{plaintext: Base.encode64(dek)}),
         {:ok, blob} <- Base.decode64(b64) do
      ver = r["name"] |> to_string() |> String.split("/") |> List.last()
      {:ok, "kms:gcp:v" <> ver, blob}
    else
      other -> failed(k, "encrypt", other)
    end
  end

  @doc "Unwraps a `wrap/2` result: `{:ok, dek}`."
  @spec unwrap(t(), binary()) :: {:ok, binary()} | {:error, :kms_error}
  def unwrap(%__MODULE__{provider: :vault} = k, ct) do
    with {:ok, %{"data" => %{"plaintext" => b64}}} <- vault(k, "decrypt", %{ciphertext: ct}),
         {:ok, dek} <- Base.decode64(b64) do
      {:ok, dek}
    else
      other -> failed(k, "decrypt", other)
    end
  end

  def unwrap(%__MODULE__{provider: :aws} = k, blob) do
    with {:ok, %{"Plaintext" => b64}} <-
           aws_call(k, "Decrypt", %{"KeyId" => k.key, "CiphertextBlob" => Base.encode64(blob)}),
         {:ok, dek} <- Base.decode64(b64) do
      {:ok, dek}
    else
      other -> failed(k, "Decrypt", other)
    end
  end

  def unwrap(%__MODULE__{provider: :gcp} = k, blob) do
    with {:ok, %{"plaintext" => b64}} <- gcp(k, "decrypt", %{ciphertext: Base.encode64(blob)}),
         {:ok, dek} <- Base.decode64(b64) do
      {:ok, dek}
    else
      other -> failed(k, "decrypt", other)
    end
  end

  # --- providers ---------------------------------------------------------------------------------------------

  defp vault(k, action, body) do
    headers =
      [{"content-type", "application/json"}, {"x-vault-token", System.get_env("VAULT_TOKEN", "")}] ++
        case System.get_env("VAULT_NAMESPACE") do
          ns when ns in [nil, ""] -> []
          ns -> [{"x-vault-namespace", ns}]
        end

    post(base(k) <> "/v1/#{k.mount}/#{action}/#{k.name}", headers, Jason.encode!(body))
  end

  defp aws_call(k, target, body) do
    url = System.get_env("AWS_ENDPOINT_URL_KMS") || System.get_env("AWS_ENDPOINT_URL") || base(k)
    url = String.trim_trailing(url, "/") <> "/"
    json = Jason.encode!(body)

    creds = %{
      access_key: System.get_env("AWS_ACCESS_KEY_ID", ""),
      secret_key: System.get_env("AWS_SECRET_ACCESS_KEY", ""),
      token: System.get_env("AWS_SESSION_TOKEN"),
      region: k.region,
      service: "kms"
    }

    headers = [
      {"content-type", "application/x-amz-json-1.1"},
      {"x-amz-target", "TrentService." <> target}
    ]

    post(url, sigv4("POST", url, headers, json, creds, DateTime.utc_now()), json)
  end

  defp gcp(k, action, body) do
    with {:ok, token} <- Cache.token(:gcp, &gcp_token/0) do
      post(
        base(k) <> "/v1/#{k.key}:#{action}",
        [{"content-type", "application/json"}, {"authorization", "Bearer " <> token}],
        Jason.encode!(body)
      )
    end
  end

  defp gcp_token do
    cond do
      t = present(System.get_env("GOOGLE_OAUTH_ACCESS_TOKEN")) -> {:ok, t, 300_000}
      f = present(System.get_env("GOOGLE_APPLICATION_CREDENTIALS")) -> service_account(f)
      true -> metadata_token()
    end
  end

  defp present(v) when v in [nil, ""], do: nil
  defp present(v), do: v

  # the credentials file is GOOGLE_APPLICATION_CREDENTIALS (operator env)
  # sobelow_skip ["Traversal.FileModule"]
  defp service_account(file) do
    with {:ok, raw} <- File.read(file),
         {:ok, %{"client_email" => iss, "private_key" => pem} = sa} <- Jason.decode(raw),
         [entry | _] <- :public_key.pem_decode(pem) do
      key = :public_key.pem_entry_decode(entry)
      aud = sa["token_uri"] || "https://oauth2.googleapis.com/token"
      now = System.os_time(:second)

      claims = %{
        iss: iss,
        scope: "https://www.googleapis.com/auth/cloudkms",
        aud: aud,
        iat: now,
        exp: now + 3600
      }

      input =
        b64url(Jason.encode!(%{alg: "RS256", typ: "JWT"})) <> "." <> b64url(Jason.encode!(claims))

      jwt = input <> "." <> b64url(:public_key.sign(input, :sha256, key))

      body =
        URI.encode_query(%{
          "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer",
          "assertion" => jwt
        })

      aud
      |> post([{"content-type", "application/x-www-form-urlencoded"}], body)
      |> token_reply()
    else
      _ -> {:error, :kms_error}
    end
  end

  defp metadata_token do
    url =
      Application.get_env(:ket, Ket.Vault, [])[:gcp_metadata_url] ||
        "http://metadata.google.internal/computeMetadata/v1/instance/service-accounts/default/token"

    url |> request("GET", [{"metadata-flavor", "Google"}], "") |> token_reply()
  end

  defp token_reply({:ok, %{"access_token" => t} = r}) when is_binary(t),
    do: {:ok, t, max((r["expires_in"] || 300) - 60, 30) * 1000}

  defp token_reply(_), do: {:error, :kms_error}

  defp b64url(bin), do: Base.url_encode64(bin, padding: false)

  defp base(k), do: Application.get_env(:ket, Ket.Vault, [])[:kms_endpoint] || k.base

  defp post(url, headers, body), do: request(url, "POST", headers, body)

  defp request(url, method, headers, body) do
    host = URI.parse(url).host

    case Ket.Egress.request(method, url, headers, body, timeout: 10_000, allow_hosts: [host]) do
      {:ok, %{status: s, body: b}} when s in 200..299 ->
        case Jason.decode(b) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _ -> {:error, {:bad_body, s}}
        end

      {:ok, %{status: s}} ->
        {:error, {:status, s}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # never the request or response body: they carry key material
  defp failed(k, action, other) do
    reason =
      case other do
        {:error, {:status, s}} -> "HTTP #{s}"
        {:error, {:bad_body, s}} -> "unexpected response (HTTP #{s})"
        {:error, r} when is_atom(r) -> Atom.to_string(r)
        _ -> "unexpected response"
      end

    Logger.error("KMS #{k.provider} #{action} failed: #{reason}")
    {:error, :kms_error}
  end

  @doc """
  AWS Signature Version 4: `headers` plus `host`, `x-amz-date`, `x-amz-security-token` (with a session token) and
  `authorization`, for `method url` with `body`. `creds`: `access_key`, `secret_key`, `token`, `region`, `service`.
  """
  @spec sigv4(String.t(), String.t(), [{String.t(), String.t()}], binary(), map(), DateTime.t()) ::
          [{String.t(), String.t()}]
  def sigv4(method, url, headers, body, creds, now) do
    uri = URI.parse(url)
    amz_date = Calendar.strftime(now, "%Y%m%dT%H%M%SZ")
    date = Calendar.strftime(now, "%Y%m%d")
    host = if uri.port in [nil, 80, 443], do: uri.host, else: "#{uri.host}:#{uri.port}"

    headers =
      headers ++
        [{"host", host}, {"x-amz-date", amz_date}] ++
        if(creds[:token], do: [{"x-amz-security-token", creds.token}], else: [])

    canon =
      headers |> Enum.map(fn {k, v} -> {String.downcase(k), String.trim(v)} end) |> Enum.sort()

    signed = Enum.map_join(canon, ";", &elem(&1, 0))

    request =
      Enum.join(
        [
          method,
          if(uri.path in [nil, ""], do: "/", else: uri.path),
          query(uri.query),
          Enum.map_join(canon, "", fn {k, v} -> "#{k}:#{v}\n" end),
          signed,
          hex(:crypto.hash(:sha256, body))
        ],
        "\n"
      )

    scope = "#{date}/#{creds.region}/#{creds.service}/aws4_request"

    to_sign =
      Enum.join(["AWS4-HMAC-SHA256", amz_date, scope, hex(:crypto.hash(:sha256, request))], "\n")

    key =
      Enum.reduce(
        [date, creds.region, creds.service, "aws4_request"],
        "AWS4" <> creds.secret_key,
        &hmac(&2, &1)
      )

    auth =
      "AWS4-HMAC-SHA256 Credential=#{creds.access_key}/#{scope}, SignedHeaders=#{signed}, " <>
        "Signature=#{hex(hmac(key, to_sign))}"

    headers ++ [{"authorization", auth}]
  end

  defp query(nil), do: ""
  defp query(""), do: ""

  defp query(q) do
    q
    |> String.split("&")
    |> Enum.map(fn pair ->
      [k | v] = String.split(pair, "=", parts: 2)
      {aws_encode(URI.decode_www_form(k)), aws_encode(URI.decode_www_form(Enum.join(v)))}
    end)
    |> Enum.sort()
    |> Enum.map_join("&", fn {k, v} -> k <> "=" <> v end)
  end

  defp aws_encode(s), do: URI.encode(s, &URI.char_unreserved?/1)

  defp hmac(key, data), do: :crypto.mac(:hmac, :sha256, key, data)
  defp hex(bin), do: Base.encode16(bin, case: :lower)
end
