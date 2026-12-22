defmodule Ket.Cloudflare.Dedupe do
  @moduledoc """
  What a delivery already stored, so a resend writes nothing (28 §5.3, §10.3): a digest per destination or job, kept
  `KET_CLOUDFLARE_DEDUPE_S` on this node and in Valkey when it is configured. Remember a digest only after the WAL
  acknowledged its data. shortcut: two copies in flight at the same moment are both written; mark them before the
  write if Cloudflare turns out to send in parallel.
  """
  alias Ket.Cloudflare
  alias Ket.Cloudflare.Valkey
  alias Ket.Ingest.Dedup

  @spec seen?(String.t(), binary()) :: boolean()
  def seen?(id, digest),
    do: ttl_ms() > 0 and (Dedup.seen?(id, digest) or Valkey.seen?(valkey_key(id, digest)))

  @spec remember(String.t(), binary()) :: :ok
  def remember(id, digest) do
    ttl = ttl_ms()

    if ttl > 0 do
      Dedup.put(id, digest, ttl)
      Valkey.put(valkey_key(id, digest), ttl)
    end

    :ok
  end

  defp valkey_key(id, digest),
    do: "ket:cf:dd:#{id}:" <> Base.url_encode64(digest, padding: false)

  defp ttl_ms, do: Cloudflare.setting(:cloudflare_dedupe_s) * 1000
end
