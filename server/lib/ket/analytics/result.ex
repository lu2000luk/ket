defmodule Ket.Analytics.Result do
  @moduledoc """
  A decoded statement result (11 §3.2): `columns`, `rows` (value lists; the raw body when the call asked for a
  `:format`), `num_rows` and `meta` (`rows_read`, `bytes_read` when the backend reports them).
  """
  defstruct columns: [], rows: [], num_rows: nil, meta: %{}

  @type t :: %__MODULE__{
          columns: [String.t()] | nil,
          rows: [list] | binary | nil,
          num_rows: non_neg_integer | nil,
          meta: map
        }
end
