defmodule Ket.Scripts.Observe.Redact do
  @moduledoc """
  What script observability stores is scrubbed first (03 §14.1, §16):

    * `scrub/1`: secret-looking values in error messages, log lines and log attrs become `[redacted]`: `Bearer` /
      `Basic` credentials, `key=value` / `"key": "value"` pairs whose key names a secret (password, secret, token,
      api key, authorization, cookie, private key), JWTs, Ket keys (`ket_sk_`/`ket_pk_`...) and common vendor
      tokens (`sk_live_`, `sk-`, `whsec_`, `ghp_`, `xoxb-`, `AKIA`...). Secret refs
      (`https://ket-secret.invalid/<name>`) stay: they name a secret, never hold it.
    * `mask_pii/2`: every map value under a PII-tagged property key (`Ket.Events.pii_properties/1`) becomes
      `"[pii]"`, at any depth (event props, user props, data), for captures of scripts without the `pii` grant and
      for readers without `pii:read` (OD-26).

  shortcut: pattern-based; once the secrets vault (#53) hands values to invocations, also replace the literal
  values an invocation read (its `secrets.get` results) here.
  """

  @mask "[redacted]"
  @pii "[pii]"

  @patterns [
    # Authorization schemes
    {~r/\b(Bearer|Basic|Token)\s+[A-Za-z0-9._~+\/=\-]{8,}/i, "\\1 " <> @mask},
    # JSON / query / header style `name: value`, `name=value`, `"name": "value"`; a `[secret:<name>]` marker of the
    # exact-value scrub (Ket.Scripts.Bridge.Secrets) stays
    {~r/(?!(?<=\[)secret:[A-Za-z_][A-Za-z0-9_\-]{0,63}\])((?:password|passwd|pwd|secret|token|api[_-]?key|apikey|access[_-]?key|authorization|cookie|private[_-]?key|client[_-]?secret)[A-Za-z0-9_\-]*"?\s*[:=]\s*"?)[^\s"'&,;}]+/i,
     "\\1" <> @mask},
    # JWT
    {~r/\beyJ[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}/, @mask},
    # Ket API keys and common vendor tokens
    {~r/\bket_(?:sk|pk|pat|sat)_[A-Za-z0-9_\-]{8,}/, @mask},
    {~r/\b(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{8,}/, @mask},
    # AI provider keys (OpenAI `sk-` / `sk-proj-`, Anthropic `sk-ant-`, OpenRouter `sk-or-`)
    {~r/\bsk-[A-Za-z0-9_\-]{16,}/, @mask},
    {~r/\b(?:whsec|ghp|gho|ghs|github_pat|glpat)_[A-Za-z0-9_\-]{8,}/, @mask},
    {~r/\bxox[abposr]-[A-Za-z0-9\-]{8,}/, @mask},
    {~r/\bAKIA[0-9A-Z]{16}\b/, @mask}
  ]

  @doc "`text` with secret-looking values replaced by `[redacted]`."
  @spec scrub(String.t()) :: String.t()
  def scrub(text) when is_binary(text),
    do: Enum.reduce(@patterns, text, fn {re, to}, acc -> Regex.replace(re, acc, to) end)

  def scrub(other), do: other |> to_string() |> scrub()

  @doc "A JSON-like value with every value under a key in `keys` (a `MapSet` or list) replaced by `\"[pii]\"`."
  @spec mask_pii(term(), MapSet.t() | [String.t()]) :: term()
  def mask_pii(value, keys) when is_list(keys), do: mask_pii(value, MapSet.new(keys))

  def mask_pii(value, keys) do
    if MapSet.size(keys) == 0, do: value, else: mask(value, keys)
  end

  defp mask(%{} = m, keys) do
    Map.new(m, fn {k, v} ->
      if MapSet.member?(keys, to_string(k)) and v != nil, do: {k, @pii}, else: {k, mask(v, keys)}
    end)
  end

  defp mask(l, keys) when is_list(l), do: Enum.map(l, &mask(&1, keys))
  defp mask(v, _keys), do: v
end
