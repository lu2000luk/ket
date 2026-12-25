defmodule Ket.Peering.Share do
  @moduledoc """
  A Ket share (`ket_shares`, `ksh_`, 21 §8.1): what one other Ket instance may read, call and push. `projects`,
  `envs` and `ops` nil mean "all current and future" and "the read Ops of the data kinds" (the API shows `"*"` and
  null). `peer_instance_id` is pinned by the first handshake.
  """
  use Ket.ID.Schema, prefix: "ksh"

  alias Ket.Keys.Grants
  alias Ket.Peering.{Filters, FilterSQL}

  @type t :: %__MODULE__{}

  @kinds ~w(events users sessions traces logs metrics request_traces ai_requests crashes feedback insights flags
    cohorts computed)
  @push_kinds ~w(events traces logs metrics alerts)
  @limits %{
    "requests_per_min" => {600, 60, 100_000},
    "concurrent_queries" => {4, 1, 64},
    "export_rows_per_min" => {1_000_000, 1, 100_000_000},
    "push_events_per_s" => {5_000, 1, 1_000_000}
  }
  @op_pattern ~r/\A[a-z0-9_.*]{1,100}\z/
  @max_ops 100

  @derive {Inspect, only: [:id, :org_id, :name, :mode, :revoked_at]}
  schema "ket_shares" do
    field :org_id, Ket.ID.Type, prefix: "org"
    field :name, :string
    field :description, :string
    field :projects, Ket.Types.JSON
    field :envs, Ket.Types.JSON
    field :data_kinds, Ket.Types.JSON, default: []
    field :row_filters, Ket.Types.JSON, default: %{}
    field :mode, Ecto.Enum, values: [:read, :read_write], default: :read
    field :ops, Ket.Types.JSON
    field :allow_destructive, :boolean, default: false
    field :push, Ket.Types.JSON, default: %{}
    field :pii, Ecto.Enum, values: [:masked, :raw], default: :masked
    field :sql, :boolean, default: false
    field :limits, Ket.Types.JSON, default: %{}
    field :ip_allow, Ket.Types.JSON, default: []
    field :expires_at, :utc_datetime_usec
    field :peer_instance_id, :string
    field :peer, Ket.Types.JSON, default: %{}
    field :peer_pinned_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    field :revoked_by, :string
    field :created_by, :string
    field :updated_by, :string
    timestamps()
  end

  @doc "The data kinds a share may hold."
  def kinds, do: @kinds

  @doc "What a peer may push."
  def push_kinds, do: @push_kinds

  @doc "The limits of a share: name → `{default, min, max}`."
  def limits, do: @limits

  @doc "`share`'s limits with the defaults filled in."
  @spec effective_limits(map()) :: %{String.t() => pos_integer()}
  def effective_limits(%{limits: set}),
    do: Map.new(@limits, fn {k, {default, _, _}} -> {k, Map.get(set || %{}, k, default)} end)

  @doc "The key surfaces a share needs (21 §8.2): `rest`, `obs` with telemetry kinds, `sdk` with pushes."
  @spec surfaces(t()) :: [String.t()]
  def surfaces(share) do
    obs = Enum.any?(share.data_kinds, &(&1 in ~w(traces logs metrics)))

    ["rest"] ++
      if(obs, do: ["obs"], else: []) ++ if(share.push != %{}, do: ["sdk"], else: [])
  end

  @fields [:name, :description, :projects, :envs, :data_kinds, :row_filters, :mode, :ops] ++
            [:allow_destructive, :push, :pii, :sql, :limits, :ip_allow, :expires_at]

  @doc "The fields an admin sets."
  def fields, do: @fields

  @doc """
  Validates everything but the ids of `projects` and `envs` (`Ket.Peering.Shares` checks them against the org).
  `sql` defaults to true when events or traces are shared.
  """
  def changeset(share, attrs) do
    share
    |> cast(attrs, @fields)
    |> validate_required([:name])
    |> validate_length(:name, max: 200)
    |> validate_length(:description, max: 2000)
    |> validate_change(:data_kinds, &subset(&1, &2, @kinds))
    |> validate_change(:ops, &ops/2)
    |> validate_change(:limits, &limits/2)
    |> validate_change(:expires_at, &future/2)
    |> ip_allow()
    |> default_sql(attrs)
    |> validate_filters()
    |> validate_push()
    |> validate_something()
    |> unique_constraint(:name, name: :ket_shares_org_id_name_index)
  end

  defp subset(field, list, allowed) do
    case List.wrap(list) -- allowed do
      [] when is_list(list) -> []
      [] -> [{field, "must be a list"}]
      bad -> [{field, "unknown: #{texts(bad)} (one of #{Enum.join(allowed, ", ")})"}]
    end
  end

  defp texts(bad), do: Enum.map_join(bad, ", ", &if(is_binary(&1), do: &1, else: inspect(&1)))

  defp ops(:ops, list) when is_list(list) and length(list) in 1..@max_ops do
    if Enum.all?(list, &(is_binary(&1) and &1 =~ @op_pattern)),
      do: [],
      else: [ops: "must be Op names or patterns such as flags.* (a-z, 0-9, _, . and *)"]
  end

  defp ops(:ops, _), do: [ops: "must be a list of 1 to #{@max_ops} Op names or patterns, or null"]

  defp limits(:limits, map) when is_map(map) do
    for {k, v} <- map, msg = limit(k, v), do: {:limits, msg}
  end

  defp limits(:limits, _), do: [limits: "must be an object"]

  defp limit(k, v) do
    case @limits[k] do
      nil -> "unknown limit #{k} (one of #{@limits |> Map.keys() |> Enum.join(", ")})"
      {_, min, max} when is_integer(v) and v >= min and v <= max -> nil
      {_, min, max} -> "#{k} must be an integer from #{min} to #{max}"
    end
  end

  defp future(field, at) do
    if DateTime.after?(at, DateTime.utc_now()), do: [], else: [{field, "must be in the future"}]
  end

  defp ip_allow(cs) do
    case Grants.validate_cidrs(get_field(cs, :ip_allow)) do
      {:ok, list} -> put_change(cs, :ip_allow, list)
      {:error, msg} -> add_error(cs, :ip_allow, msg)
    end
  end

  defp default_sql(cs, attrs) do
    set? = Map.get(attrs, :sql) != nil

    if cs.data.id == nil and not set?,
      do: put_change(cs, :sql, Enum.any?(kinds_of(cs), &(&1 in ~w(events traces)))),
      else: cs
  end

  defp kinds_of(cs), do: List.wrap(get_field(cs, :data_kinds))

  # filters are checked again when the kinds change: a filter of a kind that is no longer shared is an error
  defp validate_filters(cs) do
    case get_field(cs, :row_filters) do
      map when is_map(map) ->
        for({k, src} <- map, msg = filter(k, src, kinds_of(cs)), do: msg)
        |> Enum.reduce(cs, &add_error(&2, :row_filters, &1))

      _ ->
        add_error(cs, :row_filters, "must be an object of data kind → expression")
    end
  end

  defp filter(kind, src, shared) do
    cond do
      kind not in shared -> "#{kind} is not one of the share's data_kinds"
      not is_binary(src) -> "#{kind}: must be an expression"
      true -> compile_error(kind, src) || sql_error(kind, src)
    end
  end

  # a row filter runs in the analytics database (`Ket.Peering.Scopes`), a push filter in the edge
  defp sql_error(kind, src) do
    case FilterSQL.compile(kind, src) do
      {:ok, _} -> nil
      {:error, msg} -> "#{kind}: #{msg}"
    end
  end

  defp compile_error(kind, src) do
    case Filters.compile(kind, src) do
      {:ok, _} -> nil
      {:error, msg} -> "#{kind}: #{msg}"
    end
  end

  defp validate_push(cs) do
    case get_field(cs, :push) do
      map when is_map(map) ->
        for({k, v} <- map, msg = push(k, v), do: msg)
        |> Enum.reduce(cs, &add_error(&2, :push, &1))

      _ ->
        add_error(cs, :push, "must be an object of push kind → {env_id, filter}")
    end
  end

  defp push(kind, _) when kind not in @push_kinds,
    do: "unknown kind #{kind} (one of #{Enum.join(@push_kinds, ", ")})"

  defp push(kind, %{"env_id" => env} = v) when is_binary(env) do
    cond do
      Map.keys(v) -- ["env_id", "filter"] != [] -> "#{kind}: only env_id and filter are allowed"
      v["filter"] in [nil, ""] -> nil
      not is_binary(v["filter"]) -> "#{kind}: filter must be an expression"
      true -> compile_error(kind, v["filter"])
    end
  end

  defp push(kind, _), do: "#{kind}: env_id (the environment the data goes to) is required"

  defp validate_something(cs) do
    if kinds_of(cs) == [] and get_field(cs, :ops) == nil and get_field(cs, :push) == %{},
      do: add_error(cs, :data_kinds, "share at least one data kind, Op pattern or push"),
      else: cs
  end
end
