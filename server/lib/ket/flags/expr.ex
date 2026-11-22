defmodule Ket.Flags.Expr do
  @moduledoc """
  KEX compiler (05 §3): parse (`Ket.Flags.Expr.Parser`) → resolve variables against §3.5 and the declared
  property types → type-check → constant-fold (`time()`, `days()`…, literal arithmetic) → limits → KIR.

  `compile/2` returns the KIR, its locality (`:server` when any node needs server data, i.e. holds a `srv`),
  the regex table the KIR's `re` nodes point into (`x0`, `x1`… per expression; the snapshot renumbers them)
  and the cohort keys it references. Errors carry `{line, col, message, hint}` for the editor and the agent.

  Opts:
  - `:types` — `%{"user.props.age" => :number, ...}` declared property types (`:bool | :number | :string |
    :list`); undeclared properties are `dyn`
  - `:cohorts` — `%{key => :property}` cohorts inlined as `seg` (local); any other key is a server lookup
  - `:layers` — `%{key => salt}` for `inLayer`
  - `:vars` — a custom variable schema replacing 05 §3.5 (other KEX users, e.g. the AI proxy's
    `on_client_abort.when`, 04 §3.6): `%{"request.model" => :string, "request.properties.*" => :dyn}`; a `.*` key
    covers every deeper path. All custom variables are local.
  - `:builtins` — `true` keeps the 05 §3.5 variables next to `:vars`, the custom ones checked first (04 §7.2 routing
    rules)
  - `:flag_fn` — `true` allows `flag("<key>")`, read from the context's `flags.<key>`; the compiled map's `flags`
    lists the keys so the caller evaluates only those
  """

  alias Ket.Flags.Expr.{Parser, Regex}
  alias Ket.Flags.{KIR, Semver}
  alias Ket.Flags.KIR.Eval

  @max_bytes 4096
  @max_nodes 500
  @max_depth 32
  @max_list 1000
  @roots ~w(user group device app client geo request ctx env)
  @device ~w(id os osVersion type model locale timezone)
  @geo ~w(country region city continent)
  @ms %{"days" => 86_400_000, "hours" => 3_600_000, "minutes" => 60_000}
  @vop %{"==" => "v==", "<" => "v<", "<=" => "v<=", ">" => "v>", ">=" => "v>="}
  @globals ~w(has size semver now days hours minutes time inCohort bucket inLayer)
  @methods ~w(size startsWith endsWith contains lower upper matches inCidr exists all)
  @fields %{
    "user" =>
      "appId, anonymousId, props.<k>, id, kv.<k>, counts[\"<event>\"], firstSeen, lastSeen, profile.<k>, flags, offers",
    "group" => "<type>.id, <type>.props.<k>",
    "device" => Enum.join(@device, ", "),
    "app" => "version, build",
    "geo" => Enum.join(@geo, ", "),
    "request" => "ip, userAgent",
    "ctx" => "<k> (custom attributes)"
  }

  @type compiled :: %{
          kir: term(),
          locality: :local | :server,
          regex: %{String.t() => String.t()},
          cohorts: [String.t()],
          flags: [String.t()]
        }
  @type error :: %{
          line: pos_integer(),
          col: pos_integer(),
          message: String.t(),
          hint: String.t() | nil
        }

  @spec compile(String.t(), keyword()) :: {:ok, compiled()} | {:error, error()}
  def compile(src, opts \\ [])

  def compile(src, _) when byte_size(src) > @max_bytes,
    do: {:error, error({1, 1}, "expression is longer than #{@max_bytes} bytes", nil)}

  def compile(src, opts) when is_binary(src) do
    ast = Parser.parse(src)
    limits!(ast)

    st = %{
      types: Map.new(opts[:types] || %{}),
      cohort_kinds: Map.new(opts[:cohorts] || %{}),
      layers: Map.new(opts[:layers] || %{}),
      vars: opts[:vars] && Map.new(opts[:vars]),
      builtins: opts[:builtins] == true,
      flag_fn: opts[:flag_fn] == true,
      flags: [],
      regex: [],
      cohorts: [],
      server: false,
      bound: %{}
    }

    {kir, type, st} = check(ast, st)

    if type not in [:bool, :dyn],
      do: fail(ast, "the expression must be a bool, got #{name(type)}")

    regex = st.regex |> Enum.with_index(fn re, i -> {"x#{i}", re} end) |> Map.new()
    loadable!(ast, kir, regex, st.cohorts)

    {:ok,
     %{
       kir: kir,
       locality: if(st.server, do: :server, else: :local),
       regex: regex,
       cohorts: Enum.uniq(st.cohorts),
       flags: Enum.uniq(st.flags)
     }}
  rescue
    # last resort: untrusted source must never crash the caller; nothing user-supplied is logged or echoed
    _ -> {:error, error({1, 1}, "internal compiler error", nil)}
  catch
    {:kex, pos, msg, hint} -> {:error, error(pos, msg, hint)}
    {:kex_error, msg} -> {:error, error({1, 1}, msg, nil)}
  end

  # what the validator accepts is exactly what a rule payload load accepts (cohort segments stand in as `true`)
  defp loadable!(ast, kir, regex, cohorts) do
    segments = Map.new(cohorts, &{&1, true})

    case KIR.load(kir, %{"regex" => regex, "segments" => segments}) do
      {:ok, _} -> :ok
      {:error, msg} -> fail(ast, msg)
    end
  end

  defp error({line, col}, msg, hint), do: %{line: line, col: col, message: msg, hint: hint}

  defp fail(node, msg, hint \\ nil), do: Parser.fail(Parser.node_pos(node), msg, hint)

  ## limits

  defp limits!(ast) do
    n = count(ast, 1, 0)
    if n > @max_nodes, do: fail(ast, "expression has #{n} nodes, the limit is #{@max_nodes}")
  end

  defp count(node, depth, _) when depth > @max_depth,
    do: fail(node, "expression is nested deeper than #{@max_depth}", "split it into a cohort")

  # a left-leaning chain (`a + b + c + …`) is flat to the reader: its spine does not add nesting
  defp count({:bin, _, _, {:bin, _, _, _, _} = a, b}, depth, acc),
    do: count(b, depth + 1, count(a, depth, acc + 1))

  defp count(node, depth, acc),
    do: node |> children() |> Enum.reduce(acc + 1, &count(&1, depth + 1, &2))

  defp children({:sel, _, b, _}), do: [b]
  defp children({:idx, _, b, e}), do: [b, e]
  defp children({:call, _, _, args}), do: args
  defp children({:method, _, t, _, args}), do: [t | args]
  # literal list items are data, bounded by @max_list instead
  defp children({:list, _, items}), do: Enum.reject(items, &match?({:lit, _, _}, &1))
  defp children({:un, _, _, a}), do: [a]
  defp children({k, _, _, a, b}) when k in [:bin, :rel], do: [a, b]
  defp children({k, _, items}) when k in [:and, :or], do: items
  defp children({:cond, _, c, a, b}), do: [c, a, b]
  defp children(_), do: []

  ## checker + emitter: check(node, st) -> {kir, type, st}

  defp check({:lit, _, v}, st) when is_number(v), do: {Eval.num(v), :number, st}
  defp check({:lit, _, v}, st) when is_binary(v), do: {v, :string, st}
  defp check({:lit, _, v}, st) when is_boolean(v), do: {v, :bool, st}
  defp check({:lit, _, nil}, st), do: {nil, :null, st}

  defp check({:list, _, items} = node, st) do
    if length(items) > @max_list,
      do: fail(node, "list literal has more than #{@max_list} items", "use a target set")

    {kirs, st} = check_all(items, st, [:null, :bool, :number, :string, :list], "a list item")
    {["list" | kirs], :list, st}
  end

  defp check({k, _, _, _} = node, st) when k in [:sel, :idx], do: var(node, st)

  defp check({:id, _, _} = node, st), do: var(node, st)

  defp check({:call, _, "has", [arg]}, st) do
    {segs, p} = path!(arg)

    case resolve(segs, p, st) do
      {["srv" | _] = k, _, st} -> {["!=", k, nil], :bool, st}
      {_, _, st} -> {["has", enc(segs)], :bool, st}
    end
  end

  defp check({:call, _, "size", [a]}, st), do: size(a, st)

  defp check({:call, _, "semver", [a]}, st) do
    {k, t, st} = check(a, st)
    want(t, [:string], a, "semver()")

    if is_binary(k) and Semver.parse(k) == :error,
      do:
        fail(a, "invalid semver #{inspect(k)}", "MAJOR.MINOR.PATCH[-pre][+build], e.g. \"2.3.0\"")

    {k, :version, st}
  end

  defp check({:call, _, "now", []}, st), do: {["fn", "now"], :number, st}

  defp check({:call, _, f, [a]}, st) when is_map_key(@ms, f) do
    {k, t, st} = check(a, st)
    want(t, [:number], a, "#{f}()")
    {arith("*", k, @ms[f], a), :number, st}
  end

  defp check({:call, _, "time", [{:lit, _, s} = a]}, st) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} ->
        {DateTime.to_unix(dt, :millisecond), :number, st}

      _ ->
        fail(
          a,
          "invalid time #{inspect(s)}",
          "RFC 3339 with offset, e.g. \"2026-12-01T00:00:00Z\""
        )
    end
  end

  defp check({:call, _, "inCohort", [{:lit, _, key}]}, st) when is_binary(key) do
    st = %{st | cohorts: st.cohorts ++ [key]}

    case st.cohort_kinds[key] do
      :property -> {["seg", key], :bool, st}
      _ -> {["srv", "cohort", key], :bool, %{st | server: true}}
    end
  end

  defp check({:call, _, "bucket", [{:lit, _, salt}]}, st) when is_binary(salt),
    do: {["bucket", salt], :number, st}

  defp check({:call, _, "inLayer", [{:lit, _, key} = k, {:lit, _, from}, {:lit, _, to}]}, st)
       when is_binary(key) and is_integer(from) and is_integer(to) and from >= 0 and from <= to and
              to <= 100_000 do
    case st.layers[key] do
      salt when is_binary(salt) -> {["layer", salt, from, to], :bool, st}
      _ -> fail(k, "unknown layer #{inspect(key)}")
    end
  end

  defp check({:call, _, "flag", [{:lit, _, key}]}, %{flag_fn: true} = st) when is_binary(key),
    do: {["v", enc(["flags", key])], :dyn, %{st | flags: st.flags ++ [key]}}

  defp check({:call, _, name, _} = node, _) do
    cond do
      name in @globals -> fail(node, "wrong arguments for #{name}()", call_hint(name))
      name in @methods -> fail(node, "#{name} is a method", "call it as x.#{name}(...)")
      true -> fail(node, "unknown function #{name}()", "functions: #{Enum.join(@globals, ", ")}")
    end
  end

  defp check({:method, _, t, "size", []}, st), do: size(t, st)

  defp check({:method, _, t, f, [a]}, st) when f in ~w(startsWith endsWith contains) do
    {kt, tt, st} = check(t, st)
    {ka, ta, st} = check(a, st)
    want(tt, [:string], t, "#{f}()")
    want(ta, [:string], a, "the argument of #{f}()")
    {["fn", f, kt, ka], :bool, st}
  end

  defp check({:method, _, t, f, []}, st) when f in ~w(lower upper) do
    {kt, tt, st} = check(t, st)
    want(tt, [:string], t, "#{f}()")
    {["fn", f, kt], :string, st}
  end

  defp check({:method, _, t, "matches", [{:lit, _, re} = a]}, st) when is_binary(re) do
    {kt, tt, st} = check(t, st)
    want(tt, [:string], t, "matches()")

    case Regex.canonical(re) do
      {:ok, canon} ->
        regex = if canon in st.regex, do: st.regex, else: st.regex ++ [canon]
        id = "x#{Enum.find_index(regex, &(&1 == canon))}"
        {["re", kt, id], :bool, %{st | regex: regex}}

      {:error, msg} ->
        fail(
          a,
          "regex: #{msg}",
          "supported: literals . [..] \\d \\w \\s ^ $ ( ) (?: ) | * + ? {m,n}"
        )
    end
  end

  defp check({:method, _, t, "inCidr", [{:lit, _, cidr} = a]}, st) when is_binary(cidr) do
    {kt, tt, st} = check(t, st)
    want(tt, [:string], t, "inCidr()")

    if KIR.parse_cidr(cidr) == :error,
      do: fail(a, "invalid CIDR #{inspect(cidr)}", "e.g. \"10.0.0.0/8\"")

    {["srv", "cidr", kt, cidr], :bool, %{st | server: true}}
  end

  defp check({:method, _, t, f, [{:id, _, x} = xn, body]} = node, st) when f in ~w(exists all) do
    if x in @roots or x == "has" or Map.has_key?(st.bound, x),
      do: fail(xn, "#{x} is already a variable", "pick another name, e.g. x")

    {kt, tt, st} = check(t, st)
    want(tt, [:list], t, "#{f}()")

    if match?(["list" | _], kt),
      do: fail(node, "#{f}() only works on context lists", "use in for literal lists")

    {kb, tb, st2} = check(body, %{st | bound: Map.put(st.bound, x, true)})
    want(tb, [:bool], body, "the #{f}() predicate")
    {[f, kt, x, kb], :bool, %{st2 | bound: st.bound}}
  end

  defp check({:method, _, _, name, _} = node, _) do
    if name in @methods,
      do: fail(node, "wrong arguments for .#{name}()", call_hint(name)),
      else: fail(node, "unknown method .#{name}()", "methods: #{Enum.join(@methods, ", ")}")
  end

  defp check({:un, _, "!", a}, st) do
    {k, t, st} = check(a, st)
    want(t, [:bool], a, "!")
    {["not", k], :bool, st}
  end

  defp check({:un, _, "-", a} = node, st) do
    {k, t, st} = check(a, st)
    want(t, [:number], a, "unary -")
    if is_number(k), do: {arith("-", 0, k, node), :number, st}, else: {["neg", k], :number, st}
  end

  defp check({:bin, _, op, a, b} = node, st) do
    {ka, ta, st} = check(a, st)
    {kb, tb, st} = check(b, st)

    t =
      if op == "+" do
        want(ta, [:number, :string], a, "+")
        want(tb, [:number, :string], b, "+")

        if ta != tb and :dyn not in [ta, tb],
          do: fail(node, "cannot add #{name(ta)} and #{name(tb)}")

        if ta == :dyn, do: tb, else: ta
      else
        want(ta, [:number], a, op)
        want(tb, [:number], b, op)
        :number
      end

    {arith(op, ka, kb, node), t, st}
  end

  defp check({:rel, _, op, a, b} = node, st) do
    {ka, ta, st} = check(a, st)
    {kb, tb, st} = check(b, st)
    {rel(op, {ka, ta, a}, {kb, tb, b}, node), :bool, st}
  end

  defp check({kind, _, items}, st) when kind in [:and, :or] do
    {kirs, st} = check_all(items, st, [:bool], to_string(kind))
    {[to_string(kind) | kirs], :bool, st}
  end

  defp check({:cond, _, c, a, b} = node, st) do
    {kc, tc, st} = check(c, st)
    want(tc, [:bool], c, "the ?: condition")
    {ka, ta, st} = check(a, st)
    {kb, tb, st} = check(b, st)

    if :version in [ta, tb] and ta != tb,
      do: fail(node, "both branches must be semver() values")

    {["?:", kc, ka, kb], if(ta == tb, do: ta, else: :dyn), st}
  end

  defp check_all(nodes, st, allowed, what) do
    Enum.map_reduce(nodes, st, fn n, st ->
      {k, t, st} = check(n, st)
      want(t, allowed, n, what)
      {k, st}
    end)
  end

  defp size(a, st) do
    {k, t, st} = check(a, st)
    want(t, [:string, :list], a, "size()")
    {["fn", "size", k], :number, st}
  end

  defp rel(op, {ka, :version, _}, {kb, :version, _}, _) when op != "in" do
    if op == "!=", do: ["not", ["v==", ka, kb]], else: [@vop[op], ka, kb]
  end

  defp rel(_, {_, ta, _}, {_, tb, _}, node) when :version in [ta, tb],
    do: fail(node, "a semver() value can only be compared with another semver() value")

  defp rel(op, {ka, ta, _}, {kb, tb, _}, node) when op in ["==", "!="] do
    if ta != tb and :dyn not in [ta, tb] and :null not in [ta, tb],
      do:
        fail(
          node,
          "#{name(ta)} and #{name(tb)} can never be equal",
          "check the types of both sides"
        )

    [op, ka, kb]
  end

  defp rel("in", {ka, _, _}, {kb, tb, b}, _) do
    want(tb, [:list], b, "the right side of in")
    ["in", ka, kb]
  end

  defp rel(op, {ka, ta, a}, {kb, tb, b}, node) do
    want(ta, [:number, :string], a, op)
    want(tb, [:number, :string], b, op)

    if ta != tb and :dyn not in [ta, tb],
      do: fail(node, "cannot compare #{name(ta)} and #{name(tb)}")

    [op, ka, kb]
  end

  @arith %{"+" => :add, "-" => :sub, "*" => :mul, "/" => :div, "%" => :rem}

  defp arith(op, ka, kb, node) do
    if (is_number(ka) or is_binary(ka)) and (is_number(kb) or is_binary(kb)) do
      try do
        Eval.arith(@arith[op], ka, kb)
      catch
        {:kex_error, msg} -> fail(node, msg)
      end
    else
      [op, ka, kb]
    end
  end

  ## variables

  defp var(node, st) do
    {segs, p} = path!(node)
    resolve(segs, p, st)
  end

  defp path!({:id, p, name}), do: {[name], p}

  defp path!({:sel, _, base, f}) do
    {segs, p} = path!(base)
    {segs ++ [f], p}
  end

  defp path!({:idx, _, base, {:lit, _, k}}) when is_binary(k) do
    {segs, p} = path!(base)
    {segs ++ [k], p}
  end

  defp path!({:idx, _, _, _} = node),
    do:
      fail(
        node,
        "only constant string keys can be used in [ ]",
        "e.g. user.props[\"a.b\"]; KEX has no list indexing"
      )

  defp path!(node), do: fail(node, "fields can only be read from variables")

  defp resolve([x | _] = segs, _, %{bound: bound} = st) when is_map_key(bound, x),
    do: {["v", enc(segs)], :dyn, st}

  defp resolve(segs, pos, st) do
    case lookup(segs, st.vars, st.builtins) do
      {:local, t} ->
        {["v", enc(segs)], declared(t, segs, st), st}

      {:srv, k, t} ->
        {["srv" | k], declared(t, segs, st), %{st | server: true}}

      :unknown ->
        hint = if st.builtins, do: var_hint(segs), else: var_hint(segs, st.vars)
        Parser.fail(pos, "unknown variable #{Enum.join(segs, ".")}", hint)
    end
  end

  defp declared(:dyn, segs, st), do: Map.get(st.types, Enum.join(segs, "."), :dyn)
  defp declared(t, _, _), do: t

  defp lookup(segs, nil, _), do: lookup(segs)

  defp lookup(segs, vars, builtins) do
    prefixes = for n <- (length(segs) - 1)..1//-1, do: Enum.join(Enum.take(segs, n) ++ ["*"], ".")

    case Enum.find_value([Enum.join(segs, ".") | prefixes], &Map.get(vars, &1)) do
      nil -> if builtins, do: lookup(segs), else: :unknown
      t -> {:local, t}
    end
  end

  defp lookup(["user", f]) when f in ~w(appId anonymousId), do: {:local, :string}
  defp lookup(["user", "props", _ | _]), do: {:local, :dyn}
  defp lookup(["user", "id"]), do: {:srv, ["user", "id"], :string}
  defp lookup(["user", f]) when f in ~w(flags offers), do: {:srv, ["user", f], :dyn}
  defp lookup(["user", f]) when f in ~w(firstSeen lastSeen), do: {:srv, ["user", f], :number}
  defp lookup(["user", "kv" | [_ | _] = rest]), do: {:srv, ["kv", enc(rest)], :dyn}
  defp lookup(["user", "counts", e]), do: {:srv, ["counts", e], :number}
  defp lookup(["user", "profile" | [_ | _] = rest]), do: {:srv, ["profile", enc(rest)], :dyn}
  defp lookup(["group", _, "id"]), do: {:local, :string}
  defp lookup(["group", _, "props", _ | _]), do: {:local, :dyn}
  defp lookup(["device", f]) when f in @device, do: {:local, :string}
  defp lookup(["app", f]) when f in ~w(version build), do: {:local, :string}
  defp lookup([r]) when r in ~w(client env), do: {:local, :string}
  defp lookup(["geo", f]) when f in @geo, do: {:srv, ["geo", f], :string}
  defp lookup(["request", f]) when f in ~w(ip userAgent), do: {:srv, ["request", f], :string}
  defp lookup(["ctx", _ | _]), do: {:local, :dyn}
  defp lookup(_), do: :unknown

  # dot path, or the array form when a key holds a dot or is empty (05 §3.6)
  defp enc(segs) do
    if Enum.any?(segs, &(&1 == "" or String.contains?(&1, "."))),
      do: segs,
      else: Enum.join(segs, ".")
  end

  defp var_hint(_, vars) when vars != nil,
    do: "variables: #{vars |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"

  defp var_hint(segs, nil), do: var_hint(segs)

  defp var_hint([root | _]) when is_map_key(@fields, root), do: "#{root} fields: #{@fields[root]}"
  defp var_hint(_), do: "variables start with #{Enum.join(@roots, ", ")}"

  defp call_hint(name) do
    Map.get(
      %{
        "has" => "has(user.props.x)",
        "size" => "size(x) or x.size()",
        "semver" => "semver(app.version) >= semver(\"2.3.0\")",
        "time" => "time(\"2026-12-01T00:00:00Z\") with a literal",
        "inCohort" => "inCohort(\"cohort-key\") with a literal",
        "bucket" => "bucket(\"salt\") < 5000 with a literal salt",
        "inLayer" => "inLayer(\"layer\", start, end) with literals 0..100000",
        "matches" => "x.matches(\"^re$\") with a literal",
        "inCidr" => "request.ip.inCidr(\"10.0.0.0/8\") with a literal",
        "exists" => "list.exists(x, x > 1)",
        "all" => "list.all(x, x > 1)"
      },
      name
    )
  end

  ## types

  defp want(:dyn, _, _, _), do: :ok

  defp want(t, allowed, node, what) do
    if t not in allowed do
      hint = if t == :version, do: "semver() values can only be compared with each other"
      fail(node, "#{what} needs #{Enum.map_join(allowed, " or ", &name/1)}, got #{name(t)}", hint)
    end

    :ok
  end

  defp name(:version), do: "a semver() value"
  defp name(:dyn), do: "dyn"
  defp name(t), do: to_string(t)
end
