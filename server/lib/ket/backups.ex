defmodule Ket.Backups do
  @moduledoc """
  Ket-made backups (plan 13, R-31). This context starts with the container format (#250): `Ket.Backups.Format`
  writes and reads `.ketbak` files (13 §5): the frozen 52-byte prefix with the format version at offset 8, the
  canonical JSON header with `processedHash`, `rawHash`, `compression` and `encrypted`, the frame payload
  (`Ket.Backups.Frames`), zstd/gzip (`Ket.Backups.Codec`) and AES-256-GCM STREAM encryption with keyring/KMS and
  Argon2id passphrase recipients (`Ket.Backups.Crypto`). Sources, destinations and restore build on it (#251–#253).
  """
  use Boundary, deps: [Ket.Error, Ket.ID, Ket.Vault], exports: [Format]
end
