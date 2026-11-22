defmodule Ket.AI.Redact do
  @moduledoc """
  PII redaction of stored AI bodies (04 §12.2, §12.3), off the hot path (`Ket.AI.Observe.Writer`). Detectors run on
  JSON string values only (never keys), in this order:

  | label | detector |
  |---|---|
  | `SECRET` | `ket_(sk\\|vk\\|pat\\|sat)_` keys with a valid CRC, `sk-…`, `ghp_…`, `AKIA…`, JWT `eyJ….….…` |
  | `EMAIL` | regex |
  | `IBAN` | regex + mod-97 |
  | `CARD` | 13..19 digits + Luhn |
  | `SSN` | US `ddd-dd-dddd` with the area rules (not 000, 666, 9xx; group and serial not zero) |
  | `IP` | IPv4, IPv6 |
  | `PHONE` | `+` and 9..15 digits (E.164-ish), or the `(ddd) ddd-dddd` shape |
  | custom | the env's `redact_patterns` (`Ket.AI.Settings`), values ≤ 1 MB |

  A match becomes `[LABEL_n]`, the same value the same placeholder within one state (one request/response pair).
  Every regex runs with a PCRE match limit, so a pathological value costs bounded time; a value that hits the
  limit becomes `[REDACTION_FAILED]` (fail closed). Regex PII
  detection has false negatives (names, addresses, PII split across stream deltas); it is not complete.

  `media/1` replaces binary media before redaction (§12.2, §24.8): data URLs and long base64 values under
  `data`/`b64_json`/`bytes`/`audio` become `{"$media": {mime, bytes, sha256}}`, `embedding` vectors become
  `{"$vector": {dims}}`. `mask/1` is the view without `pii:read` (OD-26): every string becomes
  `[MASKED n chars]` except structural fields (`role`, `type`, `name`, `model`, ids, finish reasons).
  """

  defstruct seen: %{}, counts: %{}, custom: []

  @type t :: %__MODULE__{seen: map(), counts: map(), custom: [{String.t(), term()}]}

  @limits [{:match_limit, 1_000_000}, {:match_limit_recursion, 100_000}]
  @custom_max 1_048_576
  @alphabet "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
  @keep ~w(role type name model id object finish_reason stop_reason status tool_call_id tool_use_id index
           media_type mime_type mimeType format)
  @media_keys ~w(data b64_json bytes audio)
  @mime_keys ~w(media_type mime_type mimeType format)

  @detectors [
    {"SECRET", ~S"\bket_(?:sk|vk|pat|sat)_[0-9A-Za-z]{36}\b", :ket_key},
    {"SECRET",
     ~S"(?<![A-Za-z0-9_\-])(?:sk-[A-Za-z0-9_\-]{20,}|ghp_[A-Za-z0-9]{36}|AKIA[0-9A-Z]{16}|eyJ[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,})",
     nil},
    {"EMAIL", ~S"[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}", nil},
    {"IBAN", ~S"\b[A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,3})?\b", :iban},
    {"CARD", ~S"(?<![\d\-])\d(?:[ \-]?\d){12,18}(?![\d\-])", :luhn},
    {"SSN", ~S"(?<![\d\-])(?!000|666|9\d\d)\d{3}-(?!00)\d{2}-(?!0000)\d{4}(?![\d\-])", nil},
    {"IP",
     ~S"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![\d.])",
     nil},
    {"IP",
     ~S"(?<![0-9A-Fa-f:])(?:(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}|(?:[0-9A-Fa-f]{1,4}:){1,6}:(?:[0-9A-Fa-f]{1,4}:){0,5}[0-9A-Fa-f]{1,4})(?![0-9A-Fa-f:])",
     nil},
    {"PHONE", ~S"\+\d[\d \-.()]{7,20}\d(?!\d)", :phone},
    {"PHONE", ~S"(?<![\d\-])\(?\d{3}\)?[ .\-]\d{3}[ .\-]\d{4}(?![\d\-])", nil}
  ]

  @doc "A fresh state with the env's compiled custom detectors (`Ket.AI.Settings.compile/1`)."
  @spec new([{String.t(), term()}]) :: t()
  def new(custom \\ []), do: %__MODULE__{custom: custom}

  @doc "`{label => count}` of the distinct values replaced so far."
  @spec summary(t()) :: %{String.t() => non_neg_integer()}
  def summary(%__MODULE__{counts: c}), do: c

  @doc "Redacts every string value of a decoded JSON term."
  @spec json(term(), t()) :: {term(), t()}
  def json(term, st), do: walk(term, st, &string/2)

  @doc "Redacts one string."
  @spec string(binary(), t()) :: {binary(), t()}
  def string(s, st) do
    {s, st} =
      Enum.reduce(detectors(), {s, st}, fn {label, mp, check}, {s, st} ->
        detect(s, st, label, mp, check)
      end)

    if byte_size(s) <= @custom_max,
      do:
        Enum.reduce(st.custom, {s, st}, fn {label, mp}, {s, st} ->
          detect(s, st, label, mp, nil)
        end),
      else: {s, st}
  end

  @doc """
  Applies `fun` (`(term, acc) -> {term, acc}`) to the JSON payload of every `data:` line of an SSE body; a payload
  that is not JSON goes through as a string. Other lines are kept.
  """
  @spec sse(binary(), acc, (term(), acc -> {term(), acc})) :: {binary(), acc} when acc: term()
  def sse(body, acc, fun) do
    {lines, acc} =
      body
      |> String.split("\n")
      |> Enum.map_reduce(acc, &sse_line(&1, &2, fun))

    {Enum.join(lines, "\n"), acc}
  end

  defp sse_line(line, acc, fun) do
    {line, cr} =
      if String.ends_with?(line, "\r"),
        do: {binary_part(line, 0, byte_size(line) - 1), "\r"},
        else: {line, ""}

    case line do
      "data:" <> rest ->
        {out, acc} = sse_data(String.trim_leading(rest, " "), acc, fun)
        {"data: " <> out <> cr, acc}

      _ ->
        {line <> cr, acc}
    end
  end

  defp sse_data(payload, acc, fun) do
    case decode(payload) do
      {:ok, term} ->
        {t, acc} = fun.(term, acc)
        {IO.iodata_to_binary(:json.encode(t)), acc}

      :error ->
        fun.(payload, acc)
    end
  end

  @doc "Replaces binary media and embedding vectors with placeholders (§12.2)."
  @spec media(term()) :: term()
  def media(%{} = m) do
    mime = Enum.find_value(@mime_keys, &(is_binary(m[&1]) && m[&1]))

    Map.new(m, fn
      {"embedding", v} when is_list(v) and length(v) >= 16 ->
        {"embedding", %{"$vector" => %{"dims" => length(v)}}}

      {k, v} when is_binary(v) ->
        {k, media_string(k, v, mime)}

      {k, v} ->
        {k, media(v)}
    end)
  end

  def media(l) when is_list(l), do: Enum.map(l, &media/1)
  def media(s) when is_binary(s), do: media_string(nil, s, nil)
  def media(v), do: v

  defp media_string(_k, "data:" <> rest = s, _mime) do
    case :binary.split(rest, ";base64,") do
      [mime, b64] when byte_size(mime) < 128 and byte_size(b64) >= 16 -> placeholder(b64, mime)
      _ -> s
    end
  end

  defp media_string(k, s, mime) when k in @media_keys and byte_size(s) >= 256 do
    if base64?(s), do: placeholder(s, mime || "application/octet-stream"), else: s
  end

  defp media_string(_k, s, _mime), do: s

  defp placeholder(b64, mime) do
    bin =
      case Base.decode64(b64, ignore: :whitespace, padding: false) do
        {:ok, b} -> b
        :error -> b64
      end

    %{
      "$media" => %{
        "mime" => mime,
        "bytes" => byte_size(bin),
        "sha256" => Base.encode16(:crypto.hash(:sha256, bin), case: :lower)
      }
    }
  end

  defp base64?(s),
    do: :re.run(s, "\\A[A-Za-z0-9+/=_\\-\\r\\n]+\\z", [{:capture, :none} | @limits]) == :match

  @doc "The masked view of a stored body for callers without `pii:read` (OD-26)."
  @spec mask(term()) :: term()
  def mask(%{} = m) do
    # a message's `name` is a participant name; a tool's `name` (no `role` beside it) stays
    keep = if Map.has_key?(m, "role"), do: List.delete(@keep, "name"), else: @keep

    Map.new(m, fn
      {"$media", v} -> {"$media", v}
      {"$vector", v} -> {"$vector", v}
      {k, v} when is_binary(v) -> if(k in keep, do: {k, v}, else: {k, mask(v)})
      {k, v} -> {k, mask(v)}
    end)
  end

  def mask(l) when is_list(l), do: Enum.map(l, &mask/1)
  def mask(s) when is_binary(s), do: "[MASKED #{String.length(s)} chars]"
  def mask(v), do: v

  @doc "Masks every `data:` payload of an SSE body."
  @spec mask_sse(binary()) :: binary()
  def mask_sse(body), do: body |> sse(nil, fn t, acc -> {mask(t), acc} end) |> elem(0)

  # --- internals ----------------------------------------------------------------------------------------------

  defp walk(%{} = m, st, fun) do
    Enum.reduce(m, {%{}, st}, fn {k, v}, {acc, st} ->
      {v, st} = walk(v, st, fun)
      {Map.put(acc, k, v), st}
    end)
  end

  defp walk(l, st, fun) when is_list(l), do: Enum.map_reduce(l, st, &walk(&1, &2, fun))
  defp walk(s, st, fun) when is_binary(s), do: fun.(s, st)
  defp walk(v, st, _fun), do: {v, st}

  defp detect(s, st, label, mp, check) do
    case :re.run(s, mp, [:global, :report_errors, {:capture, :first, :index} | @limits]) do
      {:match, ms} -> splice(s, Enum.map(ms, &hd/1), st, label, check, 0, [])
      :nomatch -> {s, st}
      {:error, _limit} -> {"[REDACTION_FAILED]", st}
    end
  rescue
    # an invalid UTF-8 value against a unicode custom pattern: that detector does not apply
    ArgumentError -> {s, st}
  end

  defp splice(s, [], st, _label, _check, pos, acc),
    do: {IO.iodata_to_binary(Enum.reverse([binary_part(s, pos, byte_size(s) - pos) | acc])), st}

  defp splice(s, [{at, len} | rest], st, label, check, pos, acc) do
    v = binary_part(s, at, len)

    if valid?(check, v) do
      {ph, st} = placeholder_for(st, label, v)
      splice(s, rest, st, label, check, at + len, [ph, binary_part(s, pos, at - pos) | acc])
    else
      splice(s, rest, st, label, check, pos, acc)
    end
  end

  defp placeholder_for(st, label, v) do
    case st.seen do
      %{{^label, ^v} => ph} ->
        {ph, st}

      _ ->
        n = Map.get(st.counts, label, 0) + 1
        ph = "[#{label}_#{n}]"

        {ph, %{st | seen: Map.put(st.seen, {label, v}, ph), counts: Map.put(st.counts, label, n)}}
    end
  end

  defp valid?(nil, _v), do: true
  defp valid?(:luhn, v), do: luhn?(digits(v))
  defp valid?(:phone, v), do: length(digits(v)) in 9..15
  defp valid?(:iban, v), do: iban?(String.replace(v, " ", ""))
  defp valid?(:ket_key, v), do: ket_key?(v)

  defp digits(v), do: for(<<c <- v>>, c in ?0..?9, do: c - ?0)

  defp luhn?(ds) when length(ds) in 13..19 do
    {sum, _} =
      ds
      |> Enum.reverse()
      |> Enum.reduce({0, false}, fn d, {sum, double} ->
        {sum + luhn_digit(d, double), not double}
      end)

    rem(sum, 10) == 0
  end

  defp luhn?(_), do: false

  defp luhn_digit(d, false), do: d
  defp luhn_digit(d, true) when d * 2 > 9, do: d * 2 - 9
  defp luhn_digit(d, true), do: d * 2

  defp iban?(<<head::binary-size(4), rest::binary>>) when byte_size(rest) in 11..30 do
    (rest <> head)
    |> String.to_charlist()
    |> Enum.reduce(0, fn
      c, acc when c in ?0..?9 -> rem(acc * 10 + (c - ?0), 97)
      c, acc -> rem(acc * 100 + (c - ?A + 10), 97)
    end)
    |> Kernel.==(1)
  end

  defp iban?(_), do: false

  # the 6-character base62 CRC32 suffix of a Ket key (01 §4.3)
  defp ket_key?(v) do
    {body, sum} = String.split_at(v, -6)
    base62(:erlang.crc32(body), 6, "") == sum
  end

  defp base62(_, 0, acc), do: acc

  defp base62(n, left, acc),
    do: base62(div(n, 62), left - 1, <<:binary.at(@alphabet, rem(n, 62)), acc::binary>>)

  defp decode(payload) do
    {:ok, :json.decode(payload)}
  rescue
    _ -> :error
  end

  # compiled once per node: a compiled regex must not live in a module attribute (OTP 28+)
  # the patterns are the built-in @detectors constants, never input
  # sobelow_skip ["DOS.Regex"]
  defp detectors do
    case :persistent_term.get({__MODULE__, :detectors}, nil) do
      nil ->
        d = for {l, p, c} <- @detectors, do: {l, elem(:re.compile(p), 1), c}
        :persistent_term.put({__MODULE__, :detectors}, d)
        d

      d ->
        d
    end
  end
end
