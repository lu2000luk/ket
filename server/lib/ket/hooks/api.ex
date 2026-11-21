defmodule Ket.Hooks.API do
  @moduledoc """
  What an Elixir hook gets as its third argument (03 §13): the bridge's operations as direct function calls, bound
  to the invocation's environment, with the same op catalog, capability checks, hook allowlist and per-invocation
  limits as a JS script (`Ket.Scripts.Bridge.Catalog`, 03 §5.4).

  `call(api, "user.kv.get", %{"user" => "usr_…", "keys" => ["plan"]})` returns `{:ok, data}` or
  `{:error, %Ket.Error{}}` (code `invalid_input`, `not_found`, `forbidden_capability`, `quota_exceeded`,
  `unavailable`, ...). Under `elixir_hooks.test` the API is a dry run: writes (ops whose capability is a `:write`
  one, and `net.fetch`) are not performed but captured as `would_do` and answer `{:ok, nil}`; reads run.

  Being trusted code, a hook may also call any Ket function directly (R-1); this struct is the supported surface.
  """
  @enforce_keys [:env_id, :hook]
  defstruct [
    :env_id,
    :project_id,
    :org_id,
    :hook,
    :script,
    :invocation_id,
    :idempotency_key,
    :deadline_mono_ms,
    dry_run: false,
    call: nil,
    log: nil
  ]

  @type t :: %__MODULE__{}

  @doc "Runs bridge op `op` with `args` (a map with string keys) for this invocation."
  @spec call(t(), String.t(), map()) :: {:ok, term()} | {:error, Ket.Error.t()}
  def call(%__MODULE__{call: fun}, op, args) when is_function(fun, 2) and is_map(args),
    do: fun.(op, args)

  def call(%__MODULE__{call: fun}, _op, _args) when is_function(fun, 2),
    do: {:error, Ket.Error.new(:invalid_input, "args must be a map")}

  def call(%__MODULE__{}, _op, _args),
    do: {:error, Ket.Error.new(:unavailable, "this invocation has no bridge")}

  @doc "Adds a line (`level` :debug | :info | :warn | :error) to the invocation's logs (500 lines, 4 KB each)."
  @spec log(t(), atom(), iodata()) :: :ok
  def log(%__MODULE__{log: fun}, level, message) when is_function(fun, 2) do
    fun.(level, IO.iodata_to_binary(message))
    :ok
  end

  def log(%__MODULE__{}, _level, _message), do: :ok

  @doc "Milliseconds left before the invocation's deadline (0 when past it)."
  @spec remaining_ms(t()) :: non_neg_integer()
  def remaining_ms(%__MODULE__{deadline_mono_ms: nil}), do: 0

  def remaining_ms(%__MODULE__{deadline_mono_ms: d}),
    do: max(d - System.monotonic_time(:millisecond), 0)
end
