defmodule Ket.Flags.KIR.Eval do
  @moduledoc """
  Pattern-matching interpreter over the tuple form built by `Ket.Flags.KIR.load/2` (05 §3.7). No closures, no
  generated modules: the loaded term can live in ETS.

  Runtime errors (OD-47): every type error, bad semver, division by zero, non-finite result, missing bucketing
  unit, too-long `exists`/`all` list or non-bool condition is thrown as `{:kex_error, reason}` and returned as
  `{:error, reason}`; `eval/3` never raises. A rule whose condition is `{:error, _}` does not match.

  The context is a string-keyed map shaped like the KIR variable paths (`%{"user" => %{"props" => ...}}`);
  missing paths are `nil`. Server-only lookups (`srv`) read the same map: `user.kv`, `user.counts`,
  `user.profile`, `user.cohorts` (list of cohort keys), `geo`, `request`, filled in by the remote evaluator.

  Opts: `:now` (epoch ms, one value per evaluation; default the system clock), `:unit` (bucketing unit string
  for `bucket`/`layer`, from the flag's `bucket_by`).
  """
  import Bitwise

  alias Ket.Flags.{Hash, Semver}

  @max_safe 9_007_199_254_740_992
  @max_iter 100

  @spec eval(term(), map(), keyword()) :: {:ok, term()} | {:error, String.t()}
  def eval(node, ctx, opts \\ []) do
    env = %{
      ctx: ctx,
      bound: %{},
      now: opts[:now] || System.os_time(:millisecond),
      unit: opts[:unit]
    }

    {:ok, e(node, env)}
  catch
    {:kex_error, reason} -> {:error, reason}
    :error, _ -> {:error, "internal evaluator error"}
  end

  @doc "A rule condition: `{:ok, bool}`, or `{:error, reason}` (the rule does not match)."
  @spec eval_condition(term(), map(), keyword()) :: {:ok, boolean()} | {:error, String.t()}
  def eval_condition(node, ctx, opts \\ []) do
    case eval(node, ctx, opts) do
      {:ok, b} when is_boolean(b) -> {:ok, b}
      {:ok, _} -> {:error, "condition is not a bool"}
      err -> err
    end
  end

  @doc false
  def err(reason), do: throw({:kex_error, reason})

  defp e({:var, path}, env), do: lookup(path, env)
  defp e({:has, path}, env), do: lookup(path, env) != nil
  defp e({:list, xs}, env), do: Enum.map(xs, &e(&1, env))
  defp e({:eq, a, b}, env), do: e(a, env) == e(b, env)
  defp e({:ne, a, b}, env), do: e(a, env) != e(b, env)
  defp e({:cmp, op, a, b}, env), do: cmp(op, e(a, env), e(b, env))
  defp e({:vcmp, op, a, b}, env), do: vcmp(op, semver(e(a, env)), semver(e(b, env)))
  defp e({:in, a, {:set, set}}, env), do: MapSet.member?(set, num(e(a, env)))
  defp e({:in, a, l}, env), do: member(e(a, env), e(l, env))
  defp e({:and, xs}, env), do: Enum.all?(xs, &bool(e(&1, env)))
  defp e({:or, xs}, env), do: Enum.any?(xs, &bool(e(&1, env)))
  defp e({:not, a}, env), do: not bool(e(a, env))
  defp e({:if, c, a, b}, env), do: if(bool(e(c, env)), do: e(a, env), else: e(b, env))
  defp e({:arith, op, a, b}, env), do: arith(op, e(a, env), e(b, env))
  defp e({:neg, a}, env), do: arith(:sub, 0, e(a, env))
  defp e({:fn, :now, []}, env), do: env.now
  defp e({:fn, name, args}, env), do: fun(name, Enum.map(args, &e(&1, env)))
  defp e({:re, a, re}, env), do: regex(e(a, env), re)

  defp e({:exists, l, x, body}, env),
    do: Enum.any?(iter(e(l, env)), &bool(e(body, bind(env, x, &1))))

  defp e({:all, l, x, body}, env),
    do: Enum.all?(iter(e(l, env)), &bool(e(body, bind(env, x, &1))))

  defp e({:bucket, salt}, env), do: Hash.bucket(salt, "b", unit(env))

  defp e({:layer, salt, from, to}, env) do
    b = Hash.bucket(salt, "l", unit(env))
    b >= from and b < to
  end

  defp e({:srv, :cohort, key}, env), do: key in List.wrap(lookup(["user", "cohorts"], env))
  defp e({:srv, :cidr, a, net}, env), do: in_cidr(e(a, env), net)
  defp e({:srv, path}, env), do: lookup(path, env)
  defp e({:set, _}, _), do: err("a set can only be the right side of in")
  defp e(literal, _), do: literal

  defp lookup([h | t] = path, %{bound: bound, ctx: ctx}) do
    case bound do
      %{^h => v} -> walk(v, t)
      _ -> walk(ctx, path)
    end
    |> num()
  end

  defp walk(v, []), do: v
  defp walk(m, [k | t]) when is_map(m), do: walk(Map.get(m, k), t)
  defp walk(_, _), do: nil

  # one number type (JS double): integers past 2^53 become floats as they do there; integral floats become
  # integers so KIR, `==` and set keys see one form
  @doc false
  def num(n) when is_integer(n) and (n > @max_safe or n < -@max_safe), do: n * 1.0
  def num(f) when is_float(f) and f == trunc(f) and abs(f) <= @max_safe, do: trunc(f)
  def num(v), do: v

  defp bind(env, x, v), do: %{env | bound: Map.put(env.bound, x, v)}

  defp bool(b) when is_boolean(b), do: b
  defp bool(v), do: err("expected a bool, got #{type(v)}")

  defp cmp(op, a, b) when (is_number(a) and is_number(b)) or (is_binary(a) and is_binary(b)),
    do: cmp_result(op, a, b)

  defp cmp(_, a, b), do: err("cannot order #{type(a)} and #{type(b)}")

  defp cmp_result(:lt, a, b), do: a < b
  defp cmp_result(:le, a, b), do: a <= b
  defp cmp_result(:gt, a, b), do: a > b
  defp cmp_result(:ge, a, b), do: a >= b

  defp vcmp(op, a, b) do
    r = Semver.compare(a, b)

    case op do
      :eq -> r == :eq
      :lt -> r == :lt
      :le -> r != :gt
      :gt -> r == :gt
      :ge -> r != :lt
    end
  end

  defp semver(s) do
    case Semver.parse(s) do
      {:ok, v} -> v
      :error -> err("invalid semver #{inspect(s)}")
    end
  end

  defp member(v, l) when is_list(l), do: Enum.any?(l, &(&1 == v))
  defp member(_, l), do: err("in needs a list, got #{type(l)}")

  @doc false
  @spec arith(atom(), term(), term()) :: term()
  def arith(:add, a, b) when is_binary(a) and is_binary(b), do: a <> b

  def arith(op, a, b) when is_number(a) and is_number(b) do
    a |> num_op(op, b) |> num()
  rescue
    ArithmeticError -> err("number overflow")
  end

  def arith(op, a, b), do: err("cannot apply #{op} to #{type(a)} and #{type(b)}")

  defp num_op(_, :div, b) when b == 0, do: err("division by zero")
  defp num_op(_, :rem, b) when b == 0, do: err("modulo by zero")

  defp num_op(a, :rem, b) do
    if integral?(a) and integral?(b),
      do: rem(trunc(a), trunc(b)),
      else: err("% needs integers")
  end

  # integer results are exact then rounded by num/1, which equals IEEE double rounding of the same operation
  defp num_op(a, :add, b), do: a + b
  defp num_op(a, :sub, b), do: a - b
  defp num_op(a, :mul, b), do: a * b
  defp num_op(a, :div, b), do: a / b

  defp integral?(n), do: is_integer(n) or n == trunc(n)

  defp fun(:size, [s]) when is_binary(s), do: s |> String.to_charlist() |> length()
  defp fun(:size, [l]) when is_list(l), do: length(l)
  defp fun(:startsWith, [s, p]) when is_binary(s) and is_binary(p), do: String.starts_with?(s, p)
  defp fun(:endsWith, [s, p]) when is_binary(s) and is_binary(p), do: String.ends_with?(s, p)
  defp fun(:contains, [s, p]) when is_binary(s) and is_binary(p), do: String.contains?(s, p)
  defp fun(:lower, [s]) when is_binary(s), do: case_map(s, &String.downcase/1)
  defp fun(:upper, [s]) when is_binary(s), do: case_map(s, &String.upcase/1)
  defp fun(name, args), do: err("#{name}() does not take #{Enum.map_join(args, ", ", &type/1)}")

  # per code point; a mapping that expands to several code points (ß → SS) leaves the code point as is
  defp case_map(s, f) do
    for <<c::utf8 <- s>>, into: "" do
      m = f.(<<c::utf8>>)
      if match?(<<_::utf8>>, m), do: m, else: <<c::utf8>>
    end
  end

  defp regex(s, re) when is_binary(s) do
    case :re.run(s, re, [:report_errors, {:capture, :none}, {:match_limit, 1_000_000}]) do
      :match -> true
      :nomatch -> false
      {:error, _} -> err("regex match limit")
    end
  end

  defp regex(v, _), do: err("matches() needs a string, got #{type(v)}")

  defp iter(l) when is_list(l) and length(l) <= @max_iter, do: l
  defp iter(l) when is_list(l), do: err("exists/all over more than #{@max_iter} elements")
  defp iter(v), do: err("exists/all needs a list, got #{type(v)}")

  defp unit(%{unit: u}) when is_binary(u) and u != "", do: u
  defp unit(_), do: err("missing bucketing unit")

  defp in_cidr(s, {addr, bits, size}) when is_binary(s) do
    case :inet.parse_strict_address(String.to_charlist(s)) do
      {:ok, ip} when tuple_size(ip) == tuple_size(addr) ->
        shift = size - bits
        ip_int(ip) >>> shift == ip_int(addr) >>> shift

      _ ->
        false
    end
  end

  defp in_cidr(v, _), do: err("inCidr() needs a string, got #{type(v)}")

  @doc false
  def ip_int(ip) do
    w = if tuple_size(ip) == 4, do: 8, else: 16
    ip |> Tuple.to_list() |> Enum.reduce(0, &(&2 <<< w ||| &1))
  end

  defp type(nil), do: "null"
  defp type(v) when is_boolean(v), do: "bool"
  defp type(v) when is_number(v), do: "number"
  defp type(v) when is_binary(v), do: "string"
  defp type(v) when is_list(v), do: "list"
  defp type(v) when is_map(v), do: "map"
  defp type(_), do: "value"
end
