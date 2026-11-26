defmodule Ket.MCP.Session do
  @moduledoc """
  The compat-mode `Mcp-Session-Id` (07 §4.3): a stateless, signed token, never stored. `v1.<issued_at>.<mac>` with
  `mac = base64url(HMAC-SHA256(key, "<key_id>.<issued_at>"))`, `key` derived from `KET_SECRET_KEY_BASE`. A session
  belongs to the token that opened it (`key_id`; `public` without a token) and lasts 24 h; a bad or foreign one is
  answered 404, which makes a 2025 client run `initialize` again.
  """
  alias Ket.Actor

  @ttl 86_400

  @doc "A new session id for `actor` (nil: a tokenless public docs client)."
  @spec issue(Actor.t() | nil, integer()) :: String.t()
  def issue(actor, now \\ System.system_time(:second)),
    do: "v1.#{now}." <> mac(owner(actor), now)

  @doc "Whether `id` is a live session id issued to `actor`'s token."
  @spec valid?(String.t(), Actor.t() | nil, integer()) :: boolean()
  def valid?(id, actor, now \\ System.system_time(:second)) do
    with ["v1", ts, mac] <- String.split(id, ".", parts: 3),
         {issued, ""} <- Integer.parse(ts),
         true <- issued <= now + 60 and now - issued < @ttl do
      Plug.Crypto.secure_compare(mac, mac(owner(actor), issued))
    else
      _ -> false
    end
  end

  defp owner(nil), do: "public"
  defp owner(%Actor{key_id: id, id: actor_id}), do: id || actor_id

  defp mac(owner, ts) do
    base = Application.get_env(:ket, :boot, [])[:secret_key_base] || "ket-dev-mcp-session"
    key = :crypto.mac(:hmac, :sha256, base, "ket.mcp.session.v1")
    :crypto.mac(:hmac, :sha256, key, "#{owner}.#{ts}") |> Base.url_encode64(padding: false)
  end
end
