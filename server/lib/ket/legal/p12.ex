defmodule Ket.Legal.P12 do
  @moduledoc """
  Reads a PKCS #12 file (RFC 7292: `.p12`, `.pfx`) for the seal (22 §14.5): one private key and its certificates.
  Encryption: PBES2 with PBKDF2 and AES-CBC (what OpenSSL 3 and current tools write) and the older PKCS #12 Triple DES.
  RC2 files (OpenSSL 1, old Windows exports) are refused with the commands that convert them.
  """
  import Bitwise

  alias Ket.Error
  alias Ket.Legal.DER

  @data "1.2.840.113549.1.7.1"
  @encrypted "1.2.840.113549.1.7.6"
  @key_bag "1.2.840.113549.1.12.10.1.1"
  @shrouded_bag "1.2.840.113549.1.12.10.1.2"
  @cert_bag "1.2.840.113549.1.12.10.1.3"
  @x509 "1.2.840.113549.1.9.22.1"
  @pbes2 "1.2.840.113549.1.5.13"
  @des3 "1.2.840.113549.1.12.1.3"
  @prf %{
    "1.2.840.113549.2.7" => :sha,
    "1.2.840.113549.2.9" => :sha256,
    "1.2.840.113549.2.10" => :sha384,
    "1.2.840.113549.2.11" => :sha512
  }
  @aes %{
    "2.16.840.1.101.3.4.1.2" => {:aes_128_cbc, 16},
    "2.16.840.1.101.3.4.1.22" => {:aes_192_cbc, 24},
    "2.16.840.1.101.3.4.1.42" => {:aes_256_cbc, 32}
  }
  @digests %{
    "1.3.14.3.2.26" => {:sha, 20, 64},
    "2.16.840.1.101.3.4.2.1" => {:sha256, 32, 64},
    "2.16.840.1.101.3.4.2.2" => {:sha384, 48, 128},
    "2.16.840.1.101.3.4.2.3" => {:sha512, 64, 128}
  }
  @max_iterations 10_000_000

  @doc "`{:ok, %{key: PKCS #8 DER, certs: [DER]}}` of a P12 file."
  @spec read(binary(), String.t()) ::
          {:ok, %{key: binary(), certs: [binary()]}} | {:error, Error.t()}
  def read(bin, password) do
    with {:ok, {0x30, [_version, safe | mac], _}, _} <- DER.read(bin),
         {@data, content} <- content(safe),
         :ok <- check_mac(mac, content, password),
         {:ok, {0x30, parts, _}, _} <- DER.read(content) do
      bags = Enum.flat_map(parts, &bags(&1, password))

      case {for({:key, k} <- bags, do: k), for({:cert, c} <- bags, do: c)} do
        {[key], [_ | _] = certs} -> {:ok, %{key: key, certs: certs}}
        {[], _} -> bad("it holds no private key: export the certificate together with its key")
        {_, []} -> bad("it holds no certificate: export the key together with its certificate")
        _ -> bad("it holds several private keys: export only the one that seals")
      end
    else
      {:error, %Error{}} = e -> e
      _ -> bad("it is not a P12 (PFX) file")
    end
  catch
    {:p12, why} -> bad(why)
  end

  defp bad(why), do: {:error, Error.new(:invalid_input, "the P12 file cannot be used: " <> why)}

  defp content({0x30, [type, {0xA0, [{0x04, content, _}], _}], _}),
    do: {DER.oid_text(type), content}

  defp content({0x30, [type | rest], _}), do: {DER.oid_text(type), rest}

  defp bags(part, password) do
    safe =
      case content(part) do
        {@data, content} when is_binary(content) ->
          content

        {@encrypted, [{0xA0, [{0x30, [_v, {0x30, [_type, alg, {0x80, ct, _}], _}], _}], _}]} ->
          decrypt(alg, ct, password)

        _ ->
          throw({:p12, "one of its parts is of an unknown kind"})
      end

    case DER.read(safe) do
      {:ok, {0x30, bags, _}, _} -> Enum.flat_map(bags, &bag(&1, password))
      _ -> throw({:p12, "the password is wrong"})
    end
  end

  defp bag({0x30, [type, {0xA0, [value], _} | _], _}, password) do
    case {DER.oid_text(type), value} do
      {@key_bag, {_, _, raw}} ->
        [key: raw]

      {@shrouded_bag, {0x30, [alg, {0x04, ct, _}], _}} ->
        [key: decrypt(alg, ct, password)]

      {@cert_bag, {0x30, [kind, {0xA0, [{0x04, cert, _}], _}], _}} ->
        if DER.oid_text(kind) == @x509, do: [cert: cert], else: []

      _ ->
        []
    end
  end

  defp decrypt({0x30, [alg | params], _}, ct, password) do
    {cipher, key, iv} =
      case {DER.oid_text(alg), params} do
        {@pbes2,
         [{0x30, [{0x30, [_kdf, {0x30, kdf, _}], _}, {0x30, [enc, {0x04, iv, _}], _}], _}]} ->
          {cipher, size} = @aes[DER.oid_text(enc)] || unsupported()
          {cipher, pbkdf2(kdf, size, password), iv}

        {@des3, [{0x30, [{0x04, salt, _}, n], _}]} ->
          n = iterations(n)
          sha = @digests["1.3.14.3.2.26"]
          {:des_ede3_cbc, kdf(sha, 1, password, salt, n, 24), kdf(sha, 2, password, salt, n, 8)}

        _ ->
          unsupported()
      end

    if rem(byte_size(ct), byte_size(iv)) != 0 or ct == "", do: throw({:p12, "it is damaged"})
    cipher |> :crypto.crypto_one_time(key, iv, ct, false) |> unpad(byte_size(iv))
  end

  defp unsupported,
    do:
      throw(
        {:p12,
         "it uses an encryption this server does not read (RC2 or another old one). Convert it: " <>
           "openssl pkcs12 -legacy -in old.p12 -nodes -out seal.pem && openssl pkcs12 -export -in seal.pem -out new.p12"}
      )

  defp unpad(bin, block) do
    n = :binary.last(bin)
    size = byte_size(bin) - n

    if n in 1..block and binary_part(bin, size, n) == :binary.copy(<<n>>, n),
      do: binary_part(bin, 0, size),
      else: throw({:p12, "the password is wrong"})
  end

  defp pbkdf2([{0x04, salt, _}, n | more], size, password) do
    prf =
      case List.last(more) do
        {0x30, [oid | _], _} -> @prf[DER.oid_text(oid)] || unsupported()
        _ -> :sha
      end

    :crypto.pbkdf2_hmac(prf, password, salt, iterations(n), size)
  end

  defp iterations(n) do
    n = DER.int_value(n)

    if n in 1..@max_iterations,
      do: n,
      else: throw({:p12, "its key derivation has too many rounds"})
  end

  # the check of the whole file; a newer kind (PBMAC1) is left to the padding check of the decryption
  defp check_mac(
         [{0x30, [{0x30, [{0x30, [alg | _], _}, {0x04, mac, _}], _}, {0x04, salt, _} | n], _}],
         data,
         password
       ) do
    case @digests[DER.oid_text(alg)] do
      nil ->
        :ok

      {hash, size, _} = digest ->
        n = if n == [], do: 1, else: n |> hd() |> iterations()
        key = kdf(digest, 3, password, salt, n, size)

        if :crypto.hash_equals(:crypto.mac(:hmac, hash, key, data), mac),
          do: :ok,
          else: bad("the password is wrong")
    end
  end

  defp check_mac(_none, _data, _password), do: :ok

  # RFC 7292 appendix B.2
  defp kdf({hash, u, v}, id, password, salt, n, size) do
    p = :unicode.characters_to_binary(password, :utf8, {:utf16, :big}) <> <<0, 0>>
    d = :binary.copy(<<id>>, v)

    kdf_blocks(hash, d, stretch(salt, v) <> stretch(p, v), v, n, ceil(size / u), "")
    |> binary_part(0, size)
  end

  defp kdf_blocks(_hash, _d, _i, _v, _n, 0, acc), do: acc

  defp kdf_blocks(hash, d, i, v, n, left, acc) do
    a = Enum.reduce(1..n, d <> i, fn _, x -> :crypto.hash(hash, x) end)
    b = a |> stretch(v) |> :binary.decode_unsigned()
    bits = v * 8

    i =
      for <<block::unsigned-size(^bits) <- i>>,
        into: "",
        do: <<block + b + 1 &&& (1 <<< bits) - 1::unsigned-size(bits)>>

    kdf_blocks(hash, d, i, v, n, left - 1, acc <> a)
  end

  defp stretch("", _v), do: ""

  defp stretch(bin, v) do
    size = v * ceil(byte_size(bin) / v)
    bin |> :binary.copy(ceil(size / byte_size(bin))) |> binary_part(0, size)
  end
end
