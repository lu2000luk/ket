defmodule Ket.Events.EventPermission do
  @moduledoc """
  Who may send an event (`event_permissions`, owner feedback 2026-12-05, R-45): per project and `pattern` (an event
  name, or a glob where `*` matches any run of characters; a glob that does not start with `$` never matches a
  `$`-prefixed built-in):

    * `senders`: the sender types allowed (`client` = a publishable key, `server` = a secret key, `scripts`,
      `dashboard` = Ket members and agents, `imports` = `/i/v1/import`, historical captures and connectors, `krm` =
      Ket resource monitors); nil allows every type;
    * `allow`: an allowlist of `key_…` ids, `scr_…` ids or script slugs and `mem_…` ids; empty allows every sender
      of an allowed type;
    * `schema`: `%{"required" => [key], "properties" => %{key => type}, "additional" => boolean}` (types `string`,
      `number`, `integer`, `boolean`, `object`, `array`, `any`; `additional: false` refuses keys not listed, `$`
      keys aside);
    * `rate_limit`: `%{"limit" => n, "window_s" => s, "by" => "sender" | "distinct_id"}`, per node.

  The edge (`Ket.Ingest.EventRules`) rejects what a rule denies; a disabled rule is ignored.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  @timestamps_opts [type: :utc_datetime_usec]
  @type t :: %__MODULE__{}

  @senders ~w(client server scripts dashboard imports krm)
  @types ~w(string number integer boolean object array any)
  @max_allow 100
  @max_props 100

  schema "event_permissions" do
    field :project_id, Ket.ID.Type, prefix: "prj", primary_key: true
    field :pattern, :string, primary_key: true
    field :senders, Ket.Types.JSON
    field :allow, Ket.Types.JSON, default: []
    field :schema, Ket.Types.JSON
    field :rate_limit, Ket.Types.JSON
    field :enabled, :boolean, default: true
    field :description, :string
    timestamps()
  end

  @doc "The sender types."
  @spec senders() :: [String.t()]
  def senders, do: @senders

  @doc "The property types of a schema."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc false
  def changeset(p, attrs) do
    p
    |> cast(attrs, [:senders, :allow, :schema, :rate_limit, :enabled, :description])
    |> validate_length(:description, max: 2000)
    |> validate_change(:senders, fn :senders, v -> check(:senders, senders_error(v)) end)
    |> validate_change(:allow, fn :allow, v -> check(:allow, allow_error(v)) end)
    |> validate_change(:schema, fn :schema, v -> check(:schema, schema_error(v)) end)
    |> validate_change(:rate_limit, fn :rate_limit, v -> check(:rate_limit, rate_error(v)) end)
  end

  defp check(_field, nil), do: []
  defp check(field, msg), do: [{field, msg}]

  defp senders_error(nil), do: nil

  defp senders_error(l) when is_list(l) and l != [] do
    if Enum.all?(l, &(&1 in @senders)),
      do: nil,
      else: "sender types are #{Enum.join(@senders, ", ")}"
  end

  defp senders_error(_), do: "a non-empty list of sender types (null allows every type)"

  defp allow_error(l) when is_list(l) and length(l) <= @max_allow do
    if Enum.all?(l, &(is_binary(&1) and byte_size(&1) in 1..200)),
      do: nil,
      else: "allowlist entries are key_, scr_ or mem_ ids or script slugs"
  end

  defp allow_error(_), do: "at most #{@max_allow} allowlist entries"

  defp schema_error(nil), do: nil

  defp schema_error(%{} = s) do
    Enum.find_value(
      [&schema_keys_error/1, &properties_error/1, &required_error/1, &additional_error/1],
      & &1.(s)
    )
  end

  defp schema_error(_), do: "schema is an object"

  defp schema_keys_error(s) do
    if Map.keys(s) -- ~w(required properties additional) != [],
      do: "schema keys are required, properties and additional"
  end

  defp properties_error(s) do
    props = s["properties"] || %{}

    if not (is_map(props) and map_size(props) <= @max_props and
              Enum.all?(props, fn {k, t} -> is_binary(k) and k != "" and t in @types end)),
       do: "properties map keys to #{Enum.join(@types, ", ")} (at most #{@max_props})"
  end

  defp required_error(s) do
    required = s["required"] || []

    if not (is_list(required) and length(required) <= @max_props and
              Enum.all?(required, &(is_binary(&1) and &1 != ""))),
       do: "required is a list of property keys"
  end

  defp additional_error(s) do
    if s["additional"] not in [nil, true, false], do: "additional is a boolean"
  end

  defp rate_error(nil), do: nil

  defp rate_error(%{"limit" => n, "window_s" => w} = r)
       when is_integer(n) and n in 1..1_000_000 and is_integer(w) and w in 1..86_400 do
    if Map.get(r, "by", "sender") in ["sender", "distinct_id"] and
         Map.keys(r) -- ~w(limit window_s by) == [],
       do: nil,
       else: "by is sender or distinct_id"
  end

  defp rate_error(_),
    do: "rate_limit is {limit: 1..1000000, window_s: 1..86400, by?: sender | distinct_id}"
end
