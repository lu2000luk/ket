defmodule Ket.Messaging.MachineOpen do
  @moduledoc """
  Machine-open detection (22 §6.2, #420): an email open fetched by a privacy or image proxy rather than read by a
  person. An open is a machine open when

    * the provider flags it (SendGrid `sg_machine_open`, a Mailgun or Postmark machine flag where sent), or
    * it comes from Apple Mail Privacy Protection: the bare `Mozilla/5.0` user agent of the MPP proxy, or an address
      in Apple's 17.0.0.0/8, or
    * a known image proxy (Gmail `GoogleImageProxy`/`ggpht.com`, Yahoo `YahooMailProxy`, Outlook's and others in
      `@proxies`) fetched it within 2 s of the delivery: the proxy prefetched it on arrival.

  shortcut: the proxy signals are the ones publicly known on 2026-12-07 ([verify] at build time per 22 §6.2: Apple
  publishes no MPP range list, 17.0.0.0/8 is Apple's own block); update `@proxies` and the ranges when providers change
  them. Machine opens are kept and counted apart; stats exclude them from `open_rate` by default.
  """

  @prefetch_ms 2_000
  @proxies [
    "googleimageproxy",
    "ggpht.com",
    "yahoomailproxy",
    "outlook-ios",
    "ms-office",
    "bingpreview"
  ]

  @doc """
  Whether an open is a machine open. `facts`: `flag` (the provider's own verdict, boolean or nil), `user_agent`, `ip`,
  `delivered_at` and `opened_at` (`DateTime`s, either may be nil).
  """
  @spec machine?(map()) :: boolean()
  def machine?(facts) do
    ua = String.downcase(String.trim(facts[:user_agent] || ""))

    facts[:flag] == true or apple?(ua, facts[:ip]) or
      (proxy?(ua) and prefetch?(facts[:delivered_at], facts[:opened_at]))
  end

  defp apple?(ua, ip), do: ua == "mozilla/5.0" or apple_ip?(ip)

  defp apple_ip?(ip) when is_binary(ip) do
    case :inet.parse_address(String.to_charlist(String.trim(ip))) do
      {:ok, {17, _, _, _}} -> true
      _ -> false
    end
  end

  defp apple_ip?(_ip), do: false

  defp proxy?(""), do: false
  defp proxy?(ua), do: Enum.any?(@proxies, &String.contains?(ua, &1))

  defp prefetch?(%DateTime{} = delivered, %DateTime{} = opened),
    do: DateTime.diff(opened, delivered, :millisecond) in 0..@prefetch_ms

  # without a delivery time a proxy fetch counts as a prefetch
  defp prefetch?(nil, _opened), do: true
  defp prefetch?(_delivered, _opened), do: false

  @doc """
  A provider's machine flag in a callback value: true for `true`, `"true"`, `1`, and a non-empty name such as Mailgun's
  `client-info.bot` (`"apple"`, `"gmail"`); nil otherwise (`false`, `"false"`, `0`, `"0"`, `""`).
  """
  @spec flag(term()) :: true | nil
  def flag(v) when v in [true, 1], do: true

  def flag(v) when is_binary(v) do
    if String.trim(v) in ["", "false", "0"], do: nil, else: true
  end

  def flag(_v), do: nil
end
