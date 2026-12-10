defmodule Ket.Accounts.TOTP do
  @moduledoc """
  RFC 6238 time-based one-time codes (HMAC-SHA1, 6 digits, 30 s steps; what every authenticator app reads from an
  `otpauth://` URI) and the URI itself. Keys are 20 random bytes, shown base32 (RFC 4648, no padding).
  """
  import Bitwise

  @period 30
  @digits 6

  @doc "A new 160-bit key."
  @spec new_secret() :: binary()
  def new_secret, do: :crypto.strong_rand_bytes(20)

  @doc "The 30 s step of a Unix time."
  @spec step(integer()) :: integer()
  def step(unix \\ System.os_time(:second)), do: div(unix, @period)

  @doc "The code of `secret` at `step` (`digits` long, zero padded)."
  @spec code(binary(), integer(), pos_integer()) :: String.t()
  def code(secret, step, digits \\ @digits) do
    mac = :crypto.mac(:hmac, :sha, secret, <<step::64>>)
    offset = :binary.last(mac) &&& 0x0F
    <<_::binary-size(^offset), n::32, _::binary>> = mac

    (n &&& 0x7FFFFFFF)
    |> rem(Integer.pow(10, digits))
    |> Integer.to_string()
    |> String.pad_leading(digits, "0")
  end

  @doc """
  The step (`now_step`, one before or one after, for clock drift) whose code is `input` (spaces ignored), or nil.
  The caller refuses a step it already accepted (replay).
  """
  @spec match(binary(), String.t(), integer()) :: integer() | nil
  def match(secret, input, now_step) when is_binary(input) do
    input = String.replace(input, ~r/\s/, "")

    if input =~ ~r/\A\d{#{@digits}}\z/,
      do:
        Enum.find([now_step, now_step - 1, now_step + 1], fn s ->
          Plug.Crypto.secure_compare(code(secret, s), input)
        end)
  end

  def match(_secret, _input, _now_step), do: nil

  @doc "The base32 form of a key (what users type into an app without a camera)."
  @spec encode(binary()) :: String.t()
  def encode(secret), do: Base.encode32(secret, padding: false)

  @doc "The `otpauth://totp/...` URI of a key for `account` at `issuer` (the QR code's content)."
  @spec uri(binary(), String.t(), String.t()) :: String.t()
  def uri(secret, account, issuer) do
    label =
      URI.encode(issuer, &URI.char_unreserved?/1) <>
        ":" <> URI.encode(account, &URI.char_unreserved?/1)

    query =
      URI.encode_query(%{
        "secret" => encode(secret),
        "issuer" => issuer,
        "algorithm" => "SHA1",
        "digits" => @digits,
        "period" => @period
      })

    "otpauth://totp/" <> label <> "?" <> query
  end
end
