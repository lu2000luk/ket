defmodule Ket.AI.Plugins.Healing do
  @moduledoc """
  The `response-healing` plugin (04 §25.2). Active when the request asks for JSON (`response_format`
  `json_schema` / `json_object`, or each format's equivalent, read through the IR).

  `heal/2` parses the answer; when it is not JSON it is repaired locally (`repair/1`: code fences stripped, prose
  before the first `{`/`[` and after the value dropped, trailing commas removed, unclosed strings and brackets
  closed, Python `True`/`False`/`None` mapped), then coerced to the schema's obvious types (numeric and boolean
  strings, scalars to strings) and validated with `Ket.Flags.Schema` (the JSON Schema subset Ket checks; `pattern`
  is ignored, since the schema is caller input). A schema outside that subset is not validated, only parsed.
  `{:ok, json_text}` or `{:error, why}`; `reask/3` is the follow-up turn the proxy sends when `retry` allows.
  """
  alias Ket.AI.IR
  alias Ket.Flags.Schema

  @max_text 1_048_576

  @doc false
  def options(p) do
    case p["retry"] || 1 do
      n when is_integer(n) and n in 0..3 -> {:ok, %{retry: n}}
      _ -> Ket.AI.Plugins.invalid("response-healing: retry is an integer from 0 to 3")
    end
  end

  @doc "The healing state for a request's IR `response_format`; nil when the request does not ask for JSON."
  @spec setup(map(), term()) :: map() | nil
  def setup(o, :json_object), do: %{retry: o.retry, format: :json_object}

  def setup(o, {:json_schema, _name, schema, _strict}),
    do: %{retry: o.retry, format: {:json_schema, usable_schema(schema)}}

  def setup(_o, _other), do: nil

  # the schema without `pattern` (no caller regex runs here), or nil when it is outside the checked subset
  defp usable_schema(schema) do
    s = strip(schema)
    if Schema.check(s) == :ok, do: s
  end

  # `pattern` is dropped only as a keyword: a property (or definition) named "pattern" stays, and data values
  # (`enum`, `const`, `default`, `examples`) are not schemas
  @named ~w(properties patternProperties definitions $defs dependentSchemas)
  @data ~w(enum const default examples)

  defp strip(%{} = m),
    do:
      m
      |> Map.delete("pattern")
      |> Map.new(fn
        {k, %{} = v} when k in @named -> {k, Map.new(v, fn {n, sub} -> {n, strip(sub)} end)}
        {k, v} when k in @data -> {k, unnull(v)}
        {k, v} -> {k, strip(v)}
      end)

  defp strip(l) when is_list(l), do: Enum.map(l, &strip/1)
  defp strip(:null), do: nil
  defp strip(v), do: v

  @doc "`{:ok, json_text}` (the text itself when already valid) or `{:error, why}`."
  @spec heal(String.t(), :json_object | {:json_schema, map() | nil}) ::
          {:ok, String.t()} | {:error, String.t()}
  def heal(text, _format) when byte_size(text) > @max_text,
    do: {:error, "the answer is too long to heal"}

  def heal(text, format) do
    case decode(text) do
      {:ok, v} ->
        case check(v, format) do
          :ok -> {:ok, text}
          {:error, _} = e -> coerced(v, format, e)
        end

      :error ->
        with {:ok, fixed} <- repair(text),
             {:ok, v} <- decode(fixed) do
          case check(v, format) do
            :ok -> {:ok, fixed}
            {:error, _} = e -> coerced(v, format, e)
          end
        else
          _ -> {:error, "the answer is not JSON"}
        end
    end
  end

  defp coerced(v, {:json_schema, %{} = s}, e) do
    c = coerce(v, s)

    if c != v and check(c, {:json_schema, s}) == :ok,
      do: {:ok, IR.json(c)},
      else: e
  end

  defp coerced(_v, _format, e), do: e

  defp decode(text) do
    case Ket.AI.Usage.decode(String.trim(text)) do
      nil -> :error
      v -> {:ok, v}
    end
  end

  defp check(v, :json_object) when is_map(v), do: :ok
  defp check(_v, :json_object), do: {:error, "the answer is not a JSON object"}
  defp check(_v, {:json_schema, nil}), do: :ok

  defp check(v, {:json_schema, s}) do
    case Schema.validate(s, unnull(v)) do
      :ok -> :ok
      {:error, {path, msg}} -> {:error, "#{if(path == "", do: "the answer", else: path)} #{msg}"}
    end
  end

  # Ket.Flags.Schema sees JSON null as nil (Jason's), `:json` decodes it as :null
  defp unnull(:null), do: nil
  defp unnull(%{} = m), do: Map.new(m, fn {k, v} -> {k, unnull(v)} end)
  defp unnull(l) when is_list(l), do: Enum.map(l, &unnull/1)
  defp unnull(v), do: v

  # --- coercion -----------------------------------------------------------------------------------------------------

  defp coerce(v, %{"type" => t} = s) do
    v = coerce_type(v, List.wrap(t))

    cond do
      is_map(v) and is_map(s["properties"]) ->
        Map.new(v, fn {k, x} ->
          case s["properties"][k] do
            %{} = sub -> {k, coerce(x, sub)}
            _ -> {k, x}
          end
        end)

      is_list(v) and is_map(s["items"]) ->
        Enum.map(v, &coerce(&1, s["items"]))

      true ->
        v
    end
  end

  defp coerce(v, %{"properties" => %{}} = s) when is_map(v),
    do: coerce(v, Map.put(s, "type", "object"))

  defp coerce(v, _s), do: v

  defp coerce_type(v, types) do
    cond do
      type_ok?(v, types) ->
        v

      is_binary(v) and "integer" in types and Regex.match?(~r/\A-?\d{1,18}\z/, String.trim(v)) ->
        String.to_integer(String.trim(v))

      is_binary(v) and "number" in types ->
        number(String.trim(v)) || v

      is_binary(v) and "boolean" in types and String.downcase(String.trim(v)) in ["true", "false"] ->
        String.downcase(String.trim(v)) == "true"

      is_number(v) and "string" in types ->
        to_string(v)

      is_boolean(v) and "string" in types ->
        to_string(v)

      is_float(v) and "integer" in types and v == Float.round(v) ->
        trunc(v)

      true ->
        v
    end
  end

  defp type_ok?(v, types) do
    Enum.any?(types, fn
      "string" -> is_binary(v)
      "integer" -> is_integer(v)
      "number" -> is_number(v)
      "boolean" -> is_boolean(v)
      "object" -> is_map(v)
      "array" -> is_list(v)
      "null" -> v in [nil, :null]
      _ -> false
    end)
  end

  defp number(s) do
    case Float.parse(s) do
      {f, ""} -> if f == Float.round(f) and not String.contains?(s, ["."]), do: trunc(f), else: f
      _ -> nil
    end
  end

  # --- repair -------------------------------------------------------------------------------------------------------

  @doc "A best-effort repair of malformed JSON text: `{:ok, text}` or `:error` (no `{` or `[` in it)."
  @spec repair(String.t()) :: {:ok, String.t()} | :error
  def repair(text) do
    body = unfence(text)

    case :binary.match(body, ["{", "["]) do
      {at, _} ->
        rest = binary_part(body, at, byte_size(body) - at)
        {:ok, scan(rest, %{out: [], stack: [], str: false, esc: false, word: []})}

      :nomatch ->
        :error
    end
  end

  # the content of the first ``` fence (a language tag on its line skipped), else the text
  defp unfence(text) do
    case :binary.split(text, "```") do
      [_, after_open] ->
        inner =
          case :binary.split(after_open, "\n") do
            [tag, rest] ->
              if Regex.match?(~r/\A[A-Za-z0-9_-]*\s*\z/, tag), do: rest, else: after_open

            [_] ->
              after_open
          end

        inner |> :binary.split("```") |> hd()

      [_] ->
        text
    end
  end

  # one value, char by char; stops after the value that opened closes
  defp scan(<<>>, st), do: finish(flush_word(st))

  defp scan(<<c::utf8, rest::binary>>, %{str: true} = st) do
    st = %{st | out: [<<c::utf8>> | st.out]}

    cond do
      st.esc -> scan(rest, %{st | esc: false})
      c == ?\\ -> scan(rest, %{st | esc: true})
      c == ?" -> scan(rest, %{st | str: false})
      true -> scan(rest, st)
    end
  end

  defp scan(<<c::utf8, rest::binary>>, st) when c in ?a..?z or c in ?A..?Z do
    scan(rest, %{st | word: [<<c::utf8>> | st.word]})
  end

  defp scan(<<c::utf8, rest::binary>>, st) do
    st = flush_word(st)

    case c do
      ?" ->
        scan(rest, %{st | out: ["\"" | st.out], str: true})

      c when c in [?{, ?[] ->
        scan(rest, %{
          st
          | out: [<<c>> | st.out],
            stack: [if(c == ?{, do: "}", else: "]") | st.stack]
        })

      c when c in [?}, ?]] ->
        case st.stack do
          [] ->
            IO.iodata_to_binary(Enum.reverse(st.out))

          [close | stack] ->
            st = %{st | out: [close | drop_comma(st.out)], stack: stack}
            if stack == [], do: IO.iodata_to_binary(Enum.reverse(st.out)), else: scan(rest, st)
        end

      _ ->
        scan(rest, %{st | out: [<<c::utf8>> | st.out]})
    end
  end

  # invalid UTF-8: skip the byte
  defp scan(<<_, rest::binary>>, st), do: scan(rest, st)

  defp flush_word(%{word: []} = st), do: st

  defp flush_word(st) do
    w = st.word |> Enum.reverse() |> IO.iodata_to_binary()
    w = Map.get(%{"True" => "true", "False" => "false", "None" => "null"}, w, w)
    %{st | out: [w | st.out], word: []}
  end

  defp finish(st) do
    out = if st.str, do: ["\"" | st.out], else: st.out
    out = out |> drop_ws() |> drop_dangling()
    IO.iodata_to_binary(Enum.reverse(out, st.stack))
  end

  defp drop_ws([w | rest]) when w in [" ", "\n", "\r", "\t"], do: drop_ws(rest)
  defp drop_ws(out), do: out

  defp drop_comma(out) do
    case drop_ws(out) do
      ["," | rest] -> rest
      _ -> out
    end
  end

  # a value cut after `,` or `:` at the end
  defp drop_dangling(["," | rest]), do: drop_ws(rest)
  defp drop_dangling([":" | rest]), do: ["null", ":" | rest]
  defp drop_dangling(out), do: out

  # --- re-ask -------------------------------------------------------------------------------------------------------

  @doc "The request IR with the failed answer and a correction turn appended."
  @spec reask(IR.Request.t(), String.t(), String.t()) :: IR.Request.t()
  def reask(ir, bad, why) do
    msg =
      "Your previous answer is not valid JSON for the required format (#{why}). " <>
        "Answer again with only the corrected JSON, no prose and no code fence."

    %{
      ir
      | messages:
          ir.messages ++
            [
              %{role: :assistant, content: [{:text, bad, nil}]},
              %{role: :user, content: [{:text, msg, nil}]}
            ]
    }
  end
end
