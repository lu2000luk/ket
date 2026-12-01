defmodule Ket.Icons.Svg do
  @moduledoc """
  Rebuilds an uploaded SVG icon from an allowlist (owner item 3n): shape, gradient, clip and mask elements with
  their geometry and presentation attributes. Everything else is dropped with its subtree (scripts, foreignObject,
  images, links, animation, event handlers), comments and the XML declaration go, `href`s may only point inside the
  file (`#id`), and `url(…)` in attributes and `<style>` only at `#id` (character references there are dropped too).
  A DOCTYPE, entity or CDATA section, or a file that does not parse as tags, is refused. The output is serialized
  from the parsed tokens, so nothing that was not understood passes through.
  """

  @elements ~w(svg g path circle ellipse rect line polyline polygon defs linearGradient radialGradient stop clipPath
               mask title desc symbol use style)
  @attrs ~w(id class style viewBox width height x y x1 y1 x2 y2 cx cy r rx ry fx fy fr d points pathLength
            transform fill fill-opacity fill-rule stroke stroke-width stroke-linecap stroke-linejoin
            stroke-miterlimit stroke-dasharray stroke-dashoffset stroke-opacity opacity clip-path clip-rule mask
            offset stop-color stop-opacity gradientUnits gradientTransform spreadMethod clipPathUnits maskUnits
            maskContentUnits href xlink:href xmlns xmlns:xlink version preserveAspectRatio color display
            visibility vector-effect shape-rendering paint-order)
  @text_parents ~w(title desc style)
  @svg_ns "http://www.w3.org/2000/svg"
  @xlink_ns "http://www.w3.org/1999/xlink"

  @token ~r/<!--.*?-->|<\?.*?\?>|<![^>]*>|<\/?[A-Za-z][^<>]*>|[^<]+/s
  @tag ~r/\A<([A-Za-z][A-Za-z0-9:_.-]*)((?:\s+[A-Za-z_:][A-Za-z0-9_:.-]*\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*(\/?)>\z/s
  @attr ~r/([A-Za-z_:][A-Za-z0-9_:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')/
  @close ~r/\A<\/([A-Za-z][A-Za-z0-9:_.-]*)\s*>\z/
  @entity ~r/&(?!(?:amp|lt|gt|quot|apos|#[0-9]{1,7}|#x[0-9A-Fa-f]{1,6});)/
  # a url() reference that is not to an id in the file, an import, a backslash escape, a script scheme, or a
  # character reference (the browser decodes it, so `u&#114;l(` would hide a url( from the check)
  @unsafe ~r/url\s*\(\s*['"]?\s*[^#'"\s]|@import|\\|javascript:|expression\s*\(|&#/i

  @doc "The sanitized SVG, `{:error, :not_svg}` when it is not one, or `{:error, message}` when it is refused."
  @spec sanitize(binary()) :: {:ok, binary()} | {:error, :not_svg | String.t()}
  def sanitize(bin) when is_binary(bin) do
    cond do
      not String.valid?(bin) -> {:error, :not_svg}
      not (bin =~ ~r/<svg[\s>]/) -> {:error, :not_svg}
      true -> bin |> String.trim_leading("﻿") |> tokens() |> build()
    end
  end

  defp tokens(bin) do
    toks = @token |> Regex.scan(bin) |> Enum.map(&hd/1)

    if IO.iodata_length(toks) == byte_size(bin),
      do: {:ok, toks},
      else: {:error, "the SVG does not parse"}
  end

  defp build({:error, _} = e), do: e

  defp build({:ok, toks}) do
    toks
    |> Enum.reduce_while(%{out: [], stack: [], skip: 0, root?: false}, &step/2)
    |> finish()
  end

  defp finish({:error, _} = e), do: e
  defp finish(%{stack: [_ | _]}), do: {:error, "the SVG does not parse"}
  defp finish(%{root?: false}), do: {:error, :not_svg}
  defp finish(%{out: out}), do: {:ok, out |> Enum.reverse() |> IO.iodata_to_binary()}

  defp step("<!--" <> _, s), do: {:cont, s}
  defp step("<?" <> _, s), do: {:cont, s}

  defp step("<!" <> _, _s),
    do: {:halt, {:error, "an SVG with a DOCTYPE, entities or CDATA is refused"}}

  defp step("</" <> _ = tok, s), do: close(Regex.run(@close, tok), s)
  defp step("<" <> _ = tok, s), do: open(Regex.run(@tag, tok), s)
  defp step(text, s), do: {:cont, text(text, s)}

  defp open(nil, _s), do: {:halt, {:error, "the SVG does not parse"}}

  # inside a dropped subtree: count its depth only
  defp open([_, _name, _attrs, "/"], %{skip: n} = s) when n > 0, do: {:cont, s}
  defp open([_, _name, _attrs, _], %{skip: n} = s) when n > 0, do: {:cont, %{s | skip: n + 1}}

  defp open([_, name, attrs, self], s) do
    cond do
      name not in @elements -> {:cont, if(self == "/", do: s, else: %{s | skip: 1})}
      s.stack == [] and (name != "svg" or s.root?) -> {:halt, {:error, :not_svg}}
      true -> {:cont, emit_open(name, attrs(attrs, s.stack == []), self == "/", s)}
    end
  end

  defp emit_open(name, attrs, self?, s) do
    attrs = Enum.map(attrs, fn {k, v} -> [" ", k, "=\"", v, "\""] end)
    tag = ["<", name, attrs, if(self?, do: "/>", else: ">")]
    s = %{s | out: [tag | s.out], root?: true}
    if self?, do: s, else: %{s | stack: [name | s.stack]}
  end

  defp close(nil, _s), do: {:halt, {:error, "the SVG does not parse"}}
  defp close(_, %{skip: n} = s) when n > 0, do: {:cont, %{s | skip: n - 1}}

  defp close([_, name], %{stack: [name | rest]} = s),
    do: {:cont, %{s | out: [["</", name, ">"] | s.out], stack: rest}}

  defp close(_, _s), do: {:halt, {:error, "the SVG does not parse"}}

  defp text(_text, %{skip: n} = s) when n > 0, do: s

  defp text(text, %{stack: [parent | _]} = s) do
    cond do
      String.trim(text) == "" -> %{s | out: [text | s.out]}
      parent == "style" and text =~ @unsafe -> s
      parent in @text_parents -> %{s | out: [escape(text) | s.out]}
      true -> s
    end
  end

  # text outside the root (whitespace after the declaration) is dropped
  defp text(_text, s), do: s

  defp attrs(raw, root?) do
    kept =
      for [_, k | vs] <- Regex.scan(@attr, raw),
          v = Enum.join(vs),
          k in @attrs,
          safe?(k, v),
          do: {k, escape(v)}

    if root? and not List.keymember?(kept, "xmlns", 0),
      do: [{"xmlns", @svg_ns} | kept],
      else: kept
  end

  defp safe?("xmlns", v), do: v == @svg_ns
  defp safe?("xmlns:xlink", v), do: v == @xlink_ns
  defp safe?(href, v) when href in ["href", "xlink:href"], do: v =~ ~r/\A#[A-Za-z0-9_.:-]+\z/
  defp safe?(_k, v), do: not (v =~ @unsafe)

  defp escape(v) do
    v
    |> String.replace(@entity, "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end
end
