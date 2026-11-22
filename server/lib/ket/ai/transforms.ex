defmodule Ket.AI.Transforms do
  @moduledoc """
  Message transforms (04 §25.3, OpenRouter's `transforms` field), applied to the chat IR before it is encoded for the
  target:

    * `middle-out`: keeps the system prompt, everything up to the first user turn and the last turn, and drops whole
      turns from the middle (an assistant tool call stays with its results) until the prompt plus the output
      reserve fits the target's `context_window`.
    * `truncate-tool-results`: caps each tool result's text to `max_tokens` (default #{2000}); the object form
      `{"id": "truncate-tool-results", "max_tokens": N}` sets N.
    * `strip-images-if-unsupported`: replaces image parts with `[image omitted]` when the catalog says the target
      has no `vision` capability (an unknown model keeps its images).

  The list comes from the request's `transforms` (the alias's `default_params.transforms` when the client sends
  none; `[]` turns every transform off). Without either, `middle-out` is on for targets whose context is at most
  8192 tokens (OpenRouter's behavior). Token counts are estimates from the catalog `tokenizer` family (bytes per
  token rounded down, so the estimate is high); a transform that changed nothing is not reported as applied.
  """
  alias Ket.AI.IR
  alias Ket.AI.IR.Request
  alias Ket.Error

  @names ~w(middle-out truncate-tool-results strip-images-if-unsupported)
  @auto_context 8192
  @tool_tokens 2000
  @max_entries 8
  # image / audio / file-URL parts: a fixed, high estimate (a large image is about 1.6k tokens on most providers)
  @media_tokens 1600
  @msg_overhead 4
  # bytes per token × 10, low (conservative) values per tokenizer family
  @ratios %{
    "gpt" => 35,
    "o200k" => 35,
    "cl100k" => 32,
    "claude" => 30,
    "gemini" => 35,
    "llama" => 32,
    "llama2" => 32,
    "llama3" => 32,
    "mistral" => 30,
    "qwen" => 30,
    "deepseek" => 32
  }
  @default_ratio 30

  @type t :: {String.t(), map()}
  @type limits :: %{
          context_window: pos_integer() | nil,
          max_output: pos_integer() | nil,
          default_max_tokens: pos_integer() | nil,
          vision: boolean() | nil,
          ratio: pos_integer()
        }

  @doc "The transform names."
  def names, do: @names

  @doc "The limits `run/3` reads, from a catalog entry's `data` (nil when unknown) and the provider's apiType."
  @spec limits(map() | nil, atom()) :: limits()
  def limits(data, api_type) do
    data = data || %{}
    caps = data["capabilities"]

    %{
      context_window: pos(data["context_window"]),
      max_output: pos(data["max_output"]),
      default_max_tokens: pos(data["default_max_tokens"]),
      vision: if(is_list(caps), do: "vision" in caps),
      ratio: ratio(data["tokenizer"], api_type)
    }
  end

  defp pos(n) when is_integer(n) and n > 0, do: n
  defp pos(_), do: nil

  defp ratio(family, api_type) when is_binary(family),
    do: Map.get(@ratios, String.downcase(family), ratio(nil, api_type))

  defp ratio(_, :openai), do: @ratios["gpt"]
  defp ratio(_, :anthropic), do: @ratios["claude"]
  defp ratio(_, :google), do: @ratios["gemini"]
  defp ratio(_, _), do: @default_ratio

  @doc """
  The transforms to run: `requested` is the `transforms` value (nil when absent). Unknown names, a non-list or more
  than #{@max_entries} entries are `invalid_input` (`details.reason = "invalid_transforms"`).
  """
  @spec plan(term(), limits()) :: {:ok, [t()]} | {:error, Error.t()}
  def plan(requested, lim) when requested in [nil, :null] do
    if is_integer(lim.context_window) and lim.context_window <= @auto_context,
      do: {:ok, [{"middle-out", %{}}]},
      else: {:ok, []}
  end

  def plan(requested, _lim), do: parse(requested)

  @doc "Checks a `transforms` value (alias `default_params` / `params_override` use it)."
  @spec validate(term()) :: :ok | {:error, Error.t()}
  def validate(v) when v in [nil, :null], do: :ok

  def validate(v) do
    with {:ok, _} <- parse(v), do: :ok
  end

  defp parse(list) when is_list(list) and length(list) <= @max_entries do
    Enum.reduce_while(list, {:ok, []}, fn e, {:ok, acc} ->
      case entry(e) do
        {:ok, {name, _} = t} -> {:cont, {:ok, List.keystore(acc, name, 0, t)}}
        :error -> {:halt, {:error, invalid()}}
      end
    end)
  end

  defp parse(_), do: {:error, invalid()}

  defp entry(name) when name in @names, do: {:ok, {name, %{}}}

  defp entry(%{"id" => "truncate-tool-results"} = e) do
    case Map.get(e, "max_tokens") do
      nil ->
        {:ok, {"truncate-tool-results", %{}}}

      n when is_integer(n) and n in 1..1_000_000 ->
        {:ok, {"truncate-tool-results", %{max_tokens: n}}}

      _ ->
        :error
    end
  end

  defp entry(%{"id" => name}) when name in @names, do: {:ok, {name, %{}}}
  defp entry(_), do: :error

  defp invalid,
    do:
      Error.new(
        :invalid_input,
        "transforms is a list of at most #{@max_entries} of #{Enum.join(@names, ", ")} " <>
          "(or {\"id\": \"truncate-tool-results\", \"max_tokens\": N})",
        %{reason: "invalid_transforms"}
      )

  @doc """
  Runs `transforms` over `ir` in a fixed order (strip images, truncate tool results, middle-out) and drops any
  `transforms` field from the passthrough extras. Returns the IR and the names of the transforms that changed it.
  """
  @spec run(Request.t(), [t()], limits()) :: {Request.t(), [String.t()]}
  def run(%Request{} = ir, transforms, lim) do
    ir = %{
      ir
      | passthrough_extra:
          Map.new(ir.passthrough_extra, fn
            {k, %{} = v} -> {k, Map.delete(v, "transforms")}
            kv -> kv
          end)
    }

    opts = Map.new(transforms)

    Enum.reduce(@names |> Enum.reverse(), {ir, []}, &apply_named(&1, &2, opts, lim))
    |> then(fn {ir, applied} -> {ir, Enum.reverse(applied)} end)
  end

  defp apply_named(name, {ir, applied}, opts, lim) do
    case Map.fetch(opts, name) do
      {:ok, o} ->
        new = apply_one(name, ir, o, lim)
        if new == ir, do: {ir, applied}, else: {new, [name | applied]}

      :error ->
        {ir, applied}
    end
  end

  defp apply_one("strip-images-if-unsupported", ir, _o, %{vision: false}),
    do: map_blocks(ir, fn {:image, _, c} -> {:text, "[image omitted]", c} end)

  defp apply_one("strip-images-if-unsupported", ir, _o, _lim), do: ir

  defp apply_one("truncate-tool-results", ir, o, lim) do
    max = Map.get(o, :max_tokens, @tool_tokens)

    msgs =
      Enum.map(ir.messages, fn msg ->
        %{
          msg
          | content:
              Enum.map(msg.content, fn
                {:tool_result, id, name, inner, err} ->
                  {:tool_result, id, name, cap(inner, max, lim.ratio), err}

                b ->
                  b
              end)
        }
      end)

    %{ir | messages: msgs}
  end

  defp apply_one("middle-out", ir, _o, %{context_window: ctx} = lim) when is_integer(ctx),
    do: middle_out(ir, ctx, lim)

  defp apply_one("middle-out", ir, _o, _lim), do: ir

  # --- strip images -------------------------------------------------------------------------------------------------

  defp map_blocks(ir, fun) do
    f = fn blocks -> Enum.map(blocks, &block(&1, fun)) end

    %{
      ir
      | system: f.(ir.system),
        messages: Enum.map(ir.messages, &%{&1 | content: f.(&1.content)})
    }
  end

  defp block({:tool_result, id, name, inner, err}, fun),
    do: {:tool_result, id, name, Enum.map(inner, &block(&1, fun)), err}

  defp block({:image, _, _} = b, fun), do: fun.(b)
  defp block(b, _fun), do: b

  # --- truncate tool results ----------------------------------------------------------------------------------------

  defp cap(inner, max, ratio) do
    total = blocks_tokens(inner, ratio)

    if total <= max do
      inner
    else
      budget = div(max * ratio, 10)

      {out, _} =
        Enum.map_reduce(inner, budget, fn
          {:text, t, c}, left when byte_size(t) <= left -> {{:text, t, c}, left - byte_size(t)}
          {:text, t, c}, left -> {{:text, cut(t, left), c}, 0}
          b, left -> {b, left}
        end)

      # media alone can exceed the cap: no text cut means no notice (and not "applied")
      if out == inner,
        do: inner,
        else: out ++ [{:text, "\n[truncated by Ket: #{max} of about #{total} tokens kept]", nil}]
    end
  end

  # the longest valid UTF-8 prefix of at most `bytes` bytes
  defp cut(_t, bytes) when bytes <= 0, do: ""

  defp cut(t, bytes) do
    case :unicode.characters_to_binary(binary_part(t, 0, min(bytes, byte_size(t)))) do
      s when is_binary(s) -> s
      {:incomplete, s, _} -> s
      {:error, s, _} -> s
    end
  end

  # --- middle-out -----------------------------------------------------------------------------------------------------

  defp middle_out(ir, ctx, lim) do
    reserve =
      min(
        ir.max_output_tokens || lim.default_max_tokens || min(lim.max_output || 1024, div(ctx, 4)),
        div(ctx, 2)
      )

    budget = ctx - reserve - fixed_tokens(ir, lim.ratio)
    units = units(ir.messages) |> Enum.map(&{&1, msgs_tokens(&1, lim.ratio)})
    total = units |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    if total <= budget do
      ir
    else
      {head, rest} = split_head(units)

      {middle, last} =
        case rest do
          [] -> {[], []}
          _ -> {Enum.drop(rest, -1), [List.last(rest)]}
        end

      kept = drop_middle(middle, total, budget)
      %{ir | messages: Enum.flat_map(head ++ kept ++ last, &elem(&1, 0))}
    end
  end

  # drops centre-out (the order of repeatedly removing the middle element) in one sorted pass, not O(n^2)
  defp drop_middle(middle, total, budget) do
    l = length(middle)
    indexed = Enum.with_index(middle)

    {dropped, _} =
      indexed
      |> Enum.sort_by(fn {_, i} -> {abs(2 * i - l), i} end)
      |> Enum.reduce_while({MapSet.new(), total}, fn
        _, {d, t} when t <= budget -> {:halt, {d, t}}
        {{_, n}, i}, {d, t} -> {:cont, {MapSet.put(d, i), t - n}}
      end)

    for {u, i} <- indexed, not MapSet.member?(dropped, i), do: u
  end

  # everything up to and including the first user turn is pinned
  defp split_head(units) do
    case Enum.find_index(units, fn {[m | _], _} -> m.role == :user end) do
      nil -> {Enum.take(units, 1), Enum.drop(units, 1)}
      i -> Enum.split(units, i + 1)
    end
  end

  # a turn plus the tool results that answer it
  defp units(messages) do
    messages
    |> Enum.reduce([], fn m, acc ->
      case acc do
        [u | rest] when m.role == :tool -> [[m | u] | rest]
        _ -> [[m] | acc]
      end
    end)
    |> Enum.map(&Enum.reverse/1)
    |> Enum.reverse()
  end

  # --- estimates ------------------------------------------------------------------------------------------------------

  @doc "The estimated prompt tokens of `ir` (messages, system and tools) at `ratio` (bytes per token × 10)."
  @spec estimate(Request.t(), pos_integer()) :: non_neg_integer()
  def estimate(%Request{} = ir, ratio),
    do: fixed_tokens(ir, ratio) + msgs_tokens(ir.messages, ratio)

  defp fixed_tokens(ir, ratio) do
    tools =
      if ir.tools == [],
        do: 0,
        else: tok(byte_size(IR.json(Enum.map(ir.tools, &tool_json/1))), ratio)

    blocks_tokens(ir.system, ratio) + tools
  end

  defp tool_json(t),
    do: %{"name" => t.name, "description" => t.description, "parameters" => t.parameters}

  defp msgs_tokens(msgs, ratio),
    do: msgs |> Enum.map(&(@msg_overhead + blocks_tokens(&1.content, ratio))) |> Enum.sum()

  defp blocks_tokens(blocks, ratio),
    do: blocks |> Enum.map(&block_tokens(&1, ratio)) |> Enum.sum()

  defp block_tokens({:text, t, _}, ratio), do: tok(byte_size(t), ratio)

  defp block_tokens({:document, %{data: d}, _}, ratio) when is_binary(d),
    do: tok(div(byte_size(d) * 3, 4), ratio)

  defp block_tokens({kind, _, _}, _ratio) when kind in [:image, :document], do: @media_tokens
  defp block_tokens({:audio, _}, _ratio), do: @media_tokens

  defp block_tokens({:tool_use, _id, name, input}, ratio),
    do: tok(byte_size(name) + byte_size(IR.json(input)), ratio)

  defp block_tokens({:tool_result, _id, _name, inner, _}, ratio),
    do: @msg_overhead + blocks_tokens(inner, ratio)

  defp block_tokens({:reasoning, _, r}, ratio),
    do: tok(bin(r[:text]) + bin(r[:data]) + bin(r[:signature]), ratio)

  defp block_tokens(_, _ratio), do: 0

  defp bin(b) when is_binary(b), do: byte_size(b)
  defp bin(_), do: 0

  defp tok(bytes, ratio), do: div(bytes * 10 + ratio - 1, ratio)
end
