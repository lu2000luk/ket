defmodule Ket.Wire.Native do
  @moduledoc false
  # The ket_wire Rust NIF (native/ket_wire, 02 §4.14). Callers go through Ket.Wire, which picks
  # the scheduler. Both return
  #   {:ok, base_ts, event_count, contexts_json, events, warnings, identity, sdk_stats_json | nil}
  #   | {:error, code}
  # (crc: the frame's CRC-32C of body, or nil) where identity is [{app_user, token}] and each
  # event is
  #   {name, ts_ms, anon, app_user, session_uuid, context_idx, consent, uuid,
  #    properties_json, set_json, set_once_json, unset, groups}
  use Rustler, otp_app: :ket, crate: "ket_wire"

  def decode(_body, _batch_id, _crc), do: :erlang.nif_error(:nif_not_loaded)
  def decode_dirty(_body, _batch_id, _crc), do: :erlang.nif_error(:nif_not_loaded)
end
