defmodule Ket.Scripts.Bridge.Secrets do
  @moduledoc """
  Secrets inside the bridge (03 §11): the `secrets.get` op, secret-ref lookup for `net.fetch`, and log redaction.

  Every plaintext the bridge returns or substitutes for an invocation is recorded (`Ket.Scripts.Bridge.Registry`,
  process memory only). `scrub/2` replaces each recorded value of at least 6 bytes with `[secret:<name>]` in any
  term (strings, lists, map keys and values): the invocation's log lines, late errors, handler crash reports, and
  the `logs` / `error` / `would_do` of its invoke response (`Ket.Scripts.Runtime.invoke/4`); #57 (captures,
  replay) runs its stored ctx through it too. `mask/2` puts the secret ref back in place of a substituted value, for
  what `net.fetch` reports (final URL, response headers, error messages).
  """
  alias Ket.Error
  alias Ket.Scripts.Bridge.Registry

  @ref_prefix "https://ket-secret.invalid/"
  @min_scrub 6

  @doc "Bridge op `secrets.get`: `{name}` -> `{value}`; the value is recorded for scrubbing."
  def get(call, %{"name" => name}) when is_binary(name) do
    with {:ok, v} <- lookup(call, name),
         :ok <- track(call, %{name => v}),
         do: {:ok, %{value: v}}
  end

  def get(_call, _args), do: {:error, Error.new(:invalid_input, "secrets.get needs name")}

  @doc "The value of secret `name` in the invocation's environment; `not_found` (reason `secret`) when unset."
  def lookup(call, name) do
    case Ket.Secrets.value(call.project_id, call.env_id, name) do
      {:ok, v} ->
        {:ok, v}

      {:error, %Error{code: :not_found}} ->
        {:error,
         Error.new(:not_found, "secret #{name} has no value in this environment", %{
           reason: "secret"
         })}

      {:error, %Error{}} = e ->
        e
    end
  end

  @doc "Records `subs` (`%{name => value}`) as having reached the invocation."
  def track(call, subs), do: Registry.track_secrets(call.inv, subs)

  @doc "Replaces every substituted value in `text` with its secret ref."
  def mask(text, subs) when is_binary(text) do
    Enum.reduce(subs, text, fn {name, v}, acc ->
      if byte_size(v) >= @min_scrub, do: String.replace(acc, v, @ref_prefix <> name), else: acc
    end)
  end

  @doc "`term` with every secret value recorded for invocation `inv` replaced by `[secret:<name>]`."
  def scrub(inv, term) when is_binary(inv) do
    case Registry.secrets(inv) do
      subs when map_size(subs) == 0 ->
        term

      subs ->
        pairs = for {v, name} <- subs, byte_size(v) >= @min_scrub, do: {v, "[secret:#{name}]"}
        # longest first, so a value containing another one is replaced whole
        walk(term, Enum.sort_by(pairs, &(-byte_size(elem(&1, 0)))))
    end
  end

  def scrub(_inv, term), do: term

  defp walk(bin, pairs) when is_binary(bin),
    do: Enum.reduce(pairs, bin, fn {v, r}, acc -> String.replace(acc, v, r) end)

  defp walk(list, pairs) when is_list(list), do: Enum.map(list, &walk(&1, pairs))

  defp walk(%{__struct__: _} = struct, _pairs), do: struct

  defp walk(map, pairs) when is_map(map),
    do: Map.new(map, fn {k, v} -> {walk(k, pairs), walk(v, pairs)} end)

  defp walk(other, _pairs), do: other
end
