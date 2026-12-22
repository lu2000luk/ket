defmodule Ket.Query.Prop do
  @moduledoc """
  Property references. A reference is `{scope, name}`; the only ways a name reaches SQL are

    * a promoted `events` column, picked from a fixed list (the name itself never reaches SQL),
    * a `properties` JSON sub-column, whose key must match a whitelist (no quote, backtick, backslash or `%`)
      and is then written as a backticked identifier with `.` escaped as `%2E` (spike S-I3: a user path `a.b`
      is the literal key `a.b`, stored as `a%2Eb`),
    * a `group_N` column for scope `group` (`N` in 0..4),
    * a user property key, which is always a bound param.

  `exprs/1` returns SQL for the string value (`sx`, `''` when missing), presence and numeric value of an
  event-level reference.
  """

  alias Ket.Query.Channels

  @doc "`expr` at the row's latest `version` (user, group and KV property stores)."
  @spec latest(String.t()) :: String.t()
  def latest(expr), do: Ket.Analytics.dialect().arg_max(expr, "version", nil)

  @doc "A property row's value as text: JSON strings and datetimes unquoted, anything else its JSON."
  @spec typed_value() :: String.t()
  def typed_value,
    do:
      "if(value_type IN ('string', 'datetime'), #{Ket.Analytics.dialect().json_string("value")}, value)"

  @promoted ~w(os os_version browser browser_version device_type device_model device_manufacturer app_version
               app_build app_namespace lib lib_version locale timezone country_code region city url host pathname referrer
               referring_domain utm_source utm_medium utm_campaign utm_content utm_term screen_name)

  @aliases %{"current_url" => "url", "initial_referrer" => "referrer"}

  # letters, digits, `_ $ @ : / + - .` and space; `%` is excluded because `%2E` would not round-trip (S-I3)
  @json_key ~r/\A[\p{L}\p{N}_$@:\/+\- .]{1,128}\z/u

  @type ref ::
          {:column, String.t()} | {:expr, String.t()} | {:json, String.t()} | {:user, String.t()}

  @doc "The promoted `events` column an event property is read from, or nil."
  @spec column(String.t()) :: String.t() | nil
  def column(name) do
    bare = String.trim_leading(name, "$")
    col = Map.get(@aliases, bare, bare)
    if col in @promoted, do: col
  end

  @doc "Resolves a property reference to its storage."
  @spec resolve(String.t(), String.t() | nil) :: {:ok, ref} | {:error, Ket.Error.t()}
  # query-time channel classification (02 §3.6), an expression over promoted columns
  def resolve("event", "$channel_type"), do: {:ok, {:expr, Channels.event_sql()}}

  # 12 §9.3 `events.source` (`sdk`, `import:<kind>`); only with the `$`, a customer's own `source` property stays JSON
  def resolve("event", "$source"), do: {:ok, {:column, "source"}}

  def resolve("event", name) when is_binary(name) do
    col = column(name)

    cond do
      col != nil ->
        {:ok, {:column, col}}

      Regex.match?(@json_key, name) ->
        {:ok, {:json, "properties.`" <> String.replace(name, ".", "%2E") <> "`"}}

      true ->
        bad(name)
    end
  end

  def resolve("group", name) when name in ~w(0 1 2 3 4), do: {:ok, {:column, "group_" <> name}}
  def resolve("group", name), do: bad(name, "group scope takes a type index 0..4")

  def resolve("user", name) when is_binary(name) do
    if byte_size(name) in 1..200, do: {:ok, {:user, name}}, else: bad(name)
  end

  def resolve(scope, _) when scope in ~w(session kv),
    do:
      {:error,
       Ket.Error.new(:invalid_input, "property scope #{scope} is not supported yet", %{
         scope: scope
       })}

  def resolve(_, name), do: bad(name)

  defp bad(name, msg \\ "invalid property name") do
    {:error, Ket.Error.new(:invalid_input, msg, %{prop: name && String.slice(name, 0, 64)})}
  end

  @doc "`{string, present, numeric}` SQL for an event-level reference."
  @spec exprs(ref) :: {String.t(), String.t(), String.t()}
  def exprs({:column, c}), do: {c, "#{c} != ''", numeric(c)}
  def exprs({:expr, e}), do: {e, "#{e} != ''", numeric(e)}

  def exprs({:json, path}) do
    sx = "toString(#{path})"
    {sx, "#{path} IS NOT NULL", numeric(sx)}
  end

  @doc "Numeric value of a string expression: NULL when not a finite number."
  @spec numeric(String.t()) :: String.t()
  def numeric(sx), do: "ifNotFinite(toFloat64OrNull(#{sx}), NULL)"
end
