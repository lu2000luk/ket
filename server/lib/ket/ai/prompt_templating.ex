defmodule Ket.AI.PromptTemplating do
  @moduledoc """
  "AI request templating" (04 §15.1, owner item 3k): a system prompt includes a basic prompt's text by writing
  `%{ket:prompts:<ref>}`.

    * Grammar: `%{ket:prompts:<ref>[@<label> | @<version>]}`. `<ref>` is the prompt's slug or `prm_` id, `<label>`
      a label of this environment (default `production`), `<version>` a version number (digits only, so a label made
      only of digits cannot be named here). `%%{ket:prompts:` writes a literal `%{ket:prompts:` (the escape).
    * Where: only system text: OpenAI Chat `system` / `developer` messages (string or text parts), Responses
      `instructions` and `system` / `developer` input items, Anthropic `system` (string or text blocks), Gemini
      `systemInstruction` parts. User, assistant and tool messages are never expanded, so an end user's text cannot
      pull a prompt in.
    * One pass: the inserted text is not scanned again (no recursion). At most #{16} placeholders and #{256} KB of
      inserted text per request.
    * Mode (the env's setting, else the project's, `Ket.AI.Settings.templating/2`): `off` leaves placeholders as
      sent (the default), `on` expands them and fails the request on an unknown prompt, a managed prompt or a
      malformed placeholder, `reject` fails any request whose system text has one.
    * Virtual keys may include only prompts listed in their allowed models as `ket/prompt:<slug>` (any label) or
      `ket/prompt:<slug>@<label>` (that label).

  Expansion runs after routing and before guardrails, the sticky prompt-cache key and the response cache key, so
  those see the expanded text, and a provider cache marker on a system block keeps covering it. The request log
  stores the body as sent (expanded) and the route trace a `prompts` stage naming each `<slug>@v<n>`.
  """
  alias Ket.AI.{Prompts, PromptVersion}
  alias Ket.Error

  @needle "%{ket:prompts:"
  @re ~r/%(%?)\{ket:prompts:([^}@\s]{0,80})(?:@([^}\s]{0,64}))?\}/
  @max_refs 16
  @max_bytes 256 * 1024
  @stray ~r/(?<!%)%\{ket:prompts:/
  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/

  @doc "Whether raw request bytes may hold a placeholder (a byte test before decoding)."
  @spec present?(binary()) :: boolean()
  def present?(raw) when is_binary(raw), do: :binary.match(raw, @needle) != :nomatch
  def present?(_), do: false

  @doc """
  Expands the placeholders of `body` (a decoded request of `format`) in `mode` (`"on"` or `"reject"`). `ctx` has
  `snap` (the env AI snapshot: `prompts`, `project_id`) and `auth`. Returns `{:ok, body, used}`, `used` the
  `"<slug>@v<n>"` of each prompt inserted (empty when nothing changed).
  """
  @spec expand(String.t(), atom(), map(), map()) ::
          {:ok, map(), [String.t()]} | {:error, Error.t()}
  def expand(mode, format, body, ctx) do
    st = %{mode: mode, ctx: ctx, used: [], refs: 0, bytes: 0}

    case walk(format, body, st) do
      {:ok, body, st} -> {:ok, body, st.used |> Enum.reverse() |> Enum.uniq()}
      {:error, _} = e -> e
    end
  catch
    {:templating, %Error{} = e} -> {:error, e}
  end

  @system ~w(system developer)

  defp walk(:oa_chat, %{"messages" => ms} = body, st) when is_list(ms) do
    {ms, st} = Enum.map_reduce(ms, st, &message(&1, &2, "text"))
    {:ok, %{body | "messages" => ms}, st}
  end

  defp walk(:oa_resp, body, st) do
    {body, st} =
      case body["instructions"] do
        s when is_binary(s) -> put(body, "instructions", text(s, st))
        _ -> {body, st}
      end

    case body["input"] do
      l when is_list(l) ->
        {l, st} = Enum.map_reduce(l, st, &message(&1, &2, "input_text"))
        {:ok, %{body | "input" => l}, st}

      _ ->
        {:ok, body, st}
    end
  end

  defp walk(:an_msg, body, st) do
    case body["system"] do
      s when is_binary(s) ->
        {body, st} = put(body, "system", text(s, st))
        {:ok, body, st}

      l when is_list(l) ->
        {l, st} = Enum.map_reduce(l, st, &part(&1, &2, "text"))
        {:ok, %{body | "system" => l}, st}

      _ ->
        {:ok, body, st}
    end
  end

  defp walk(:gm_gen, body, st) do
    Enum.reduce(["systemInstruction", "system_instruction"], {:ok, body, st}, fn key,
                                                                                 {:ok, b, s} ->
      case b[key] do
        %{"parts" => parts} = si when is_list(parts) ->
          {parts, s} = Enum.map_reduce(parts, s, &gm_part/2)
          {:ok, Map.put(b, key, %{si | "parts" => parts}), s}

        _ ->
          {:ok, b, s}
      end
    end)
  end

  defp walk(_format, body, st), do: {:ok, body, st}

  defp put(map, key, {value, st}), do: {Map.put(map, key, value), st}

  defp message(%{"role" => r, "content" => c} = m, st, part_type) when r in @system do
    case c do
      s when is_binary(s) ->
        put(m, "content", text(s, st))

      l when is_list(l) ->
        {l, st} = Enum.map_reduce(l, st, &part(&1, &2, part_type))
        {%{m | "content" => l}, st}

      _ ->
        {m, st}
    end
  end

  defp message(m, st, _part_type), do: {m, st}

  defp part(%{"type" => t, "text" => s} = p, st, t) when is_binary(s),
    do: put(p, "text", text(s, st))

  defp part(p, st, _t), do: {p, st}

  defp gm_part(%{"text" => s} = p, st) when is_binary(s), do: put(p, "text", text(s, st))
  defp gm_part(p, st), do: {p, st}

  # one text: every placeholder replaced in one pass (the inserted text is not scanned again)
  defp text(s, st) do
    if :binary.match(s, @needle) == :nomatch do
      {s, st}
    else
      # with include_captures the parts alternate: text, placeholder, text, ...
      {out, st} =
        @re
        |> Regex.split(s, include_captures: true)
        |> Enum.with_index()
        |> Enum.map_reduce(st, fn
          {p, i}, st when rem(i, 2) == 1 -> piece(p, st)
          {p, _}, st -> {plain(p), st}
        end)

      {IO.iodata_to_binary(out), st}
    end
  end

  # text between placeholders: a needle left here is malformed (a bad ref or label), unless escaped
  defp plain(p) do
    if Regex.match?(@stray, p),
      do: fail("a %{ket:prompts:<slug>[@<label>]} placeholder is malformed", "templating_invalid")

    String.replace(p, "%%{ket:prompts:", @needle)
  end

  defp piece("%%{ket:prompts:" <> _ = escaped, st),
    do: {binary_part(escaped, 1, byte_size(escaped) - 1), st}

  defp piece("%{ket:prompts:" <> _ = placeholder, %{mode: "reject"}) do
    fail(
      "AI request templating is off in this environment: #{placeholder} is not allowed",
      "templating_rejected"
    )
  end

  defp piece(placeholder, st) do
    # trailing unmatched groups are left out: no label
    [_all, _pct, ref | label] = Regex.run(@re, placeholder)
    {v, slug} = resolve(ref, List.first(label), placeholder, st.ctx)
    content = Prompts.text(v)
    st = %{st | refs: st.refs + 1, bytes: st.bytes + byte_size(content)}

    cond do
      st.refs > @max_refs ->
        fail("at most #{@max_refs} prompt placeholders per request", "templating_limit")

      st.bytes > @max_bytes ->
        fail("prompt placeholders insert at most 256 KB per request", "templating_limit")

      true ->
        {content, %{st | used: ["#{slug}@v#{v.number}" | st.used]}}
    end
  end

  defp resolve(ref, label, placeholder, ctx) do
    label = if label in [nil, ""], do: Prompts.default_label(), else: label

    check_ref(ref, label, placeholder, ctx.auth)
    {v, slug} = lookup(ref, label, ctx.snap)

    cond do
      not vk_allowed?(ctx.auth, slug, label) ->
        not_allowed(slug)

      v == nil ->
        fail(
          "#{placeholder}: no prompt #{ref}@#{label} in this environment",
          "templating_unknown"
        )

      v.prompt_type != "basic" ->
        fail(
          "#{placeholder}: #{slug} is a managed prompt; only basic prompts can be included",
          "templating_managed"
        )

      true ->
        {v, slug}
    end
  end

  defp check_ref(ref, label, placeholder, auth) do
    id? = match?({:ok, _}, Ket.ID.decode(ref, "prm"))

    unless id? or Regex.match?(@slug, ref),
      do: fail("#{placeholder}: the prompt is a slug or prm_ id", "templating_invalid")

    # a vk learns nothing about prompts it may not use: no lookup, and the same error for unknown ones
    if not id? and not vk_allowed?(auth, ref, label), do: not_allowed(ref)
  end

  defp not_allowed(ref) do
    throw(
      {:templating,
       Error.new(:model_not_allowed, "this key may not use prompt #{ref}", %{
         reason: "templating_prompt_not_allowed"
       })}
    )
  end

  # `@<digits>` is a version number (read through Prompts.pinned_version/3), anything else a label of the snapshot
  defp lookup(ref, label, snap) do
    if Regex.match?(~r/\A[0-9]{1,9}\z/, label) do
      case Prompts.pinned_version(snap.project_id || "", ref, String.to_integer(label)) do
        {:ok, v} -> {v, slug_of(ref, v, snap)}
        {:error, _} -> {nil, ref}
      end
    else
      labelled(ref, label, snap.prompts)
    end
  end

  defp labelled(ref, label, prompts) do
    case Map.fetch(prompts, {ref, label}) do
      {:ok, v} ->
        {v, ref}

      :error ->
        Enum.find_value(prompts, {nil, ref}, fn
          {{slug, ^label}, %PromptVersion{prompt_id: ^ref} = v} -> {v, slug}
          _ -> nil
        end)
    end
  end

  # the slug of a version reached by id (for the vk check and the trace): from any label of the snapshot
  defp slug_of(ref, v, snap) do
    if Regex.match?(@slug, ref),
      do: ref,
      else:
        Enum.find_value(snap.prompts, ref, fn
          {{slug, _}, %PromptVersion{prompt_id: id}} when id == v.prompt_id -> slug
          _ -> nil
        end)
  end

  defp vk_allowed?(%{kind: :vk, vk: vk}, slug, label) do
    allowed = Map.get(vk, :allowed, MapSet.new())

    MapSet.member?(allowed, "ket/prompt:" <> slug) or
      MapSet.member?(allowed, "ket/prompt:#{slug}@#{label}")
  end

  defp vk_allowed?(_auth, _slug, _label), do: true

  defp fail(msg, reason),
    do: throw({:templating, Error.new(:invalid_input, msg, %{reason: reason})})
end
