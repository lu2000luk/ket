defmodule Ket.ID do
  @moduledoc """
  ID generation and encoding (01 §4.2): 128-bit UUIDs shown as `<prefix>_<26 chars lowercase Crockford base32>`
  (TypeID v0.3 compatible). UUIDv7 by default; `usr_` and `iss_` are UUIDv8 name-based (`derive_user/3`,
  `derive_issue/2`). Stored as the raw 16 bytes (`Ket.ID.Type`).
  """
  use Boundary, deps: [], exports: [Type, Schema]

  @prefixes ~w(acm acr act ads agr aic air ald alr als amm ann apr art asi asy att aud aul aup aut batch bcr bdg bhr
    bkp bpl bsp cfd cfg cfj cfw chn cli cmp cnn cnr cnv coh crs ctc dcb dev dig dlq dlv dom dpl dpr drp dsf dsh dsi dsn dsr dss
    dst eaf enr env ept epv evl evo evr evt exp exr fbk fcl file flg fnd fpr frp fsc fsr fwr gfd gfw gmg grd gsr hca hcc hlp iam inc
    ins int inv isr iss job jrn kbc kbd kbl kbq kbs key kpr krm krp krv ksh kvk ldv lgd lge lgp lgs lgt lnk lrp lrq lyr
    mcs mdl mem met msg mss oac ofr org pdm pif plm pmv pol prj prm prp prv pst rcm ref rel repo req res rev rfp rmt
    rpl rpr rpt rsc rst rtl rtr scr scv sdn sec ses shl sla spc sps sqh srr srv ssc sso stm sub tea tfm tkm tkt tpl uik
    uip uiv usr vk wdl whk wsc wsp wst wsv)

  @alphabet ~c"0123456789abcdefghjkmnpqrstvwxyz"
  @encode @alphabet |> Enum.with_index() |> Map.new(fn {c, i} -> {i, c} end)
  @decode @alphabet |> Enum.with_index() |> Map.new()

  @doc "The registered prefixes (01 §4.2 registry)."
  @spec prefixes() :: [String.t()]
  def prefixes, do: @prefixes

  @doc "A new UUIDv7 id with `prefix`; ids generated in different microseconds sort by time."
  @spec generate(String.t()) :: String.t()
  def generate(prefix), do: encode(prefix, uuid7())

  @doc "A new UUIDv7 as its 16 raw bytes, for internal rows that have no public id (e.g. flag revisions)."
  @spec uuid7() :: <<_::128>>
  def uuid7 do
    # RFC 9562 §6.2 method 3: rand_a holds the sub-millisecond fraction, so ids of one millisecond sort by time too
    <<rand_b::62, _::2>> = :crypto.strong_rand_bytes(8)
    us = System.system_time(:microsecond)
    <<div(us, 1000)::48, 7::4, div(rem(us, 1000) * 4096, 1000)::12, 2::2, rand_b::62>>
  end

  @doc "Encodes 16 bytes as a prefixed id. Raises on an unregistered prefix."
  @spec encode(String.t(), <<_::128>>) :: String.t()
  def encode(prefix, <<n::128>>) when prefix in @prefixes do
    suffix =
      for i <- 25..0//-1,
          into: "",
          do: <<Map.fetch!(@encode, Bitwise.band(Bitwise.bsr(n, 5 * i), 31))>>

    prefix <> "_" <> suffix
  end

  @doc "Splits a prefixed id into its registered prefix and 16 bytes; `:error` if malformed."
  @spec decode(term()) :: {:ok, {String.t(), <<_::128>>}} | :error
  def decode(id) when is_binary(id) do
    with [prefix, suffix] when prefix in @prefixes <- String.split(id, "_"),
         true <- byte_size(suffix) == 26,
         {:ok, n} <- decode_suffix(suffix) do
      {:ok, {prefix, <<n::128>>}}
    else
      _ -> :error
    end
  end

  def decode(_), do: :error

  @doc "Like `decode/1` but also requires the id to carry `prefix`."
  @spec decode(term(), String.t()) :: {:ok, <<_::128>>} | :error
  def decode(id, prefix) do
    case decode(id) do
      {:ok, {^prefix, bin}} -> {:ok, bin}
      _ -> :error
    end
  end

  # First char above 7 would overflow 128 bits.
  defp decode_suffix(<<first, _::binary>> = suffix) when first in ?0..?7 do
    Enum.reduce_while(String.to_charlist(suffix), {:ok, 0}, fn c, {:ok, acc} ->
      case @decode do
        %{^c => v} -> {:cont, {:ok, acc * 32 + v}}
        _ -> {:halt, :error}
      end
    end)
  end

  defp decode_suffix(_), do: :error

  @doc "The `usr_` id of an end user: `SHA-256(\"ket:usr:v1\" ‖ env_id ‖ kind ‖ distinct_id)`, version 8 (02 §8.1)."
  @spec derive_user(String.t(), :anonymous | :app_user, String.t()) :: String.t()
  def derive_user(env_id, kind, distinct_id) when kind in [:anonymous, :app_user] do
    k = if kind == :anonymous, do: "a", else: "u"
    derive("usr", "ket:usr:v1", [env_bin!(env_id), k, distinct_id])
  end

  @doc "The `iss_` id of a crash issue: `SHA-256(\"ket:iss:v1\" ‖ env_id ‖ fingerprint)`, version 8 (06 §2.6)."
  @spec derive_issue(String.t(), String.t()) :: String.t()
  def derive_issue(env_id, fingerprint),
    do: derive("iss", "ket:iss:v1", [env_bin!(env_id), fingerprint])

  @doc """
  The `cnv_` id of an AI conversation: `SHA-256("ket:cnv:v1" ‖ env_id ‖ key_hash)`, version 8 (04 §9.1). Derived
  rather than minted, so every node and every retry names a conversation key the same way.
  """
  @spec derive_conversation(String.t(), binary()) :: String.t()
  def derive_conversation(env_id, key_hash) when is_binary(key_hash),
    do: derive("cnv", "ket:cnv:v1", [env_bin!(env_id), key_hash])

  defp derive(prefix, tag, parts) do
    <<a::48, _::4, b::12, _::2, c::62, _::binary>> = :crypto.hash(:sha256, [tag | parts])
    encode(prefix, <<a::48, 8::4, b::12, 2::2, c::62>>)
  end

  defp env_bin!(env_id) do
    case decode(env_id, "env") do
      {:ok, bin} -> bin
      :error -> raise ArgumentError, "not an env id: #{inspect(env_id)}"
    end
  end
end
