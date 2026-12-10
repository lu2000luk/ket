defmodule Ket.Wire.Native do
  @moduledoc false
  # The ket_wire Rust NIF (native/ket_wire, 02 §4.14). Callers go through Ket.Wire, which picks
  # the scheduler. `decode/4` has an 8 x body output budget and answers {:error, :output_budget}
  # past it (Ket.Wire retries on `decode_dirty/4`, 64 x); both return
  #   {:ok, base_ts, event_count, contexts_json, events, warnings, identity, sdk_stats_json | nil}
  #   | {:error, code}
  # (crc: the frame's CRC-32C of body, or nil; event_count: the header's, which EVENTS must
  # equal) where identity is [{app_user, token}] and each
  # event is
  #   {name, ts_ms, anon, app_user, session_uuid, context_idx, consent, uuid,
  #    properties_json, set_json, set_once_json, unset, groups}
  use Rustler, otp_app: :ket, crate: "ket_wire"

  def decode(_body, _batch_id, _crc, _event_count), do: :erlang.nif_error(:nif_not_loaded)
  def decode_dirty(_body, _batch_id, _crc, _event_count), do: :erlang.nif_error(:nif_not_loaded)
  def crc32c(_data), do: :erlang.nif_error(:nif_not_loaded)
  def crc32c_dirty(_data), do: :erlang.nif_error(:nif_not_loaded)
  def fsync_dir(_path), do: :erlang.nif_error(:nif_not_loaded)
  # KRM native batches (26 §8.2, #552): see Ket.Wire.krm_decode/1
  def krm_decode(_body), do: :erlang.nif_error(:nif_not_loaded)
  def krm_series_hashes(_series), do: :erlang.nif_error(:nif_not_loaded)
end
