defmodule Ket.Legal.Signature do
  @moduledoc """
  A signature as it is given (22 §14.3): the signer's name, typed in one of the three bundled hands or drawn as
  strokes, and initials. Drawn ones are kept as points only: nothing a browser sends is ever used as an image or as
  markup, the page and the PDF draw the points themselves.
  """

  @hands ~w(flow note ink)
  @max_strokes 200
  @max_points 8_000
  # units of the drawing area, 600 wide
  @min_length 100
  # what the bundled PDF fonts can write (a test of runtime/render checks these ranges)
  @letters ~r/\A[\x{20}-\x{7E}\x{A0}-\x{24F}\x{370}-\x{45F}\x{1E00}-\x{1FFF}–—‘’“”…]+\z/u

  @doc "The typed hands, in the order of the PDF worker's fonts."
  def hands, do: @hands

  @doc "Whether the bundled fonts can write `text`."
  @spec letters?(String.t()) :: boolean()
  def letters?(text), do: text =~ @letters

  @doc """
  Checks `params` (`kind` `typed` or `drawn`, `name`, `hand`, `strokes`: a list or its JSON, `initials`) and returns
  the stored form, or the field and text key (`Ket.Legal.SignText`) of what is wrong. `initials?`: the document asks
  for them.
  """
  @spec build(map(), boolean()) :: {:ok, map()} | {:error, {String.t(), String.t()}}
  def build(params, initials? \\ false) do
    name = clean(params["name"])
    initials = clean(params["initials"])
    drawn? = params["kind"] == "drawn"

    with :ok <- check(String.length(name) in 2..100, "name", "err_name"),
         :ok <- check(drawn? or letters?(name), "name", "err_letters"),
         :ok <-
           check(not initials? or String.length(initials) in 1..6, "initials", "err_initials"),
         :ok <- check(initials == "" or letters?(initials), "initials", "err_letters"),
         {:ok, strokes} <- if(drawn?, do: strokes(params["strokes"]), else: {:ok, nil}) do
      {:ok,
       %{
         "kind" => if(drawn?, do: "drawn", else: "typed"),
         "name" => name,
         "hand" => if(params["hand"] in @hands, do: params["hand"], else: hd(@hands)),
         "strokes" => strokes,
         "initials" => if(initials == "", do: nil, else: String.slice(initials, 0, 6))
       }}
    end
  end

  defp check(true, _field, _key), do: :ok
  defp check(false, field, key), do: {:error, {field, key}}

  defp clean(s) when is_binary(s), do: s |> String.replace(~r/[\p{C}\s]+/u, " ") |> String.trim()
  defp clean(_), do: ""

  defp strokes(json) when is_binary(json) and byte_size(json) < 500_000 do
    case Jason.decode(json) do
      {:ok, l} when is_list(l) -> strokes(l)
      _ -> {:error, {"strokes", "err_draw"}}
    end
  end

  defp strokes(l) when is_list(l) and length(l) <= @max_strokes do
    if Enum.all?(l, &stroke?/1) and Enum.sum_by(l, &length/1) <= @max_points and
         Enum.sum_by(l, &path/1) >= @min_length,
       do: {:ok, for(s <- l, do: for([x, y] <- s, do: [round1(x), round1(y)]))},
       else: {:error, {"strokes", "err_draw"}}
  end

  defp strokes(_), do: {:error, {"strokes", "err_draw"}}

  defp stroke?(s) when is_list(s) and s != [],
    do:
      Enum.all?(
        s,
        &match?(
          [x, y]
          when is_number(x) and is_number(y) and x >= -50 and x <= 2_000 and y >= -50 and
                 y <= 2_000,
          &1
        )
      )

  defp stroke?(_), do: false

  defp path(points) do
    points
    |> Enum.zip(tl(points))
    |> Enum.sum_by(fn {[a, b], [c, d]} -> :math.sqrt((a - c) ** 2 + (b - d) ** 2) end)
  end

  defp round1(n), do: Float.round(n / 1, 1)

  @doc "What the PDF worker draws of a stored signature: `kind` `signature` or `initials`."
  @spec mark(map(), String.t()) :: map()
  def mark(sig, "initials"),
    do: %{text: sig["initials"] || initials(sig["name"]), hand: hand(sig)}

  def mark(%{"strokes" => [_ | _] = strokes}, _kind), do: %{strokes: strokes}
  def mark(sig, _kind), do: %{text: sig["name"], hand: hand(sig)}

  defp hand(sig), do: Enum.find_index(@hands, &(&1 == sig["hand"])) || 0

  @doc "The initials of a name."
  def initials(name),
    do:
      name |> String.split() |> Enum.take(4) |> Enum.map_join(&String.first/1) |> String.upcase()
end
