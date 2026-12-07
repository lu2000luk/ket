defmodule Ket.ObjectStore do
  @moduledoc """
  Clients for remote object stores (13 §6.2): `Ket.ObjectStore.Azure` (read-only List and Get Blob, the ad spend
  object-store sources of 22 §9.6) and `Ket.ObjectStore.S3`, the in-house
  SigV4 multipart client behind the `s3`, `r2` and `hf_bucket` backup destinations (Finch, `Ket.Pipelines.Sign`,
  the `Ket.Egress` address guard). `Ket.Storage.S3` (01 §7.6) adopts it when it lands.

  Config (`config :ket, Ket.ObjectStore`): `allow_hosts` (exact hosts that skip the address guard: tests with a
  local fake), `retry_base_ms` (first retry delay, default 500).
  """
  use Boundary, deps: [Ket.Egress, Ket.Error, Ket.Pipelines], exports: [Azure, S3]
end
