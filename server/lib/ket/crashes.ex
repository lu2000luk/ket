defmodule Ket.Crashes do
  @moduledoc """
  Crash reporting (06 §2). Built so far: the envelope ingest edge path and Sentry SDK compatibility (06 §2.2,
  §2.3): `Ket.Crashes.Envelope` (streaming parser), `Ket.Crashes.Normalize` (Sentry / `ket.crash` → the internal
  crash shape), `Ket.Crashes.Spool` (the WAL blob spool) and `Ket.Crashes.Ingest` (auth, rate limit, consent,
  dedupe, WAL). Symbolication (#86), grouping and issues (#87), the `crash.report` hook and alerts (#88) and
  attachment upload (#89) come later.
  """
  use Boundary,
    deps: [Ket.Compliance, Ket.Error, Ket.ID, Ket.Ingest, Ket.Keys, Ket.Wire],
    exports: [Envelope, Ingest, Normalize, Spool]
end
