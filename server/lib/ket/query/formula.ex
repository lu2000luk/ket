defmodule Ket.Query.Formula do
  @moduledoc """
  Series formulas (02 §10.2 `formula`): arithmetic over series letters (`A` is the first series), numbers,
  `+ - * /`, unary minus and parentheses. Evaluated per bucket (and per breakdown value) after the series
  ran; a nil operand, a division by zero or a float overflow gives nil.
  """

  @type t :: {:var, String.t()} | {:num, number} | {:neg, t} | {:op, String.t(), t, t}

  @max_len 200

  @spec parse(String.t()) :: {:ok, t} | {:error, String.t()}
  def parse(src) when is_binary(src) and byte_size(src) <= @max_len do
    with {:ok, tokens} <- tokenize(src, []),
         {:ok, ast, []} <- expr(tokens) do
      {:ok, ast}
    else
      {:ok, _, [t | _]} -> {:error, "unexpected #{inspect(elem_s(t))}"}
      {:error, _} = e -> e
    end
  end

  def parse(_), do: {:error, "formula is too long"}

  @doc "Letters a formula refers to."
  @spec vars(t) :: [String.t()]
  def vars({:var, v}), do: [v]
  def vars({:num, _}), do: []
  def vars({:neg, a}), do: vars(a)
  def vars({:op, _, a, b}), do: vars(a) ++ vars(b)

  @spec eval(t, %{String.t() => number | nil}) :: number | nil
  def eval({:var, v}, env), do: Map.get(env, v)
  def eval({:num, n}, _), do: n
  def eval({:neg, a}, env), do: with(x when x != nil <- eval(a, env), do: -x)

  def eval({:op, op, a, b}, env) do
    with x when x != nil <- eval(a, env),
         y when y != nil <- eval(b, env) do
      apply_op(op, x, y)
    end
  rescue
    # float overflow (`1e308 * 10`): the value is unknown, like a division by zero
    ArithmeticError -> nil
  end

  defp apply_op("+", x, y), do: x + y
  defp apply_op("-", x, y), do: x - y
  defp apply_op("*", x, y), do: x * y
  defp apply_op("/", _, y) when y == 0, do: nil
  defp apply_op("/", x, y), do: x / y

  defp elem_s({:tok, s}), do: s
  defp elem_s(t), do: t

  defp tokenize("", acc), do: {:ok, Enum.reverse(acc)}
  defp tokenize(<<c, rest::binary>>, acc) when c in ~c[ \t], do: tokenize(rest, acc)

  defp tokenize(<<c, rest::binary>>, acc) when c in ~c[+-*/()],
    do: tokenize(rest, [{:tok, <<c>>} | acc])

  defp tokenize(<<c, rest::binary>>, acc) when c in ?A..?Z,
    do: tokenize(rest, [{:var, <<c>>} | acc])

  defp tokenize(<<c, _::binary>> = s, acc) when c in ?0..?9 do
    case Float.parse(s) do
      {n, rest} -> tokenize(rest, [{:num, n} | acc])
      :error -> {:error, "bad number"}
    end
  end

  defp tokenize(<<c::utf8, _::binary>>, _),
    do: {:error, "unexpected character #{inspect(<<c::utf8>>)}"}

  # expr := term (('+'|'-') term)* ; term := unary (('*'|'/') unary)*
  defp expr(tokens) do
    with {:ok, left, rest} <- term(tokens), do: loop(left, rest, ~w(+ -), &term/1)
  end

  defp term(tokens) do
    with {:ok, left, rest} <- unary(tokens), do: loop(left, rest, ~w(* /), &unary/1)
  end

  defp loop(left, [{:tok, op} | rest] = tokens, ops, next) do
    if op in ops do
      with {:ok, right, rest} <- next.(rest), do: loop({:op, op, left, right}, rest, ops, next)
    else
      {:ok, left, tokens}
    end
  end

  defp loop(left, rest, _, _), do: {:ok, left, rest}

  defp unary([{:tok, "-"} | rest]) do
    with {:ok, a, rest} <- unary(rest), do: {:ok, {:neg, a}, rest}
  end

  defp unary([{:tok, "("} | rest]) do
    case expr(rest) do
      {:ok, e, [{:tok, ")"} | rest]} -> {:ok, e, rest}
      {:ok, _, _} -> {:error, "missing )"}
      error -> error
    end
  end

  defp unary([{:var, _} = v | rest]), do: {:ok, v, rest}
  defp unary([{:num, _} = n | rest]), do: {:ok, n, rest}
  defp unary(_), do: {:error, "incomplete formula"}
end
