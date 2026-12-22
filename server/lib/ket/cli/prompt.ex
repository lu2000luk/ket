defmodule Ket.CLI.Prompt do
  @moduledoc """
  Terminal prompts for `Ket.CLI` commands (11 §9.1): line input, hidden input, select, confirm and status lines.

  With a TTY (stdin is a terminal, `:io.getopts/0`; stdout may be redirected) `select/3` moves with the arrow keys (or takes a
  digit) and `password/2` masks each key, both in the terminal's raw mode (`:shell.start_interactive/1`, switched
  back to cooked after each prompt). Without a TTY every prompt reads one line from stdin, so answers can be piped
  in; `select/3` then prints numbered choices. A prompt whose input has ended returns `:eof`.

  ANSI colors are on only when stdout is a terminal and `NO_COLOR` is unset or empty.

  Options of every function: `:tty` (overrides the detection; a given `:tty` also skips the raw-mode switch, which
  is how tests drive the key-reading paths through a captured stdin), `:color`, `:keys` (`false`: read lines even
  on a TTY).
  """

  @type opts :: keyword

  @doc "Whether stdin is a terminal (or `opts[:tty]`); input is masked then even when stdout is redirected."
  @spec tty?(opts) :: boolean
  def tty?(opts \\ []) do
    Keyword.get_lazy(opts, :tty, fn -> Keyword.get(:io.getopts(), :stdin, false) end)
  end

  @doc "Whether output is colored: stdout a terminal and no `NO_COLOR` (or `opts[:color]`, `opts[:tty]`)."
  @spec color?(opts) :: boolean
  def color?(opts \\ []) do
    Keyword.get_lazy(opts, :color, fn ->
      System.get_env("NO_COLOR", "") == "" and
        Keyword.get_lazy(opts, :tty, fn -> Keyword.get(:io.getopts(), :stdout, false) end)
    end)
  end

  @doc """
  A line of text. Options: `:default` (shown, returned for an empty answer), `:validate` (`value -> :ok |
  {:error, message}`; the message is printed and the question asked again).
  """
  @spec text(String.t(), opts) :: {:ok, String.t()} | :eof
  def text(label, opts \\ []) do
    default = opts[:default]
    hint = if default in [nil, ""], do: "", else: " " <> paint("(#{default})", :grey, opts)
    IO.write([paint("? ", :cyan, opts), label, hint, ": "])

    case IO.gets("") do
      line when is_binary(line) ->
        value = String.trim(line)
        value = if value == "" and default != nil, do: default, else: value
        validated(value, label, opts, &text/2)

      _ ->
        :eof
    end
  end

  @doc "A secret: masked keys on a TTY, a plain line from piped stdin; never echoed back. Takes `:validate`."
  @spec password(String.t(), opts) :: {:ok, String.t()} | :eof
  def password(label, opts \\ []) do
    IO.write([paint("? ", :cyan, opts), label, ": "])

    result =
      cond do
        keys?(opts) -> with_raw(opts, fn -> masked("") end, fn -> get_password() end)
        tty?(opts) -> get_password()
        true -> line()
      end

    case result do
      {:ok, value} -> validated(value, label, opts, &password/2)
      :eof -> :eof
    end
  end

  @doc """
  One of `choices` (`[{value, label}]`, or plain strings that are both). Options: `:default` (a value; the
  initial cursor, and the answer for an empty line).
  """
  @spec select(String.t(), [{term, String.t()} | String.t()], opts) :: {:ok, term} | :eof
  def select(label, choices, opts \\ []) when choices != [] do
    choices = Enum.map(choices, &choice/1)
    start = Enum.find_index(choices, fn {v, _} -> v == opts[:default] end) || 0

    if keys?(opts),
      do:
        with_raw(opts, fn -> keys_select(label, choices, start, opts) end, fn ->
          numbered(label, choices, start, opts)
        end),
      else: numbered(label, choices, start, opts)
  end

  defp choice({_v, _l} = c), do: c
  defp choice(s) when is_binary(s), do: {s, s}

  @doc "Yes or no; `:default` (false unless given) answers an empty line."
  @spec confirm(String.t(), opts) :: {:ok, boolean} | :eof
  def confirm(label, opts \\ []) do
    default = Keyword.get(opts, :default, false)

    IO.write([
      paint("? ", :cyan, opts),
      label,
      " ",
      paint(if(default, do: "(Y/n)", else: "(y/N)"), :grey, opts),
      " "
    ])

    case line() do
      {:ok, answer} ->
        case String.downcase(answer) do
          "" -> {:ok, default}
          a when a in ["y", "yes"] -> {:ok, true}
          a when a in ["n", "no"] -> {:ok, false}
          _ -> confirm(label, opts)
        end

      :eof ->
        :eof
    end
  end

  @doc "A status line: `:ok` ✔, `:error` ✖ (stderr), `:warn` ⚠, `:info` ℹ (to `opts[:device]`, default stdout)."
  @spec status(:ok | :error | :warn | :info, iodata, opts) :: :ok
  def status(kind, message, opts \\ []) do
    {mark, color} =
      case kind do
        :ok -> {"✔", :green}
        :error -> {"✖", :red}
        :warn -> {"⚠", :yellow}
        :info -> {"ℹ", :blue}
      end

    # opts[:device]: where non-error lines go (`ket migrate --json` keeps stdout for JSON)
    device = if kind == :error, do: :stderr, else: Keyword.get(opts, :device, :stdio)
    IO.puts(device, [paint(mark, color, opts), " ", message])
    if opts[:why], do: IO.puts(device, [paint("  Why: ", :grey, opts), opts[:why]])
    if opts[:fix], do: IO.puts(device, [paint("  Fix: ", :grey, opts), opts[:fix]])
    :ok
  end

  @doc "A `Ket.Error` as an error line with why it happened, the fix and its setting and command (#616)."
  @spec error(Ket.Error.t(), opts) :: :ok
  def error(%Ket.Error{} = e, opts \\ []) do
    %{cause: cause, fix: fix} = Ket.Error.explain(e)
    more = [fix[:setting] && "Setting: #{fix.setting}", fix[:command] && "Run: #{fix.command}"]
    text = Enum.join([fix.text | Enum.filter(more, & &1)], "\n       ")
    status(:error, e.message, Keyword.merge(opts, why: cause, fix: text))
  end

  @doc "`text` wrapped in an ANSI color when `color?/1`."
  @spec paint(iodata, atom, opts) :: iodata
  def paint(text, color, opts \\ []) do
    if color?(opts), do: [code(color), text, "\e[0m"], else: text
  end

  defp code(:grey), do: "\e[90m"
  defp code(:cyan), do: "\e[36m"
  defp code(:green), do: "\e[32m"
  defp code(:red), do: "\e[31m"
  defp code(:yellow), do: "\e[33m"
  defp code(:blue), do: "\e[34m"

  defp validated(value, label, opts, again) do
    case (opts[:validate] || fn _ -> :ok end).(value) do
      :ok ->
        {:ok, value}

      {:error, message} ->
        status(:error, message, opts)
        again.(label, opts)
    end
  end

  defp keys?(opts), do: tty?(opts) and Keyword.get(opts, :keys, true)

  # raw mode for key reads; a terminal that refuses it falls back to line input
  defp with_raw(opts, fun, fallback) do
    if Keyword.has_key?(opts, :tty) do
      fun.()
    else
      case :shell.start_interactive({:noshell, :raw}) do
        :ok ->
          try do
            fun.()
          after
            :shell.start_interactive({:noshell, :cooked})
          end

        {:error, _} ->
          fallback.()
      end
    end
  end

  defp line do
    case IO.gets("") do
      s when is_binary(s) -> {:ok, String.trim_trailing(s, "\n") |> String.trim_trailing("\r")}
      _ -> :eof
    end
  end

  defp get_password do
    case :io.get_password() do
      chars when is_list(chars) -> {:ok, List.to_string(chars)}
      _ -> :eof
    end
  end

  defp escape("[A"), do: :up
  defp escape("[B"), do: :down
  defp escape(_seq), do: :other

  defp key do
    case IO.getn("", 1) do
      "\e" ->
        escape(IO.getn("", 2))

      k when k in ["\r", "\n"] ->
        :enter

      k when k in ["\x03", "\x04"] ->
        :eof

      k when k in ["\x7f", "\b"] ->
        :backspace

      k when is_binary(k) ->
        {:char, k}

      _ ->
        :eof
    end
  end

  defp masked(acc) do
    case key() do
      :enter ->
        IO.write("\r\n")
        {:ok, acc}

      :eof ->
        IO.write("\r\n")
        :eof

      :backspace when acc != "" ->
        IO.write("\b \b")
        masked(String.slice(acc, 0..-2//1))

      {:char, c} ->
        IO.write("*")
        masked(acc <> c)

      _ ->
        masked(acc)
    end
  end

  defp keys_select(label, choices, at, opts) do
    IO.write(["\r\n"])
    draw(choices, at, opts)
    select_loop(label, choices, at, opts)
  end

  defp select_loop(label, choices, at, opts) do
    n = length(choices)

    case key() do
      :up -> redraw(label, choices, rem(at - 1 + n, n), opts)
      :down -> redraw(label, choices, rem(at + 1, n), opts)
      :enter -> pick(label, choices, at, opts)
      :eof -> :eof
      {:char, d} when d in ~w(1 2 3 4 5 6 7 8 9) -> digit(label, choices, at, d, opts)
      _ -> select_loop(label, choices, at, opts)
    end
  end

  # a digit picks that choice at once
  defp digit(label, choices, at, d, opts) do
    i = String.to_integer(d) - 1

    if i < length(choices) do
      move(choices, i, opts)
      pick(label, choices, i, opts)
    else
      select_loop(label, choices, at, opts)
    end
  end

  defp redraw(label, choices, at, opts) do
    move(choices, at, opts)
    select_loop(label, choices, at, opts)
  end

  defp move(choices, at, opts) do
    IO.write("\e[#{length(choices)}A")
    draw(choices, at, opts)
  end

  defp draw(choices, at, opts) do
    choices
    |> Enum.with_index()
    |> Enum.each(fn {{_v, l}, i} ->
      line = if i == at, do: paint(["❯ ", l], :cyan, opts), else: ["  ", l]
      IO.write(["\r\e[K", line, "\r\n"])
    end)
  end

  defp pick(_label, choices, at, opts) do
    {v, l} = Enum.at(choices, at)
    IO.write(["\r\e[K", paint("✔ ", :green, opts), l, "\r\n"])
    {:ok, v}
  end

  defp numbered(label, choices, start, opts) do
    choices
    |> Enum.with_index(1)
    |> Enum.each(fn {{_v, l}, i} -> IO.puts("  #{i}) #{l}") end)

    IO.write([
      paint("? ", :cyan, opts),
      label,
      " ",
      paint("(1-#{length(choices)}, default #{start + 1})", :grey, opts),
      ": "
    ])

    with {:ok, answer} <- line() do
      case numbered_answer(String.trim(answer), choices, start) do
        {:ok, _} = ok -> ok
        :error -> numbered(label, choices, start, opts)
      end
    end
  end

  defp numbered_answer("", choices, start), do: {:ok, elem(Enum.at(choices, start), 0)}

  defp numbered_answer(answer, choices, _start) do
    case Integer.parse(answer) do
      {i, ""} when i in 1..length(choices)//1 ->
        {:ok, elem(Enum.at(choices, i - 1), 0)}

      _ ->
        by_label(choices, answer)
    end
  end

  defp by_label(choices, answer) do
    case Enum.find(choices, fn {_v, l} -> l == answer end) do
      {v, _} -> {:ok, v}
      nil -> :error
    end
  end
end
