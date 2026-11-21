defmodule Ket.Query.Result do
  @moduledoc """
  A decoded ClickHouse result (02 §10.1). `meta`: `query_ms`, `rows_read`, `bytes_read` (from the
  `X-ClickHouse-Summary` header) and, once `Ket.Insights` adds them, `rollup`, `plans`, `cached`, `sampled`.
  The compiled SQL is never part of it: callers with `sql:read` ask for it separately.
  """
  defstruct columns: [], rows: [], meta: %{}

  @type t :: %__MODULE__{columns: [String.t()], rows: [list], meta: map}
end
