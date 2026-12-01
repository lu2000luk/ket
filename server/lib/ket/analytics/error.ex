defmodule Ket.Analytics.Error do
  @moduledoc """
  An error the analytics database returned for a statement (11 §3.2). `kind` is backend-neutral, so callers branch
  on it, never on a backend's codes:

    * `:timeout` - the statement ran past its time limit
    * `:row_limit` - it read or returned more rows or bytes than allowed
    * `:memory` - it ran past its memory limit
    * `:cancelled` - it was killed (`Ket.Analytics.cancel/2`)
    * `:bad_regex` - a user-supplied regular expression does not compile
    * `:rejected` - an insert carries data the table never accepts, whatever the retry
    * `:failed` - anything else

  `code` is the backend's own code (ClickHouse error code), kept for logs and `details.ch_code`; `message` can echo
  query text or row data, so it is never logged or returned unless the caller wrote the query.
  """
  defexception [:kind, :code, :message]

  @type kind ::
          :timeout
          | :row_limit
          | :memory
          | :cancelled
          | :bad_regex
          | :rejected
          | :frozen
          | :failed
  @type t :: %__MODULE__{kind: kind, code: integer | nil, message: String.t() | nil}

  @impl true
  def message(%__MODULE__{message: m}) when is_binary(m), do: m
  def message(%__MODULE__{kind: kind, code: code}), do: "analytics #{kind} (code #{code})"
end
