defmodule Ket.Messaging.InApp.Spec do
  @moduledoc """
  Validation of an in-app message `spec` (05 §11.6) and the KIR compiled from it.

    * `trigger` (required, one of): `{"event", "where"?}`, `{"screen", "where"?}`, `{"url", "where"?}` (a path glob,
      `*` any run of characters, matched against the page path; added), `{"flag", "variant"}` (shown when the
      flag serves that variant) or `{"manual": true}` (the SDK's `show(key)`). `where` is KEX restricted to
      `ctx.*`, `device.*` and `app.*` and to the KIR the SDK micro-evaluator runs (no semver, buckets, layers or
      server lookups); its KIR and regex table travel to the SDK.
    * `audience`: KEX evaluated by Ket (cohorts, props, User Store).
    * `content`: kinds banner, modal, slide_in, tooltip and fullscreen take `title` (≤ 200) and/or `body` (≤ 4000),
      `image` (an http(s) URL) with `image_alt`, ≤ 3 `buttons` (`label`, `style` primary|secondary, `action`
      `{type: url, url, new_tab?}` with an http(s) or root-relative URL, `{type: dismiss}` or
      `{type: event, event}`), `theme` (auto|light|dark), `position` (banner top|bottom; slide_in a corner), `anchor`
      (a CSS selector; required for tooltip) and `dismissible`; `custom` any JSON object (≤ 16 KiB) for the app's own
      renderer; `survey` none.
    * `survey` (kind survey only, required): a `srv_` id or survey key of the project, stored as the id.
    * `frequency`: `max_impressions` (1..1000), `per_ms` (≥ 1000; without it `max_impressions` counts for ever),
      `min_gap_ms`, `dismiss_forever`.
    * `priority` 0..100 (default 50), `delay_ms` 0..600000, `category` marketing (default; consent and the
      env's `in_app` caps apply) or transactional, `variants_flag` with `variants` (`{variant: content overrides}`).
  """
  alias Ket.Error
  alias Ket.Feedback.Surveys
  alias Ket.Flags.Expr

  @fields ~w(trigger audience content survey frequency priority delay_ms variants_flag variants category)
  @content ~w(title body image image_alt buttons theme position anchor dismissible)
  @client_ops ~w(v has list == != in < <= > >= + - * / % neg and or not ?: fn re exists all)
  @trigger_vars %{"ctx.*" => :dyn, "device.*" => :dyn, "app.*" => :dyn}
  @positions ~w(top bottom top-left top-right bottom-left bottom-right)
  @max_spec 65_536
  @max_custom 16_384

  @doc """
  Validates `spec` of a `kind` message in `project_id`: `{:ok, spec, compiled}` (`compiled` =
  `%{"audience" => %{"kir", "regex"} | nil, "where" => %{"kir", "regex"} | nil}`) or an `invalid_input` error whose
  `details.reason` names the field.
  """
  @spec validate(String.t(), term(), String.t()) :: {:ok, map(), map()} | {:error, Error.t()}
  def validate(kind, %{} = spec, project_id) do
    spec = plain(spec)

    with :ok <- known(spec),
         :ok <- size(spec, @max_spec, "spec"),
         {:ok, trigger, where} <- trigger(spec["trigger"]),
         {:ok, audience} <- audience(spec["audience"]),
         {:ok, survey} <- survey(kind, spec["survey"], project_id),
         :ok <- content(kind, spec["content"]),
         :ok <- variants(kind, spec),
         :ok <- frequency(spec["frequency"]),
         :ok <- int("priority", spec["priority"], 0, 100),
         :ok <- int("delay_ms", spec["delay_ms"], 0, 600_000),
         :ok <- one_of("category", spec["category"], ~w(marketing transactional)) do
      spec =
        spec
        |> Map.put("trigger", trigger)
        |> then(&if(survey, do: Map.put(&1, "survey", survey), else: &1))

      {:ok, spec, %{"audience" => audience, "where" => where}}
    end
  end

  def validate(_kind, _spec, _project_id), do: invalid("spec must be an object", "spec")

  defp known(spec) do
    case Map.keys(spec) -- @fields do
      [] -> :ok
      [k | _] -> invalid("unknown spec field #{inspect(k)}", "spec")
    end
  end

  # -- trigger

  defp trigger(%{} = t) do
    case Map.keys(Map.take(t, ~w(event screen url flag manual))) do
      [kind] -> trigger(kind, t)
      _ -> invalid("trigger names one of event, screen, url, flag or manual", "trigger")
    end
  end

  defp trigger(_), do: invalid("trigger is an object", "trigger")

  defp trigger("manual", %{"manual" => true} = t), do: exact(t, ~w(manual), nil)

  defp trigger("flag", %{"flag" => f, "variant" => v} = t) when is_binary(f) and is_binary(v),
    do: exact(t, ~w(flag variant), nil)

  defp trigger(k, t) when k in ~w(event screen url) do
    name = t[k]

    if is_binary(name) and byte_size(name) in 1..200 do
      with {:ok, where} <- where(t["where"]), do: exact(t, [k, "where"], where)
    else
      invalid("trigger.#{k} is a string of 1..200 bytes", "trigger")
    end
  end

  defp trigger(k, _t), do: invalid("invalid #{k} trigger", "trigger")

  defp exact(t, keys, where) do
    case Map.keys(t) -- keys do
      [] -> {:ok, Map.take(t, keys), where}
      [k | _] -> invalid("unknown trigger field #{inspect(k)}", "trigger")
    end
  end

  defp where(nil), do: {:ok, nil}

  defp where(src) when is_binary(src) do
    case Expr.compile(src, vars: @trigger_vars) do
      {:ok, %{kir: kir, regex: regex}} ->
        if client?(kir),
          do: {:ok, %{"kir" => kir, "regex" => regex}},
          else:
            invalid(
              "trigger.where may not use semver, buckets, layers or server data (the SDK evaluates it)",
              "trigger"
            )

      {:error, %{message: m}} ->
        invalid("trigger.where: #{m}", "trigger")
    end
  end

  defp where(_), do: invalid("trigger.where is a KEX expression", "trigger")

  # the KIR the SDK micro-evaluator runs (05 §11.6): paths, literals, comparisons, logic, string functions, regex
  defp client?([op, _path]) when op in ["v", "has"], do: true
  defp client?(["fn", _name | args]), do: Enum.all?(args, &client?/1)
  defp client?(["re", a, _id]), do: client?(a)
  defp client?([op, l, _x, body]) when op in ["exists", "all"], do: client?(l) and client?(body)

  defp client?([op | args]) when is_binary(op),
    do: op in @client_ops and Enum.all?(args, &client?/1)

  defp client?(_leaf), do: true

  defp audience(nil), do: {:ok, nil}

  defp audience(src) when is_binary(src) do
    case Expr.compile(src) do
      {:ok, %{kir: kir, regex: regex}} -> {:ok, %{"kir" => kir, "regex" => regex}}
      {:error, %{message: m}} -> invalid("audience: #{m}", "audience")
    end
  end

  defp audience(_), do: invalid("audience is a KEX expression", "audience")

  # -- survey and content

  defp survey("survey", ref, project_id) when is_binary(ref) do
    case Surveys.get(project_id, ref) do
      {:ok, s} -> {:ok, s.id}
      _ -> invalid("no survey #{inspect(ref)} in this project", "survey")
    end
  end

  defp survey("survey", _ref, _project_id),
    do: invalid("a survey message names its survey (srv_ id or key)", "survey")

  defp survey(_kind, nil, _project_id), do: {:ok, nil}

  defp survey(_kind, _ref, _project_id),
    do: invalid("only a survey message names a survey", "survey")

  defp content("custom", %{} = c), do: size(c, @max_custom, "content")
  defp content("custom", _), do: invalid("a custom message's content is a JSON object", "content")
  defp content("survey", nil), do: :ok
  defp content("survey", %{} = c), do: content_keys(c)
  defp content(kind, %{} = c), do: layout(kind, c)
  defp content(_kind, _), do: invalid("content is an object with a title or body", "content")

  defp layout(kind, c) do
    with :ok <- content_keys(c),
         :ok <- text(c, "title", 200),
         :ok <- text(c, "body", 4_000),
         :ok <- text(c, "image_alt", 300),
         :ok <- text(c, "anchor", 200),
         :ok <- image(c["image"]),
         :ok <- buttons(c["buttons"]),
         :ok <- one_of("content.theme", c["theme"], ~w(auto light dark)),
         :ok <- one_of("content.position", c["position"], @positions),
         :ok <- bool("content.dismissible", c["dismissible"]) do
      required(kind, c)
    end
  end

  defp content_keys(c) do
    case Map.keys(c) -- @content do
      [] -> :ok
      [k | _] -> invalid("unknown content field #{inspect(k)}", "content")
    end
  end

  defp required(_kind, c) when not is_map_key(c, "title") and not is_map_key(c, "body"),
    do: invalid("content needs a title or a body", "content")

  defp required("tooltip", c) when not is_map_key(c, "anchor"),
    do: invalid("a tooltip needs content.anchor (a CSS selector)", "content")

  defp required(_kind, _c), do: :ok

  defp text(c, k, max) do
    case c[k] do
      nil -> :ok
      v when is_binary(v) and byte_size(v) <= max -> :ok
      _ -> invalid("content.#{k} is a string of at most #{max} bytes", "content")
    end
  end

  defp image(nil), do: :ok

  defp image(url) when is_binary(url) do
    if http?(url),
      do: :ok,
      else: invalid("content.image is an http(s) URL", "content")
  end

  defp image(_), do: invalid("content.image is an http(s) URL", "content")

  defp buttons(nil), do: :ok

  defp buttons(bs) when is_list(bs) and length(bs) <= 3 do
    if Enum.all?(bs, &button?/1),
      do: :ok,
      else:
        invalid(
          "each button is {label (1..60), action {type url|dismiss|event}, style primary|secondary}",
          "content"
        )
  end

  defp buttons(_), do: invalid("content.buttons lists at most 3 buttons", "content")

  defp button?(%{"label" => l, "action" => a} = b) when is_binary(l) and byte_size(l) in 1..60,
    do:
      Map.keys(b) -- ~w(label action style) == [] and b["style"] in [nil, "primary", "secondary"] and
        action?(a)

  defp button?(_), do: false

  defp action?(%{"type" => "dismiss"} = a), do: Map.keys(a) == ["type"]

  defp action?(%{"type" => "event", "event" => e} = a) when is_binary(e),
    do:
      Map.keys(a) -- ~w(type event) == [] and byte_size(e) in 1..200 and
        not String.starts_with?(e, "$")

  defp action?(%{"type" => "url", "url" => u} = a) when is_binary(u),
    do:
      Map.keys(a) -- ~w(type url new_tab) == [] and is_boolean(Map.get(a, "new_tab", false)) and
        (http?(u) or relative?(u))

  defp action?(_), do: false

  defp http?(u) do
    %URI{scheme: s, host: h} = URI.parse(u)
    byte_size(u) <= 2_048 and s in ["http", "https"] and is_binary(h) and h != ""
  end

  defp relative?(u),
    do:
      byte_size(u) <= 2_048 and String.starts_with?(u, "/") and
        not String.starts_with?(u, ["//", "/\\"])

  # -- variants, frequency, scalars

  defp variants(_kind, %{"variants" => v} = spec)
       when not is_map_key(spec, "variants_flag") and v != nil,
       do: invalid("variants need variants_flag", "variants")

  defp variants(kind, %{"variants_flag" => f} = spec)
       when is_binary(f) and byte_size(f) in 1..200 do
    case Map.get(spec, "variants", %{}) do
      %{} = vs ->
        Enum.find_value(vs, :ok, &variant_error(kind, spec["content"], &1))

      _ ->
        invalid("variants maps a variant to its content overrides", "variants")
    end
  end

  defp variants(_kind, %{"variants_flag" => _}),
    do: invalid("variants_flag is a flag key", "variants_flag")

  defp variants(_kind, _spec), do: :ok

  # nil when the variant's content is valid, else the error
  defp variant_error(kind, base, {_variant, over}) do
    case variant(kind, base, over) do
      :ok -> nil
      e -> e
    end
  end

  defp variant(kind, base, %{} = over), do: content(kind, Map.merge(base || %{}, over))

  defp variant(_kind, _base, _),
    do: invalid("a variant's content overrides are an object", "variants")

  defp frequency(nil), do: :ok

  defp frequency(%{} = f) do
    with [] <- Map.keys(f) -- ~w(max_impressions per_ms min_gap_ms dismiss_forever),
         :ok <- int("frequency.max_impressions", f["max_impressions"], 1, 1_000),
         :ok <- int("frequency.per_ms", f["per_ms"], 1_000, 366 * 86_400_000),
         :ok <- int("frequency.min_gap_ms", f["min_gap_ms"], 0, 366 * 86_400_000) do
      bool("frequency.dismiss_forever", f["dismiss_forever"])
    else
      [k | _] -> invalid("unknown frequency field #{inspect(k)}", "frequency")
      e -> e
    end
  end

  defp frequency(_), do: invalid("frequency is an object", "frequency")

  defp int(_k, nil, _min, _max), do: :ok
  defp int(_k, v, min, max) when is_integer(v) and v >= min and v <= max, do: :ok
  defp int(k, _v, min, max), do: invalid("#{k} is an integer in #{min}..#{max}", field(k))

  defp bool(_k, v) when is_nil(v) or is_boolean(v), do: :ok
  defp bool(k, _v), do: invalid("#{k} is a boolean", field(k))

  defp one_of(_k, nil, _values), do: :ok

  defp one_of(k, v, values),
    do:
      if(v in values,
        do: :ok,
        else: invalid("#{k} is one of #{Enum.join(values, ", ")}", field(k))
      )

  defp size(v, max, reason) do
    if byte_size(Jason.encode!(v)) <= max,
      do: :ok,
      else: invalid("#{reason} is larger than #{max} bytes", reason)
  end

  defp field(k), do: k |> String.split(".") |> hd()

  defp plain(%_{} = s), do: s |> Map.from_struct() |> plain()
  defp plain(%{} = m), do: Map.new(m, fn {k, v} -> {to_string(k), plain(v)} end)
  defp plain(l) when is_list(l), do: Enum.map(l, &plain/1)
  defp plain(v), do: v

  defp invalid(msg, reason), do: {:error, Error.new(:invalid_input, msg, %{reason: reason})}
end
