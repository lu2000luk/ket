defmodule Ket.Wire.Batch do
  @moduledoc """
  A decoded KPK batch (02 §6.4).

  `batch_id`, `session_uuid` and `uuid` are raw 16-byte UUIDs; `sent_at` and `base_ts` are client
  epoch ms. `contexts` are JSON objects indexed by an event's `context_idx`; they are already
  merged under each event's `properties_json`. Each event is

      {name, ts_ms, anon, app_user, session_uuid, context_idx, consent, uuid,
       properties_json, set_json, set_once_json, unset, groups}

  with `nil` for absent optional fields, `unset` a list of keys and `groups` a list of
  `{type, key}`. `warnings` counts replaced values and skipped events, e.g.
  `[missing_distinct_id: 1]`.

  `retry` is the frame's `RETRY` flag (metrics only). `identity` is the `0x81 IDENTITY` section as
  `[{app_user_id, ket_user_token}]`, unverified: the edge checks each token and marks the events
  whose `app_user` matches. `sdk_stats` is the `0x80 SDK_STATS` map (e.g. `%{"dropped" => 3}`)
  or `nil`.
  """
  @type t :: %__MODULE__{}

  @enforce_keys [
    :batch_id,
    :sent_at,
    :retry,
    :base_ts,
    :contexts,
    :events,
    :warnings,
    :identity,
    :sdk_stats
  ]
  defstruct @enforce_keys
end
