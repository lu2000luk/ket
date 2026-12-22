defmodule Ket.DataRequests.Input do
  @moduledoc """
  Checks what a requester sent against the published form (14 §14.1-§14.3): the request type, the jurisdiction, who
  they say they are, the answers and the documents. Nothing here looks at who exists, and an error names every field
  that is wrong with a code, never the value.
  """
  alias Ket.Compliance.Jurisdictions
  alias Ket.DataRequests.{Copy, Definition, Files, Form}
  alias Ket.{Error, Keys}

  @email ~r/\A[^\s<>@,;"]+@[^\s<>@,;"]+\.[^\s<>@,;".]+\z/
  @max_identity 512

  @doc """
  The checked `input` of `Ket.DataRequests.Submissions.submit/3`: `type` (its settings), `jurisdiction`, `identity`,
  `answers`, `files` and `token_user` (the app user id of a valid user token).
  """
  @spec check(Form.t(), map(), map()) :: {:ok, map()} | {:error, Error.t()}
  def check(f, input, client) do
    with {:ok, token_user} <- token_user(f, input[:user_token]) do
      chosen = request_type(f, input[:type])
      # without a type only the fields every type asks for can be judged
      type = if match?({:ok, _}, chosen), do: elem(chosen, 1), else: %{}

      parts = [
        type: chosen,
        jurisdiction: jurisdiction(f, type, input[:jurisdiction], client[:region]),
        identity: identity(f, type, input, token_user, client[:verified_by]),
        answers: answers(f, type, input[:answers] || %{}),
        files: files(f, type, input[:files] || [])
      ]

      with {:ok, values} <- together(parts),
           do: {:ok, Map.merge(values, %{type: type["type"], token_user: token_user})}
    end
  end

  # every wrong part at once, so one round trip shows them all
  defp together(parts) do
    case for({_, {:error, e}} <- parts, do: e.details.fields) do
      [] -> {:ok, Map.new(parts, fn {k, {:ok, v}} -> {k, v} end)}
      fields -> fields |> Enum.reduce(&Map.merge/2) |> errors()
    end
  end

  @doc "Whether `s` looks like an email address."
  @spec email?(term()) :: boolean()
  def email?(s), do: is_binary(s) and byte_size(s) <= 254 and s =~ @email

  defp request_type(f, type) do
    case Definition.type(f, type || "") do
      %{"enabled" => true} = t -> {:ok, t}
      _ -> error("type", "invalid_option")
    end
  end

  defp jurisdiction(f, type, given, region) do
    j = f.jurisdictions

    case j["selector"] do
      "fixed" -> offered(j["fixed"], [j["fixed"]], type)
      "geo" -> offered(given || suggest(f, region), j["enabled"], type)
      _ -> offered(given, j["enabled"], type)
    end
  end

  defp offered(nil, _all, _type), do: error("jurisdiction", "required")

  defp offered(chosen, all, type) do
    if chosen in all and chosen in (type["jurisdictions"] || all),
      do: {:ok, chosen},
      else: error("jurisdiction", "invalid_option")
  end

  @doc "The jurisdiction preselected for a request region: its own when the form offers it, else `other` or the first."
  @spec suggest(Form.t(), String.t() | nil) :: String.t()
  def suggest(f, region) do
    enabled = f.jurisdictions["enabled"]
    j = Jurisdictions.of_region(region)

    cond do
      f.jurisdictions["selector"] == "fixed" -> f.jurisdictions["fixed"]
      j in enabled -> j
      "other" in enabled -> "other"
      true -> hd(enabled)
    end
  end

  defp token_user(f, token) do
    case {f.verification["user_token"], token} do
      {"required", t} when t in [nil, ""] ->
        {:error, Error.new(:unauthenticated, "sign in first: this form needs a user token")}

      {_, t} when t in [nil, ""] ->
        {:ok, nil}

      {"off", _} ->
        {:ok, nil}

      {_, t} ->
        case Keys.verify_user_token(f.env_id, t) do
          {:ok, user} -> {:ok, user}
          _ -> {:error, Error.new(:unauthenticated, "the user token is invalid or has expired")}
        end
    end
  end

  # `proven`: a user token or the app's word says who it is, so no field is required and no email check runs. The
  # token's user replaces a typed id: only the token proves one
  defp identity(f, type, input, token_user, vouched) do
    given = input[:identity] || %{}
    given = if token_user, do: Map.put(given, "app_user_id", token_user), else: given
    proven = token_user != nil or vouched != nil

    asked =
      for x <- Definition.fields(f, type["type"]), x["kind"] in Definition.identity_kinds(), do: x

    fields = asked ++ unasked(asked, token_user, vouched)

    value = fn x ->
      identity_value(x["kind"], trim(given[x["kind"]]), x["required"] && not proven)
    end

    need_email = not proven and Definition.email_mode(f, type["type"]) != "off"

    with {:ok, map} <- collect(fields, value), do: enough(map, asked, need_email)
  end

  # who is proven may be a user the form has no field for
  defp unasked(asked, token_user, vouched) do
    may =
      if(vouched, do: ["email"], else: []) ++
        if(token_user || vouched, do: ["app_user_id"], else: [])

    for k <- may -- Enum.map(asked, & &1["key"]), do: %{"key" => k, "kind" => k}
  end

  defp enough(map, [], _need_email) when map == %{}, do: error("email", "required")
  defp enough(map, [first | _], _need_email) when map == %{}, do: error(first["key"], "required")
  defp enough(map, _asked, true) when not is_map_key(map, "email"), do: error("email", "required")
  defp enough(map, _asked, _need_email), do: {:ok, map}

  # `%{key => value}` of the fields that have one, or every field's error
  defp collect(fields, value) do
    checked = for x <- fields, do: {x["key"], value.(x)}

    case for({k, {:error, code}} <- checked, into: %{}, do: {k, code}) do
      wrong when wrong == %{} ->
        {:ok, for({k, {:ok, v}} <- checked, v != nil, into: %{}, do: {k, v})}

      wrong ->
        errors(wrong)
    end
  end

  defp identity_value(_k, nil, true), do: {:error, "required"}
  defp identity_value(_k, nil, _), do: {:ok, nil}
  defp identity_value(_k, v, _) when byte_size(v) > @max_identity, do: {:error, "too_long"}

  defp identity_value("email", v, _),
    do: if(email?(v), do: {:ok, v}, else: {:error, "invalid_email"})

  defp identity_value(_k, v, _), do: {:ok, v}

  defp trim(v) when is_binary(v) do
    v =
      if String.valid?(v),
        do: v |> String.replace(~r/[\x00-\x1f\x7f]/, "") |> String.trim(),
        else: ""

    if v == "", do: nil, else: v
  end

  defp trim(_), do: nil

  # -- answers

  defp answers(f, type, given) do
    fields =
      f
      |> Definition.fields(type["type"])
      |> Enum.filter(&(&1["kind"] in (Definition.custom_kinds() -- ["file"])))

    with {:ok, map} <- collect(fields, &answer(&1, given[&1["key"]])) do
      if byte_size(Jason.encode!(map)) > f.protection["max_answer_bytes"],
        do: error(biggest(map), "too_long"),
        else: {:ok, map}
    end
  end

  defp biggest(map),
    do: map |> Enum.max_by(fn {_, v} -> v |> Jason.encode!() |> byte_size() end) |> elem(0)

  defp answer(%{"required" => true, "kind" => "checkbox"}, v)
       when v not in [true, "true", "on", "1"],
       do: {:error, "required"}

  defp answer(%{"kind" => "checkbox"}, v), do: {:ok, v in [true, "true", "on", "1"]}

  defp answer(%{"required" => true}, v) when v in [nil, "", []], do: {:error, "required"}
  defp answer(_field, v) when v in [nil, "", []], do: {:ok, nil}

  defp answer(%{"kind" => "multi_select"} = field, v) when is_list(v) or is_binary(v) do
    values = v |> List.wrap() |> Enum.uniq()
    if values -- options(field) == [], do: {:ok, values}, else: {:error, "invalid_option"}
  end

  defp answer(%{"kind" => "select"} = field, v),
    do: if(v in options(field), do: {:ok, v}, else: {:error, "invalid_option"})

  defp answer(%{"kind" => "date"}, v) do
    case is_binary(v) && Date.from_iso8601(v) do
      {:ok, d} -> {:ok, Date.to_iso8601(d)}
      _ -> {:error, "invalid_date"}
    end
  end

  defp answer(field, v) when is_binary(v) do
    v = if String.valid?(v), do: v |> String.replace("\0", "") |> String.trim(), else: ""
    if v == "" and field["required"], do: {:error, "required"}, else: {:ok, if(v != "", do: v)}
  end

  defp answer(_field, _v), do: {:error, "invalid_option"}

  defp options(field), do: Enum.map(field["options"], & &1["value"])

  defp files(f, type, given) do
    fields = f |> Definition.fields(type["type"]) |> Enum.filter(&(&1["kind"] == "file"))
    keys = Enum.map(fields, & &1["key"])
    # a page without JavaScript also sends what was chosen for another request type
    other = for x <- f.fields, x["kind"] == "file", x["key"] not in keys, do: x["key"]
    given = Enum.reject(given, &(&1.field in other))

    missing =
      for x <- fields,
          x["required"] and not Enum.any?(given, &(&1.field == x["key"])),
          into: %{},
          do: {x["key"], "required"}

    if missing == %{}, do: check_files(f, given, keys), else: errors(missing)
  end

  @doc "Checks uploaded `given` (`[%{field, data}]`) for the fields `keys`: count, size and type."
  @spec check_files(Form.t(), [map()], [String.t()]) :: {:ok, [map()]} | {:error, Error.t()}
  def check_files(f, given, keys) do
    p = f.protection

    bad =
      Enum.find_value(given, fn %{field: k, data: d} ->
        cond do
          k not in keys -> {k, "invalid_option"}
          byte_size(d) > p["max_file_bytes"] -> {k, "file_size"}
          Files.sniff(d) == :error -> {k, "file_type"}
          true -> nil
        end
      end)

    cond do
      length(given) > p["max_files"] -> error(hd(given).field, "file_count")
      bad -> error(elem(bad, 0), elem(bad, 1))
      true -> {:ok, given}
    end
  end

  @doc "`invalid_input` for one field: `details.fields` is `%{key => code}`, the codes of the `error.*` strings."
  @spec error(String.t(), String.t()) :: {:error, Error.t()}
  def error(key, code), do: errors(%{key => code})

  defp errors(fields) do
    message =
      Enum.map_join(fields, "; ", fn {k, code} -> "#{k}: #{Copy.strings()["error." <> code]}" end)

    {:error, Error.new(:invalid_input, message, %{fields: fields})}
  end
end
