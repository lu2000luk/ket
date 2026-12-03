defmodule Ket.Query.Builder.Refs do
  @moduledoc """
  Column references of the visual query builder (15 §7.2): the state's `ref` strings, their KetQL paths and the
  type wrappers a property needs in a given position.

  | `ref` | KetQL | needs (source sugar, `Ket.Query.KetQL.caps/1`) |
  |---|---|---|
  | `<source>.<column>` | `column` | |
  | `<source>.properties.<k>[.<k>…]` | `properties.k…` (nested JSON keys) | `:props` |
  | `user.properties.<k>`, `user.kv.<k>` | the same sugar | `:user` |
  | `session.<column>` | `session.column` | `:session` |
  | `groups.<type>.properties.<k>` | the same sugar | `:groups` |
  | `<alias>.<column>` | `alias.column`, a column of an aggregated relation (§7.3) | |
  | `user` | the source's user, for `in_cohort` | `:user` |
  | `<name>` | an output column (a measure, a group key, a column's `as`) or a formula column | |

  Property values are JSON (ClickHouse `Dynamic`), so a property is read as text (`toString`), as a number
  (`toFloat64OrNull(toString(…))`) or as a time (`parseDateTime64BestEffortOrNull(toString(…))`) where the position
  needs one; plain columns keep their own type.
  """
  alias Ket.Query.Builder.Expr
  alias Ket.Query.KetQL

  @word ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  # KetQL's property key, without the dot (a dot separates nested keys here)
  @key ~r/\A[\p{L}\p{N}_$@:\/+\- ]{1,128}\z/u
  @props [:prop, :up, :kv, :group]

  @type ref ::
          {:col, String.t()}
          | {:prop, [String.t()]}
          | {:up, [String.t()]}
          | {:kv, [String.t()]}
          | {:session, String.t()}
          | {:group, String.t(), [String.t()]}
          | {:agg, String.t(), String.t()}
          | {:name, String.t()}
          | :user

  @doc """
  Parses a ref string. `ctx`: `%{source, aggs: %{alias => view}}`. Returns `{:ok, ref}` or `{:error, message}`;
  a one-word ref is `{:name, word}` (the caller resolves it).
  """
  @spec parse(term, map) :: {:ok, ref} | {:error, String.t()}
  def parse("user", ctx), do: needs(:user, ctx, :user)

  def parse(ref, ctx) when is_binary(ref) and byte_size(ref) in 1..512 do
    case classify(String.split(ref, "."), ctx) do
      nil -> {:error, "unknown column #{ref}"}
      r -> check(r, ctx)
    end
  end

  def parse(_, _), do: {:error, "a ref is a column name"}

  defp classify([n], _ctx), do: {:name, n}

  defp classify([u, "properties" | ks], _ctx) when u in ["user", "person"] and ks != [],
    do: {:up, ks}

  defp classify(["user", "kv" | ks], _ctx) when ks != [], do: {:kv, ks}
  defp classify(["session", c], _ctx), do: {:session, c}

  defp classify(["groups", t, "properties" | ks], _ctx) when ks != [], do: {:group, t, ks}

  defp classify([src, "properties" | ks], %{source: src}) when ks != [], do: {:prop, ks}
  defp classify([src, c], %{source: src}), do: {:col, c}

  defp classify([a, c], ctx) do
    if Map.has_key?(ctx[:aggs] || %{}, a), do: {:agg, a, c}
  end

  defp classify(_, _), do: nil

  defp check({:name, n} = r, _ctx),
    do: if(byte_size(n) <= 128 and String.valid?(n), do: {:ok, r}, else: {:error, "invalid name"})

  defp check({:col, c} = r, _ctx), do: word(c, r)
  defp check({:agg, _, c} = r, _ctx), do: word(c, r)

  defp check({:session, c} = r, ctx),
    do: with({:ok, _} <- word(c, r), do: needs(:session, ctx, r))

  defp check({:prop, ks} = r, ctx), do: with({:ok, _} <- keys(ks, r), do: needs(:props, ctx, r))
  defp check({:up, ks} = r, ctx), do: with({:ok, _} <- keys(ks, r), do: needs(:user, ctx, r))
  defp check({:kv, ks} = r, ctx), do: with({:ok, _} <- keys(ks, r), do: needs(:user, ctx, r))

  defp check({:group, t, ks} = r, ctx) do
    with {:ok, _} <- word(t, r), {:ok, _} <- keys(ks, r), do: needs(:groups, ctx, r)
  end

  defp word(w, r),
    do: if(Regex.match?(@word, w), do: {:ok, r}, else: {:error, "invalid column name #{w}"})

  defp keys(ks, r) do
    if Enum.all?(ks, &Regex.match?(@key, &1)),
      do: {:ok, r},
      else: {:error, "invalid property key #{Enum.join(ks, ".")}"}
  end

  @what %{user: "user columns", session: "session.*", props: "properties", groups: "groups.*"}

  defp needs(cap, ctx, r) do
    if cap in KetQL.caps(ctx.source),
      do: {:ok, r},
      else: {:error, "#{@what[cap]} cannot be read from #{ctx.source}"}
  end

  @doc "The state string of a ref."
  @spec to_string(ref, map) :: String.t()
  def to_string(:user, _ctx), do: "user"
  def to_string({:col, c}, ctx), do: ctx.source <> "." <> c
  def to_string({:prop, ks}, ctx), do: Enum.join([ctx.source, "properties" | ks], ".")
  def to_string({:up, ks}, _), do: Enum.join(["user", "properties" | ks], ".")
  def to_string({:kv, ks}, _), do: Enum.join(["user", "kv" | ks], ".")
  def to_string({:session, c}, _), do: "session." <> c
  def to_string({:group, t, ks}, _), do: Enum.join(["groups", t, "properties" | ks], ".")
  def to_string({:agg, a, c}, _), do: a <> "." <> c
  def to_string({:name, n}, _), do: n

  @doc "The KetQL path (names) of a value ref."
  @spec path(ref) :: [String.t()]
  def path({:col, c}), do: [c]
  def path({:prop, ks}), do: ["properties" | ks]
  def path({:up, ks}), do: ["user", "properties" | ks]
  def path({:kv, ks}), do: ["user", "kv" | ks]
  def path({:session, c}), do: ["session", c]
  def path({:group, t, ks}), do: ["groups", t, "properties" | ks]
  def path({:agg, a, c}), do: [a, c]
  def path({:qcol, src, c}), do: [src, c]

  @doc "The value ref a KetQL path names, or nil."
  @spec from_path([String.t()], map) :: ref | nil
  def from_path([c], _ctx), do: {:col, c}
  def from_path(["properties" | ks], _ctx) when ks != [], do: {:prop, ks}

  def from_path([u, "properties" | ks], _) when u in ["user", "person"] and ks != [],
    do: {:up, ks}

  def from_path(["user", "kv" | ks], _) when ks != [], do: {:kv, ks}
  def from_path(["session", c], _), do: {:session, c}
  def from_path(["groups", t, "properties" | ks], _) when ks != [], do: {:group, t, ks}
  def from_path([src, "properties" | ks], %{source: src}) when ks != [], do: {:prop, ks}
  def from_path([src, c], %{source: src}), do: {:col, c}

  def from_path([a, c], ctx) do
    if Map.has_key?(ctx[:aggs] || %{}, a), do: {:agg, a, c}
  end

  def from_path(_, _), do: nil

  @doc "Whether a ref is a JSON property."
  def prop?(r), do: is_tuple(r) and elem(r, 0) in @props

  @doc "The KetQL expression of a value ref read as `kind` (`:plain`, `:text`, `:num`, `:date`)."
  @spec expr(ref, atom) :: Expr.ast()
  def expr(r, kind) do
    col = {:col, 0, path(r)}
    if prop?(r), do: wrap(col, kind), else: col
  end

  @doc "`col` (a property path node) read as `kind`."
  def wrap(col, :text), do: Expr.call("toString", [col])
  def wrap(col, :num), do: Expr.call("toFloat64OrNull", [Expr.call("toString", [col])])

  def wrap(col, :date),
    do: Expr.call("parseDateTime64BestEffortOrNull", [Expr.call("toString", [col])])

  def wrap(col, :plain), do: col

  @doc "The path and read kind of an expression that is a (wrapped) column, or nil."
  @spec unwrap(Expr.ast()) :: {[String.t()], atom} | nil
  def unwrap({:col, _, names}), do: {names, :plain}
  def unwrap({:call, _, "toString", [{:col, _, n}]}), do: {n, :text}

  def unwrap({:call, _, "toFloat64OrNull", [{:call, _, "toString", [{:col, _, n}]}]}),
    do: {n, :num}

  def unwrap(
        {:call, _, "parseDateTime64BestEffortOrNull", [{:call, _, "toString", [{:col, _, n}]}]}
      ),
      do: {n, :date}

  def unwrap(_), do: nil

  @doc "The default output name of a ref: its last segment, without a leading `$`."
  @spec base_name(ref) :: String.t()
  def base_name({:name, n}), do: n
  def base_name(r), do: r |> path() |> List.last() |> String.trim_leading("$")
end
