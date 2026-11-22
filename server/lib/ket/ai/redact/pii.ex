defmodule Ket.AI.Redact.PII do
  @moduledoc """
  The PII detectors of 04 §12.3 on text, used by the `pii` guardrail (§14; the stored-body
  logger of #79 uses `Ket.AI.Redact`):

    * `email` (regex), `phone` (E.164-ish, ≥ 9 digits), `card` (regex + Luhn), `iban` (regex + mod-97), `ssn` (US,
      area rules), `ip` (IPv4 and IPv6, checked by `:inet`), `secret` (`sk-…`, `ghp_…`, `AKIA…`, JWTs, `ket_*_`
      keys)
    * custom patterns: `:re` patterns compiled by `compile_custom/1`, run with a match limit so a pattern cannot
      spin on hostile input. They fail closed: a value over 1 MB, or one that trips the match limit, counts as a hit
      (`any?/2`) and is redacted whole (`redact/3`).

  The built-in patterns are linear on hostile input (bounded runs, lookbehind-anchored starts).

  `redact/3` replaces every hit with a placeholder (`[EMAIL_1]`, `[CARD_2]`, `[REDACTED_1]` for custom ones) that is
  stable within one request: the same value gets the same placeholder. The state's `back` map turns placeholders
  back into the values (`rehydrate/2`). Regex detection misses names and addresses: docs must not claim
  completeness (§12 Risks).
  """

  @detectors ~w(email phone card iban ssn ip secret)
  # longer, stricter shapes first: a card or SSN number would also pass as a phone number
  @order ~w(secret email card iban ssn ip phone)
  @labels %{
    "email" => "EMAIL",
    "phone" => "PHONE",
    "card" => "CARD",
    "iban" => "IBAN",
    "ssn" => "SSN",
    "ip" => "IP",
    "secret" => "SECRET",
    "custom" => "REDACTED"
  }
  @custom_max 1_048_576
  @match_limit 1_000_000

  # lookbehind: only the start of a local-part run is tried, so `aaa…a@` stays linear
  @email ~r/(?<![A-Za-z0-9._%+-])[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/
  @phone ~r/(?<![\w+])\+?\d[\d ().-]{7,18}\d(?!\w)/
  @card ~r/(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)/
  @iban ~r/\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]){11,30}\b/
  @ssn ~r/(?<!\d)(\d{3})-(\d{2})-(\d{4})(?!\d)/
  @ipv4 ~r/(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![\d.])/
  @ipv6 ~r/(?<![0-9A-Fa-f:])(?:[0-9A-Fa-f]{0,4}:){2,7}[0-9A-Fa-f]{0,4}(?![0-9A-Fa-f:])/
  @secret ~r/\b(?:sk-[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{36}|AKIA[0-9A-Z]{16}|(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}|ket_(?:sk|vk|pk|pat|sat)_[A-Za-z0-9]{16,})/

  @type state :: %{seen: %{String.t() => String.t()}, back: %{String.t() => String.t()}, n: map()}
  @type compiled :: %{detectors: [String.t()], custom: [term()]}

  @doc "The built-in detector names."
  @spec detectors() :: [String.t()]
  def detectors, do: @detectors

  @doc "A fresh redaction state (one per request)."
  @spec new() :: state()
  def new, do: %{seen: %{}, back: %{}, n: %{}}

  @doc """
  A fresh state whose numbering continues after the placeholders of `back`, so its placeholders never collide with
  them (values are not reused: a post redaction must stay redacted after `back` is rehydrated).
  """
  @spec seed(map()) :: state()
  def seed(back) do
    n =
      Enum.reduce(back, %{}, fn {p, _v}, n ->
        case Regex.run(~r/^\[([A-Z]+)_(\d+)\]$/, p) do
          [_, label, i] ->
            Map.update(n, label, String.to_integer(i), &max(&1, String.to_integer(i)))

          _ ->
            n
        end
      end)

    %{seen: %{}, back: %{}, n: n}
  end

  @doc """
  Compiles custom patterns (≤ 50, each ≤ 512 bytes) to `:re` patterns. `{:error, message}` names the first bad one.
  """
  @spec compile_custom([String.t()]) :: {:ok, [term()]} | {:error, String.t()}
  # the patterns are admin-configured (trusted per owner ruling) and bounded to 50 x 512 bytes
  # sobelow_skip ["DOS.Regex"]
  def compile_custom(patterns) when is_list(patterns) and length(patterns) <= 50 do
    Enum.reduce_while(patterns, {:ok, []}, fn
      p, {:ok, acc} when is_binary(p) and byte_size(p) in 1..512 ->
        case :re.compile(p, [:unicode]) do
          {:ok, re} -> {:cont, {:ok, [re | acc]}}
          {:error, _} -> {:halt, {:error, "pattern #{inspect(p)} does not compile"}}
        end

      p, _ ->
        {:halt, {:error, "pattern #{inspect(p)} must be a string of 1 to 512 bytes"}}
    end)
    |> case do
      {:ok, res} -> {:ok, Enum.reverse(res)}
      e -> e
    end
  end

  def compile_custom(_), do: {:error, "patterns is a list of at most 50 strings"}

  @doc "Every hit in `text`: `[{detector, value}]` (custom patterns report `custom`)."
  @spec scan(String.t(), compiled()) :: [{String.t(), String.t()}]
  def scan(text, c) do
    builtin = for d <- c.detectors, v <- hits(d, text), do: {d, v}
    custom = for re <- c.custom, v <- custom_values(re, text), do: {"custom", v}
    builtin ++ custom
  end

  @doc "Whether any detector hits `text`."
  @spec any?(String.t(), compiled()) :: boolean()
  def any?(text, c),
    do:
      Enum.any?(c.detectors, &(hits(&1, text) != [])) or
        Enum.any?(c.custom, &(custom_values(&1, text) != []))

  @doc "`text` with every hit replaced by its placeholder; the state remembers the mapping."
  @spec redact(String.t(), compiled(), state()) :: {String.t(), state()}
  def redact(text, c, state) do
    {text, state} =
      @order
      |> Enum.filter(&(&1 in c.detectors))
      |> Enum.reduce({text, state}, fn d, {t, s} -> replace(t, hits(d, t), d, s) end)

    Enum.reduce(c.custom, {text, state}, fn re, {t, s} ->
      replace(t, custom_values(re, t), "custom", s)
    end)
  end

  @doc "`text` with placeholders of `back` (`state.back`) turned back into the values."
  @spec rehydrate(String.t(), map()) :: String.t()
  def rehydrate(text, back) when map_size(back) == 0, do: text

  def rehydrate(text, back) do
    if String.contains?(text, "[") do
      Regex.replace(~r/\[[A-Z]+_\d+\]/, text, fn p -> Map.get(back, p, p) end)
    else
      text
    end
  end

  defp replace(text, [], _d, state), do: {text, state}

  defp replace(text, values, d, state) do
    Enum.reduce(Enum.uniq(values), {text, state}, fn v, {t, s} ->
      {p, s} = placeholder(v, d, s)
      {String.replace(t, v, p), s}
    end)
  end

  defp placeholder(v, d, s) do
    case s.seen do
      %{^v => p} ->
        {p, s}

      _ ->
        label = @labels[d]
        n = Map.get(s.n, label, 0) + 1
        p = "[#{label}_#{n}]"

        {p,
         %{
           s
           | seen: Map.put(s.seen, v, p),
             back: Map.put(s.back, p, v),
             n: Map.put(s.n, label, n)
         }}
    end
  end

  defp hits("email", t), do: if(String.contains?(t, "@"), do: matches(@email, t), else: [])
  defp hits("phone", t), do: @phone |> matches(t) |> Enum.filter(&(digits(&1) |> length() >= 9))
  defp hits("card", t), do: @card |> matches(t) |> Enum.filter(&luhn?(digits(&1)))
  defp hits("iban", t), do: @iban |> matches(t) |> Enum.filter(&iban?/1)
  defp hits("ssn", t), do: for([v, a, g, s] <- Regex.scan(@ssn, t), ssn?(a, g, s), do: v)

  defp hits("ip", t) do
    v4 = matches(@ipv4, t)

    v6 =
      if String.contains?(t, ":"),
        do:
          @ipv6
          |> matches(t)
          |> Enum.filter(&match?({:ok, _}, :inet.parse_ipv6strict_address(to_charlist(&1)))),
        else: []

    v4 ++ v6
  end

  defp hits("secret", t), do: matches(@secret, t)
  defp hits(_, _t), do: []

  defp matches(re, t), do: re |> Regex.scan(t) |> Enum.map(&hd/1)

  # fail closed: a text too large or too hard to check is one hit, the whole text
  defp custom_values(_re, t) when byte_size(t) > @custom_max, do: [t]

  defp custom_values(re, t) do
    case :re.run(t, re, [
           :global,
           :report_errors,
           {:capture, :first, :binary},
           {:match_limit, @match_limit}
         ]) do
      {:match, ms} -> ms |> List.flatten() |> Enum.reject(&(&1 == ""))
      :nomatch -> []
      {:error, _} -> if t == "", do: [], else: [t]
    end
  end

  defp digits(s), do: for(<<c <- s>>, c in ?0..?9, do: c - ?0)

  defp luhn?(ds) when length(ds) in 13..19 do
    sum =
      ds
      |> Enum.reverse()
      |> Enum.with_index()
      |> Enum.reduce(0, fn
        {d, i}, acc when rem(i, 2) == 1 -> acc + if(d * 2 > 9, do: d * 2 - 9, else: d * 2)
        {d, _}, acc -> acc + d
      end)

    rem(sum, 10) == 0
  end

  defp luhn?(_), do: false

  defp iban?(v) do
    s = String.replace(v, " ", "")
    <<head::binary-size(4), rest::binary>> = s

    n =
      for <<c <- rest <> head>>, into: "" do
        if c in ?0..?9, do: <<c>>, else: Integer.to_string(c - ?A + 10)
      end

    byte_size(s) in 15..34 and rem(String.to_integer(n), 97) == 1
  end

  defp ssn?(a, g, s),
    do: a not in ["000", "666"] and a < "900" and g != "00" and s != "0000"
end
