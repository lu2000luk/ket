defmodule Ket.AI.LogLevel do
  @moduledoc """
  The effective log level of one AI request (04 §12.1, OD-55): `:none` (only counters), `:metadata` (the
  `ai_requests` row) or `:full` (row and redacted bodies), with its source (`:env | :header | :script | :opt_out`).

  Later steps win: the env `log_level`, then the `ket-log` header (an `sk` caller may raise or lower, a `vk` caller
  only lower), then a script's `ctx.logMode(level)` (it runs after the header is read). End-user opt-out caps the
  result at `:metadata` and nothing overrides it: the `ket-consent` / `x-ket-consent` bitmask with its PRESENT bit
  (14) set and `ai_logging` (bit 4) clear here, the user properties `$ai_logging_opt_out` / `$is_child` in
  `Ket.AI.Observe.Writer`.
  """

  @rank %{none: 0, metadata: 1, full: 2}
  @names %{"none" => :none, "metadata" => :metadata, "full" => :full}

  @type level :: :none | :metadata | :full
  # `:conversation`: capped by "Store conversations" off (`Ket.AI.Observe`)
  @type source :: :env | :header | :script | :opt_out | :conversation

  @doc "The level named `name`, or nil."
  @spec parse(term()) :: level() | nil
  def parse(name) when is_binary(name), do: @names[String.downcase(String.trim(name))]
  def parse(name) when name in [:none, :metadata, :full], do: name
  def parse(_), do: nil

  @doc """
  Resolves the level: `env` (a level name), the `ket-log` header value (or nil) sent with a `key_kind` key, a script
  override (or nil) and whether the end user opted out.
  """
  @spec resolve(String.t() | level(), String.t() | nil, atom(), level() | nil, boolean()) ::
          {level(), source()}
  def resolve(env, header, key_kind, script \\ nil, opt_out? \\ false) do
    {parse(env) || :metadata, :env}
    |> header(parse(header), key_kind)
    |> then(fn acc -> if parse(script), do: {parse(script), :script}, else: acc end)
    |> cap(opt_out?)
  end

  defp header(acc, nil, _kind), do: acc
  defp header(_acc, h, :sk), do: {h, :header}
  defp header({l, _} = acc, h, _kind), do: if(@rank[h] < @rank[l], do: {h, :header}, else: acc)

  @doc "Caps `{level, source}` at `:metadata` when the user opted out."
  @spec cap({level(), source()}, boolean()) :: {level(), source()}
  def cap({:full, _}, true), do: {:metadata, :opt_out}
  def cap(acc, _), do: acc

  @doc "Whether a consent header value denies `ai_logging` (PRESENT bit set, bit 4 clear)."
  @spec consent_denied?(String.t() | nil) :: boolean()
  def consent_denied?(nil), do: false

  def consent_denied?(v) do
    case Integer.parse(String.trim(v)) do
      {n, ""} when n >= 0 and n < 65_536 ->
        Bitwise.band(n, 0x4000) != 0 and Bitwise.band(n, 0x10) == 0

      _ ->
        false
    end
  end
end
