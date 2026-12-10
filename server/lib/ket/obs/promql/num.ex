defmodule Ket.Obs.PromQL.Num do
  @moduledoc """
  IEEE 754 float arithmetic for PromQL: BEAM floats have no NaN or infinities, so they are the atoms `:nan`, `:inf`
  and `:ninf` here, and every operation (`calc/3`, `cmp/3`, `fun/2`) answers what Go's float64 would. `format/1`
  writes a value as Prometheus's JSON does (`"NaN"`, `"+Inf"`, `"1.5"`, `"3"`), `parse/1` reads it back.
  """

  @type t :: float() | :nan | :inf | :ninf

  @doc "A number from the backend (integer, float, decimal string) as a float."
  @spec from(term()) :: t()
  def from(n) when is_float(n), do: n
  def from(n) when is_integer(n), do: n * 1.0
  def from(%Decimal{} = d), do: Decimal.to_float(d)
  def from(s) when is_binary(s), do: parse(s)
  def from(a) when a in [:nan, :inf, :ninf], do: a
  def from(_), do: :nan

  @doc "Parses a value as Prometheus writes it."
  @spec parse(String.t()) :: t()
  def parse(s) do
    case String.downcase(s) do
      "nan" ->
        :nan

      i when i in ["+inf", "inf"] ->
        :inf

      "-inf" ->
        :ninf

      _ ->
        case Float.parse(s) do
          {f, _} -> f
          :error -> :nan
        end
    end
  end

  @doc "A value as Prometheus formats it (shortest round-trip form, integers without a fraction)."
  @spec format(t()) :: String.t()
  def format(:nan), do: "NaN"
  def format(:inf), do: "+Inf"
  def format(:ninf), do: "-Inf"
  def format(f) when is_integer(f), do: Integer.to_string(f)

  def format(f) when is_float(f) do
    if f == trunc(f) and abs(f) < 1.0e15,
      do: Integer.to_string(trunc(f)),
      else: :erlang.float_to_binary(f, [:short])
  end

  @doc "Whether a value is NaN."
  def nan?(v), do: v == :nan

  @doc "The sign of a value: 1, -1 or 0 (NaN is 0)."
  def sign(:inf), do: 1
  def sign(:ninf), do: -1
  def sign(:nan), do: 0
  def sign(f) when f > 0, do: 1
  def sign(f) when f < 0, do: -1
  def sign(_f), do: 0

  @doc "`-v`."
  def neg(:inf), do: :ninf
  def neg(:ninf), do: :inf
  def neg(:nan), do: :nan
  def neg(f), do: -f

  defp inf(s) when s > 0, do: :inf
  defp inf(s) when s < 0, do: :ninf
  defp inf(_s), do: :nan

  @doc "`a op b` for the arithmetic operators `+ - * / % ^ atan2`."
  @spec calc(String.t(), t(), t()) :: t()
  def calc(_op, :nan, _b), do: :nan
  def calc(_op, _a, :nan), do: :nan

  def calc(op, a, b) when is_float(a) and is_float(b) do
    finite(op, a, b)
  rescue
    ArithmeticError -> overflow(op, a, b)
  end

  def calc(op, a, b), do: special(op, a, b)

  defp finite("+", a, b), do: a + b
  defp finite("-", a, b), do: a - b
  defp finite("*", a, b), do: a * b
  defp finite("/", a, b) when b == 0, do: inf(sign(a))
  defp finite("/", a, b), do: a / b
  defp finite("%", _a, b) when b == 0, do: :nan
  defp finite("%", a, b), do: a - b * trunc_f(a / b)
  defp finite("^", a, b), do: pow(a, b)
  defp finite("atan2", a, b), do: :math.atan2(a, b)

  defp trunc_f(x), do: x |> trunc() |> Kernel.*(1.0)

  defp pow(a, b) when a == 0 and b < 0, do: :inf
  defp pow(a, b) when a < 0 and b != trunc(b), do: :nan
  defp pow(a, b), do: :math.pow(a, b)

  # the finite result left the float range
  defp overflow("*", a, b), do: inf(sign(a) * sign(b))
  defp overflow("/", a, b), do: inf(sign(a) * sign(b))
  defp overflow("^", a, b), do: if(a < 0 and rem(trunc(b), 2) == 1, do: :ninf, else: :inf)
  defp overflow("-", a, _b), do: inf(sign(a))
  defp overflow(_op, a, _b), do: inf(sign(a))

  defp special("+", a, b) when is_float(a), do: b
  defp special("+", a, b) when is_float(b), do: a
  defp special("+", a, a), do: a
  defp special("+", _a, _b), do: :nan
  defp special("-", a, b), do: calc("+", a, neg(b))

  defp special("*", a, b) do
    if a == 0.0 or b == 0.0, do: :nan, else: inf(sign(a) * sign(b))
  end

  defp special("/", a, b) when is_float(a),
    do: if(a == 0.0, do: 0.0, else: 0.0 * sign(a) * sign(b))

  defp special("/", a, b) when is_float(b), do: inf(sign(a) * if(b == 0.0, do: 1, else: sign(b)))
  defp special("/", _a, _b), do: :nan
  defp special("%", a, _b) when a in [:inf, :ninf], do: :nan
  defp special("%", a, _b), do: a
  defp special("^", _a, b) when b == 0.0, do: 1.0

  defp special("^", a, b) when b in [:inf, :ninf] do
    m = abs_v(a)

    cond do
      m == 1.0 -> 1.0
      (m > 1.0 or m == :inf) == (b == :inf) -> :inf
      true -> 0.0
    end
  end

  defp special("^", a, b) when b > 0,
    do: if(a == :ninf and b == trunc(b) and rem(trunc(b), 2) == 1, do: :ninf, else: :inf)

  defp special("^", _a, _b), do: 0.0
  defp special("atan2", a, b), do: :math.atan2(clip(a), clip(b))

  defp clip(:inf), do: 1.0e308
  defp clip(:ninf), do: -1.0e308
  defp clip(f), do: f

  defp abs_v(:ninf), do: :inf
  defp abs_v(:inf), do: :inf
  defp abs_v(f), do: abs(f)

  @doc "`a op b` for the comparison operators `== != > < >= <=`: NaN compares false (`!=` true)."
  @spec cmp(String.t(), t(), t()) :: boolean()
  def cmp("!=", a, b), do: a == :nan or b == :nan or rank(a) != rank(b)
  def cmp(_op, :nan, _b), do: false
  def cmp(_op, _a, :nan), do: false
  def cmp("==", a, b), do: rank(a) == rank(b)
  def cmp(">", a, b), do: rank(a) > rank(b)
  def cmp("<", a, b), do: rank(a) < rank(b)
  def cmp(">=", a, b), do: rank(a) >= rank(b)
  def cmp("<=", a, b), do: rank(a) <= rank(b)

  # a total order over non-NaN values: {class, value}
  defp rank(:ninf), do: {0, 0.0}
  defp rank(:inf), do: {2, 0.0}
  defp rank(f), do: {1, f}

  @doc "Sort key with NaN last (ascending)."
  def sort_key(:nan), do: {3, 0.0}
  def sort_key(v), do: rank(v)

  @doc "The larger of two values (NaN loses unless both are NaN)."
  def max_v(:nan, b), do: b
  def max_v(a, :nan), do: a
  def max_v(a, b), do: if(cmp(">=", a, b), do: a, else: b)

  @doc "The smaller of two values (NaN loses unless both are NaN)."
  def min_v(:nan, b), do: b
  def min_v(a, :nan), do: a
  def min_v(a, b), do: if(cmp("<=", a, b), do: a, else: b)

  @doc "A one-argument math function by its PromQL name."
  @spec fun(String.t(), t()) :: t()
  def fun(_f, :nan), do: :nan
  def fun("abs", v), do: abs_v(v)
  def fun("sgn", v), do: sign(v) * 1.0
  def fun(f, v) when f in ["ceil", "floor"] and v in [:inf, :ninf], do: v
  def fun("ceil", v), do: Float.ceil(v)
  def fun("floor", v), do: Float.floor(v)
  def fun("sqrt", :inf), do: :inf
  def fun("sqrt", v) when v == :ninf or v < 0, do: :nan
  def fun("sqrt", v), do: :math.sqrt(v)
  def fun("exp", :inf), do: :inf
  def fun("exp", :ninf), do: 0.0
  def fun(f, :inf) when f in ["ln", "log2", "log10"], do: :inf
  def fun(f, v) when f in ["ln", "log2", "log10"] and (v == :ninf or v < 0), do: :nan
  def fun(f, v) when f in ["ln", "log2", "log10"] and v == 0, do: :ninf
  def fun("ln", v), do: :math.log(v)
  def fun("log2", v), do: :math.log2(v)
  def fun("log10", v), do: :math.log10(v)
  def fun("deg", v) when is_atom(v), do: v
  def fun("rad", v) when is_atom(v), do: v
  def fun("deg", v), do: v * 180 / :math.pi()
  def fun("rad", v), do: v * :math.pi() / 180
  def fun(_f, v) when v in [:inf, :ninf], do: :nan

  def fun(f, v) do
    trig(f, v)
  rescue
    ArithmeticError -> :nan
  end

  defp trig("exp", v) do
    :math.exp(v)
  rescue
    ArithmeticError -> :inf
  end

  defp trig("sin", v), do: :math.sin(v)
  defp trig("cos", v), do: :math.cos(v)
  defp trig("tan", v), do: :math.tan(v)
  defp trig("asin", v), do: :math.asin(v)
  defp trig("acos", v), do: :math.acos(v)
  defp trig("atan", v), do: :math.atan(v)
  defp trig("sinh", v), do: :math.sinh(v)
  defp trig("cosh", v), do: :math.cosh(v)
  defp trig("tanh", v), do: :math.tanh(v)
  defp trig("asinh", v), do: :math.asinh(v)
  defp trig("acosh", v), do: :math.acosh(v)
  defp trig("atanh", v), do: :math.atanh(v)
end
