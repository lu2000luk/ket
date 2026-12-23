defmodule Ket.Legal.Seal do
  @moduledoc """
  The project's seal (22 §14.5): a PAdES B-B signature (ETSI EN 319 142-1) over the finished PDF, so readers show when
  a signed document was changed. The key is an uploaded P12's or a generated one with a self-signed certificate; it
  lives in the sealed part of `legal_settings` (`Ket.Legal.Sealed`), never in a setting an Op returns.

  `sign/3` makes the detached CMS signature (RFC 5652): signed attributes `contentType`, `messageDigest` and
  `signingCertificateV2` (RFC 5035), SHA-256, RSA or ECDSA. The signing time is the PDF dictionary's, as PAdES asks.
  """
  alias Ket.{Error, Vault}
  alias Ket.Legal.{DER, P12, Render}

  @sha256 "2.16.840.1.101.3.4.2.1"
  @data "1.2.840.113549.1.7.1"
  @rsa "1.2.840.113549.1.1.1"
  @rsa_sha256 "1.2.840.113549.1.1.11"
  @ecdsa_sha256 "1.2.840.10045.4.3.2"

  @type secret :: %{String.t() => String.t() | [String.t()]}

  @doc """
  A new RSA 3072 key with a self-signed certificate for `name`, valid `years`: `{:ok, secret, public facts}`.
  """
  @spec generate(String.t(), pos_integer()) :: {:ok, secret(), map()} | {:error, Error.t()}
  def generate(name, years) do
    with :ok <- vault() do
      key = :public_key.generate_key({:rsa, 3072, 65_537})
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      cert = self_signed(key, name, now, DateTime.shift(now, year: years))
      done(:public_key.pem_entry_encode(:RSAPrivateKey, key), [cert])
    end
  end

  @doc "The key and certificates of a P12 file, checked: the key fits a certificate that is valid now."
  @spec import(binary(), String.t()) :: {:ok, secret(), map()} | {:error, Error.t()}
  def import(p12, password) do
    with :ok <- vault(),
         {:ok, %{key: der, certs: certs}} <- P12.read(p12, password),
         entry = {:PrivateKeyInfo, der, :not_encrypted},
         {:ok, key} <- key(entry),
         {:ok, certs} <- order(key, certs) do
      done(entry, certs)
    end
  end

  # without a key service the private key would lie in the database as it is
  defp vault do
    if Vault.backend(),
      do: :ok,
      else:
        {:error,
         Error.new(
           :conflict,
           "a seal key is stored encrypted and this install has no encryption key: set KET_ENCRYPTION_KEYS " <>
             "(or a KMS) and restart, then try again"
         )}
  end

  defp key(entry) do
    case :public_key.pem_entry_decode(entry) do
      k when elem(k, 0) in [:RSAPrivateKey, :ECPrivateKey] -> {:ok, k}
      _ -> bad_key()
    end
  rescue
    _ -> bad_key()
  end

  defp bad_key,
    do:
      {:error,
       Error.new(:invalid_input, "the private key of the P12 file is not an RSA or EC key")}

  # the certificate of the key first, its issuers after it
  defp order(key, certs) do
    probe = "ket"
    sig = :public_key.sign(probe, :sha256, key)

    case Enum.split_with(certs, &fits?(&1, probe, sig)) do
      {[cert | _], rest} ->
        i = info(cert)

        if DateTime.after?(i.not_after, DateTime.utc_now()),
          do: {:ok, [cert | rest]},
          else:
            {:error,
             Error.new(
               :invalid_input,
               "the certificate in the P12 file expired on #{DateTime.to_date(i.not_after)}: upload a current one"
             )}

      _ ->
        {:error, Error.new(:invalid_input, "no certificate in the P12 file belongs to its key")}
    end
  end

  defp fits?(cert, probe, sig) do
    spki = info(cert).spki
    public = :public_key.pem_entry_decode({:SubjectPublicKeyInfo, spki, :not_encrypted})
    :public_key.verify(probe, :sha256, sig, public)
  rescue
    _ -> false
  end

  defp done(entry, [cert | _] = certs) do
    i = info(cert)

    {:ok,
     %{
       "key" => :public_key.pem_encode([entry]),
       "chain" => Enum.map(certs, &Base.encode64/1)
     },
     %{
       "subject" => i.subject,
       "issuer" => i.issuer_name,
       "not_after" => DateTime.to_iso8601(i.not_after),
       "sha256" => Render.sha256(cert),
       "self_signed" => i.issuer == i.subject_raw
     }}
  end

  @doc "Whether the seal of public facts `seal` can still sign."
  @spec valid?(map() | nil) :: boolean()
  def valid?(%{"not_after" => t}) do
    {:ok, t, _} = DateTime.from_iso8601(t)
    DateTime.after?(t, DateTime.utc_now())
  end

  def valid?(_), do: false

  @doc "Bytes the signature of `secret` needs at most."
  @spec size(secret()) :: pos_integer()
  def size(secret),
    do: Enum.sum_by(secret["chain"], &byte_size/1) + 2048

  @doc "The detached CMS signature of the bytes `parts` by `secret`."
  @spec sign(iodata(), secret()) :: binary()
  def sign(parts, secret) do
    [cert | _] = certs = Enum.map(secret["chain"], &Base.decode64!/1)
    [entry] = :public_key.pem_decode(secret["key"])
    key = :public_key.pem_entry_decode(entry)
    i = info(cert)

    attrs = [
      attr("1.2.840.113549.1.9.3", DER.oid(@data)),
      attr("1.2.840.113549.1.9.4", DER.octets(:crypto.hash(:sha256, parts))),
      # SHA-256 is the default algorithm of an ESSCertIDv2 and DER leaves defaults out
      attr(
        "1.2.840.113549.1.9.16.2.47",
        DER.seq([DER.seq([DER.seq([DER.octets(:crypto.hash(:sha256, cert))])])])
      )
    ]

    <<0x31, rest::binary>> = signed = DER.set(attrs)

    signer =
      DER.seq([
        DER.int(1),
        DER.seq([i.issuer, i.serial]),
        DER.seq([DER.oid(@sha256)]),
        # the attributes are signed as a SET and stored under context tag 0
        <<0xA0, rest::binary>>,
        algorithm(key),
        DER.octets(:public_key.sign(signed, :sha256, key))
      ])

    DER.seq([
      DER.oid("1.2.840.113549.1.7.2"),
      DER.ctx(
        0,
        DER.seq([
          DER.int(1),
          DER.set([DER.seq([DER.oid(@sha256)])]),
          DER.seq([DER.oid(@data)]),
          DER.ctx(0, Enum.sort(certs)),
          DER.set([signer])
        ])
      )
    ])
  end

  defp attr(oid, value), do: DER.seq([DER.oid(oid), DER.set([value])])

  defp algorithm(key) when elem(key, 0) == :RSAPrivateKey,
    do: DER.seq([DER.oid(@rsa), DER.null()])

  defp algorithm(_ec), do: DER.seq([DER.oid(@ecdsa_sha256)])

  # --- certificates -------------------------------------------------------------------------------------------------

  defp self_signed(key, name, from, to) do
    {:RSAPrivateKey, _, n, e, _, _, _, _, _, _, _} = key
    subject = DER.seq([DER.set([DER.seq([DER.oid("2.5.4.3"), DER.utf8(name)])])])
    alg = DER.seq([DER.oid(@rsa_sha256), DER.null()])
    public = DER.seq([DER.int(n), DER.int(e)])
    ext = fn oid, critical, value -> DER.seq([DER.oid(oid), critical, DER.octets(value)]) end

    tbs =
      DER.seq([
        DER.ctx(0, DER.int(2)),
        # positive and never zero
        DER.int(:binary.decode_unsigned(<<1, :crypto.strong_rand_bytes(15)::binary>>)),
        alg,
        subject,
        DER.seq([DER.time(from), DER.time(to)]),
        subject,
        DER.seq([DER.seq([DER.oid(@rsa), DER.null()]), DER.bits(public)]),
        DER.ctx(
          3,
          DER.seq([
            ext.("2.5.29.19", DER.bool(true), DER.seq([])),
            # digitalSignature and contentCommitment
            ext.("2.5.29.15", DER.bool(true), <<3, 2, 6, 0xC0>>),
            # a key id as RFC 7093 §2 makes it
            ext.("2.5.29.14", "", DER.octets(binary_part(:crypto.hash(:sha256, public), 0, 20)))
          ])
        )
      ])

    DER.seq([tbs, alg, DER.bits(:public_key.sign(tbs, :sha256, key))])
  end

  @doc false
  # the parts of a certificate the seal needs; names and the serial number as they are encoded
  def info(cert) do
    {:ok, {0x30, [{0x30, fields, _} | _], _}, _} = DER.read(cert)
    fields = if match?([{0xA0, _, _} | _], fields), do: tl(fields), else: fields
    [{_, _, serial}, _alg, issuer, {0x30, [_from, to], _}, subject, {_, _, spki} | _] = fields

    %{
      serial: serial,
      issuer: elem(issuer, 2),
      issuer_name: name(issuer),
      subject: name(subject),
      subject_raw: elem(subject, 2),
      not_after: DER.time_value(to),
      spki: spki
    }
  end

  # the common name, else every part
  defp name({0x30, rdns, _}) do
    parts =
      for {0x31, attrs, _} <- rdns,
          {0x30, [oid, {tag, value, _}], _} <- attrs,
          is_binary(value),
          do: {DER.oid_text(oid), text(tag, value)}

    case List.keyfind(parts, "2.5.4.3", 0) do
      {_, cn} -> cn
      nil -> Enum.map_join(parts, ", ", &elem(&1, 1))
    end
  end

  # BMPString; the others are ASCII, Latin-1 or UTF-8
  defp text(0x1E, v), do: :unicode.characters_to_binary(v, {:utf16, :big})

  defp text(_, v),
    do: if(String.valid?(v), do: v, else: :unicode.characters_to_binary(v, :latin1))
end
