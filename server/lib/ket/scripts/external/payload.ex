defmodule Ket.Scripts.External.Payload do
  @moduledoc """
  The body an external script's tool gets (12 §5.3): the hook's ctx with PII masked and cut to the size limit.

  `mask/2` replaces with `‹pii›`: every value under a property tagged PII in the project (`Ket.Events.pii_properties/1`),
  under a contact or address key (email, phone, postal address, IP), a person's name inside user and property maps,
  and every email or IP address found in other text. Ids (`id`, `appId`, `anonymousId`, `user_id`…) stay, so the
  workflow can call back: an app that uses emails as user ids sends them.

  `fit/2` cuts a value to a number of JSON bytes field by field: small fields stay whole, the large ones share what is
  left (strings are shortened, lists lose their tail, a field with no room left becomes null).
  """

  alias Ket.Compliance.PII

  @mask "‹pii›"

  @keys ~w(email emailaddress mail phone phonenumber mobile tel ip ipaddress clientip remoteip remoteaddr
    firstname lastname fullname givenname familyname middlename displayname address streetaddress street
    addressline1 addressline2 postalcode postcode zip zipcode birthdate dateofbirth dob latitude longitude
    xforwardedfor xrealip cfconnectingip trueclientip forwarded cookie setcookie authorization)
  @person ~w(name username)
  @ids ~w(id appid userid appuserid anonymousid distinctid sessionid deviceid)
  # maps that describe a person: `name` in them is a name, not an event's or a job's
  @subject ~w(user users member props properties traits profile contact customer person client set setonce)

  @email ~r/[A-Za-z0-9._%+\-]+@[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9\-]+)+/

  @doc "`value` (JSON-shaped, string keys) with PII replaced; `tagged` are the project's PII property names."
  @spec mask(term(), Enumerable.t()) :: term()
  def mask(value, tagged), do: walk(value, MapSet.new(tagged), false)

  defp walk(%{} = m, tagged, subject?) do
    Map.new(m, fn {k, v} -> {k, field(k, fold(k), v, tagged, subject?)} end)
  end

  defp walk(l, tagged, subject?) when is_list(l), do: Enum.map(l, &walk(&1, tagged, subject?))
  defp walk(s, _tagged, _subject?) when is_binary(s), do: text(s)
  defp walk(v, _tagged, _subject?), do: v

  defp field(_k, _f, nil, _tagged, _subject?), do: nil

  defp field(k, f, v, tagged, subject?) do
    if MapSet.member?(tagged, k) or f in @keys, do: @mask, else: untagged(f, v, tagged, subject?)
  end

  # an id stays as it is, even when it looks like an email address
  defp untagged(f, v, _tagged, _subject?) when f in @ids and not is_map(v) and not is_list(v),
    do: v

  defp untagged(f, v, _tagged, true) when f in @person and not is_map(v), do: @mask
  defp untagged(f, v, tagged, subject?), do: walk(v, tagged, subject? or f in @subject)

  # `first_name`, `firstName` and `First-Name` are one key
  defp fold(k), do: k |> String.downcase() |> String.replace(~r/[^a-z0-9]/, "")

  defp text(s) do
    if match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(s))),
      do: @mask,
      else: s |> String.replace(@email, @mask) |> mask_ips()
  rescue
    # not UTF-8: nothing to match
    _ -> s
  end

  defp mask_ips(s) do
    case PII.hits(:ip_address, s) do
      [] -> s
      hits -> String.replace(s, Enum.map(hits, fn {at, n} -> binary_part(s, at, n) end), @mask)
    end
  end

  @doc "`value` cut to at most `max` bytes of JSON."
  @spec fit(term(), integer()) :: term()
  def fit(value, max) do
    if size(value) <= max, do: value, else: cut(value, max)
  end

  defp cut(s, max) when is_binary(s) and max > 16, do: shorten(s, max - 5)

  defp cut(l, max) when is_list(l) and max > 2 do
    l
    |> Enum.reduce_while({[], max - 2}, fn v, {acc, left} ->
      n = size(v) + 1
      if n <= left, do: {:cont, {[v | acc], left - n}}, else: {:halt, {partial(acc, v, left), 0}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp cut(%{} = m, max) when max > 2 do
    # smallest first: each field may use an equal share of what the ones before it left
    fields = Enum.sort_by(m, fn {_, v} -> size(v) end)

    {kept, _left} =
      fields
      |> Enum.with_index()
      |> Enum.reduce({%{}, max - 2}, fn {{k, v}, i}, {acc, left} ->
        key = size(k) + 2
        value = fit(v, div(left, length(fields) - i) - key)
        n = key + size(value)
        if n <= left, do: {Map.put(acc, k, value), left - n}, else: {acc, left}
      end)

    kept
  end

  defp cut(_v, _max), do: nil

  # the first element that does not fit is cut too when there is room for something of it
  defp partial(acc, v, left) when left > 256 and (is_map(v) or is_binary(v)),
    do: [fit(v, left - 1) | acc]

  defp partial(acc, _v, _left), do: acc

  # escapes make the JSON longer than the text: halve until it fits
  defp shorten(s, max) do
    part = s |> binary_part(0, min(byte_size(s), max)) |> valid()
    if size(part) <= max + 2, do: part <> "…", else: shorten(part, div(max * 3, 4))
  end

  # a cut inside a UTF-8 sequence loses that character
  defp valid(s) do
    case :unicode.characters_to_binary(s) do
      ok when is_binary(ok) -> ok
      {_, ok, _} -> ok
    end
  end

  defp size(v), do: v |> Jason.encode_to_iodata!() |> IO.iodata_length()
end
