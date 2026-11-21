defmodule Ket.Query.Groups do
  @moduledoc """
  Group analytics in the insight AST (02 §10.2): group types are named in the AST and resolved to the project's
  `group_<index>` column through `ctx.group_types` (`%{name => index}`, filled by the caller from `Ket.Groups`).

    * `aggregation_group_type` - trends, funnels, retention and stickiness count unique groups of that type instead of
      canonical users: `actor/1` is the one actor expression all three compilers use, and events without that
      group are left out (`actor_where/1`);
    * a filter or breakdown with `scope: "group"` and `group_type` reads the group property `prop` from
      `group_properties` (latest version, like user properties); without `group_type`, `prop` is a type index
      and the filter or breakdown is on the group key itself.

  The index is an integer from the registry, so it is the only part of a group reference that reaches SQL text;
  property keys are bound params.
  """
  alias Ket.Error
  alias Ket.Query.{Ast, Ctx, Params, Prop}

  @doc "Every group type the AST names exists; funnels aggregated by group take no user-property breakdown."
  @spec check(Ast.t(), Ctx.t()) :: :ok | {:error, Error.t()}
  def check(%Ast{} = ast, %Ctx{group_types: types}) do
    cond do
      t = Enum.find(names(ast), &(&1 != nil and not Map.has_key?(types, &1))) ->
        {:error, Error.new(:invalid_input, "unknown group type", %{group_type: t})}

      # lifecycle needs per-actor first_seen (users only); paths are per session; correlation joins
      # user properties by user id
      ast.aggregation_group_type != nil and ast.kind in ~w(lifecycle paths funnel_correlation) ->
        {:error,
         Error.new(:invalid_input, "#{ast.kind} takes no aggregation_group_type", %{
           kind: ast.kind
         })}

      ast.kind == "funnel" and ast.aggregation_group_type != nil and
          match?(%{scope: "user"}, ast.breakdown) ->
        {:error,
         Error.new(
           :invalid_input,
           "a funnel aggregated by group takes no user-property breakdown"
         )}

      true ->
        :ok
    end
  end

  # every group type name in the AST (nil where none)
  defp names(ast) do
    exclusions = if ast.funnel, do: ast.funnel.exclusions || [], else: []

    filters =
      Enum.flat_map((ast.series || []) ++ exclusions, &(&1.filters || [])) ++ (ast.filters || [])

    [ast.aggregation_group_type, ast.breakdown && ast.breakdown.group_type] ++
      Enum.map(filters, & &1.group_type)
  end

  @doc "`Ket.Query.Prop.resolve/2` for a filter or breakdown, plus group properties (`group_type` set)."
  @spec resolve(map) :: {:ok, term} | {:error, Error.t()}
  def resolve(%{scope: "group", group_type: t, prop: p}) when is_binary(t) do
    if is_binary(p) and byte_size(p) in 1..200,
      do: {:ok, {:group_prop, t, p}},
      else: {:error, Error.new(:invalid_input, "invalid group property name")}
  end

  def resolve(%{scope: scope, prop: prop}), do: Prop.resolve(scope, prop)

  @doc "The counted actor's expression for `ctx.actor` (nil: the canonical user)."
  @spec actor_sql(Ast.t(), Ctx.t()) :: String.t() | nil
  def actor_sql(%{aggregation_group_type: nil}, _ctx), do: nil
  def actor_sql(%{aggregation_group_type: t}, ctx), do: "group_#{index!(ctx, t)}"

  @doc "The expression counted as one actor: a group key column, or the canonical user id."
  @spec actor(Ctx.t()) :: String.t()
  def actor(%Ctx{actor: nil} = ctx), do: "#{ctx.canon_fn}(user_id)"
  def actor(%Ctx{actor: a}), do: a

  @doc "Extra `events` predicates of the actor: aggregated by group, only events in such a group count."
  @spec actor_where(Ctx.t()) :: [String.t()]
  def actor_where(%Ctx{actor: nil}), do: []
  def actor_where(%Ctx{actor: a}), do: ["#{a} != ''"]

  @doc "The `group_<i>` index of a type the AST names (checked by `check/2`)."
  @spec index!(Ctx.t(), String.t()) :: 0..4
  def index!(%Ctx{group_types: types}, t), do: Map.fetch!(types, t)

  @doc """
  First-ever activity per group of type index `i` (`group_activity`, non-bot events), as `u` (the group key, the
  actor expression of an aggregated query) and `first` - the group counterpart of the `users` aggregate that
  lifecycle reads for `new` users. `extra` is SQL selected alongside (it may use `first_seen`).
  """
  @spec first_seen_sql(Ctx.t(), 0..4, String.t()) :: String.t()
  def first_seen_sql(ctx, i, extra \\ "") when i in 0..4 do
    """
    SELECT group_key AS u, min(first_seen) AS first#{if extra != "", do: ", " <> extra, else: ""}
    FROM #{ctx.database}.group_activity
    WHERE env_id = {env:UUID} AND group_type_index = #{i} AND first_seen < to_ts
    GROUP BY u
    """
  end

  @doc "The group-property subquery (`ga` = group key, `sa` = string value), like `Filter.user_prop_sql/5`."
  @spec prop_sql(Ctx.t(), Params.t(), 0..4, String.t(), String.t(), String.t()) ::
          {String.t(), Params.t()}
  def prop_sql(ctx, params, i, key, ga \\ "g", sa \\ "sx") when i in 0..4 do
    {k, params} = Params.bind(params, key, "String")

    sql = """
    SELECT group_key AS #{ga},
           argMax(if(value_type IN ('string', 'datetime'), JSONExtractString(value), value), version) AS #{sa},
           argMax(is_deleted, version) AS del, argMax(value_type, version) AS vt
    FROM #{ctx.database}.group_properties
    WHERE env_id = {env:UUID} AND group_type_index = #{i} AND key = #{k}
    GROUP BY #{ga} HAVING del = 0 AND vt != 'null'
    """

    {sql, params}
  end
end
