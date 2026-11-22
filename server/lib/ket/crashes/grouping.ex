defmodule Ket.Crashes.Grouping do
  @moduledoc """
  Grouping / fingerprinting, `grouping_version = 1` (06 §2.6): a pure function of a normalized crash
  (`Ket.Crashes.Normalize`) and the environment's compiled rules (`Ket.Crashes.Grouping.Rules`).

  1. A matching server-side fingerprint rule, else the event's own `fingerprint` array: its components, with
     `{{ default }}` expanded to the default components below (and `{{ type }}`, `{{ value }}`, `{{ transaction }}`,
     `{{ level }}` to those fields).
  2. Else, when an exception (or, for native events without exception frames, the crashed thread) has frames: for
     each of the outermost 3 exceptions its `type` plus the newest 30 grouping frames of its stack: the in-app
     frames, or all frames when none is in-app; stack rules mark frames in-app (`+app`), library (`-app`) or drop
     them from grouping (`-group`). A frame contributes, by platform:
     - javascript / node / other: the normalized path (`normalize_path/1`) and `function`;
     - python / elixir / go: `module` (else the normalized path) and `function`;
     - java: `module` (the class) and `function`, lambda and synthetic suffixes removed;
     - cocoa / native: the demangled `function` without parameters or templates, else the image basename.
     Line and column numbers never count (stable across releases).
  3. Else (no frames): `level`, the outermost exception `type` and the normalized message or exception value
     (`normalize_message/1`).

  `fingerprint = sha256(term_to_binary({1, components}, [:deterministic]))[0..15]` and the issue id is
  `Ket.ID.derive_issue(env_id, fingerprint)` (UUIDv8, 01 §4.2). A new grouping algorithm ships as a new version,
  never by editing this one: `test/fixtures/grouping` pins its output.
  """

  @version 1
  @exceptions 3
  @frames 30
  @max_rule_input 1024
  @overflow ["ket:overflow"]

  @doc "The grouping algorithm version this module implements."
  def version, do: @version

  @typedoc "What `group/2` returns."
  @type result :: %{
          fingerprint: <<_::128>>,
          components: [String.t()],
          event: map(),
          title: String.t(),
          culprit: String.t() | nil
        }

  @doc """
  Groups `event` (string keys) with `rules` (`Ket.Crashes.Grouping.Rules.compiled/0` shape; nil = none). The
  returned `event` has the stack rules applied (`in_app` updated, `-group` frames marked `"in_group": false`).
  """
  @spec group(map(), map() | nil) :: result()
  def group(event, rules \\ nil) do
    rules = rules || %{fingerprint: [], stack: []}
    event = apply_stack_rules(event, rules.stack)
    default = fn -> default_components(event) end

    components =
      case fingerprint_rule(event, rules.fingerprint) do
        nil -> custom(event["fingerprint"], event, default)
        fp -> expand(fp, event, default)
      end

    %{
      fingerprint: hash(components),
      components: components,
      event: event,
      title: title(event),
      culprit: culprit(event)
    }
  end

  @doc "The fingerprint of a component list."
  @spec hash([String.t()]) :: <<_::128>>
  def hash(components),
    do:
      binary_part(
        :crypto.hash(:sha256, :erlang.term_to_binary({@version, components}, [:deterministic])),
        0,
        16
      )

  @doc "The fingerprint of the per-environment catch-all issue that absorbs a new-issue storm (06 §2.6)."
  @spec overflow() :: <<_::128>>
  def overflow, do: hash(@overflow)

  @doc "The title the catch-all storm issue gets."
  def overflow_title, do: "Grouping overflow: too many new issues in one minute"

  # -- components

  defp custom([_ | _] = fp, event, default), do: expand(fp, event, default)
  defp custom(_, _event, default), do: default.()

  defp expand(fp, event, default) do
    Enum.flat_map(fp, fn
      "{{ default }}" -> default.()
      "{{default}}" -> default.()
      "{{ type }}" -> [outer(event)["type"] || ""]
      "{{ value }}" -> [outer(event)["value"] || event["message"] || ""]
      "{{ transaction }}" -> [event["transaction"] || ""]
      "{{ level }}" -> [event["level"] || ""]
      literal -> [literal]
    end)
  end

  @doc "The default components of an event (step 2 or 3 of the moduledoc)."
  @spec default_components(map()) :: [String.t()]
  def default_components(event) do
    platform = event["platform"]

    stacked =
      for x <- Enum.take(list(event["exception"]), -@exceptions),
          fs = grouping_frames(frames(x) ++ thread_frames(event, x)),
          fs != [] do
        ["type:" <> (x["type"] || "")] ++ Enum.map(fs, &frame_component(&1, platform))
      end

    case List.flatten(stacked) do
      [] -> message_components(event)
      components -> components
    end
  end

  # native events often put the stack on the crashed thread, not the exception
  defp thread_frames(event, x) do
    if frames(x) == [] do
      case Enum.find(list(event["threads"]), &(&1["crashed"] == true)) do
        nil -> []
        t -> frames(t)
      end
    else
      []
    end
  end

  defp frames(%{"stacktrace" => %{"frames" => fs}}) when is_list(fs), do: fs
  defp frames(_), do: []

  defp grouping_frames(frames) do
    frames = Enum.reject(frames, &(&1["in_group"] == false))
    in_app = Enum.filter(frames, &(&1["in_app"] == true))
    Enum.take(if(in_app == [], do: frames, else: in_app), -@frames)
  end

  defp message_components(event) do
    x = outer(event)
    text = event["message"] || x["value"] || ""
    [event["level"] || "", x["type"] || "", normalize_message(text)]
  end

  defp frame_component(f, platform) when platform in ["python", "elixir", "go"],
    do: (f["module"] || normalize_path(f["filename"] || f["abs_path"])) <> "|" <> fun(f)

  defp frame_component(f, "java"),
    do: jvm(f["module"] || "") <> "|" <> jvm(fun(f))

  defp frame_component(f, platform) when platform in ["cocoa", "native"] do
    case f["function"] || f["symbol"] do
      s when is_binary(s) and s != "" and s != "<unknown>" -> demangled(s)
      _ -> "pkg:" <> basename(f["package"] || "")
    end
  end

  defp frame_component(f, _platform),
    do: normalize_path(f["filename"] || f["abs_path"]) <> "|" <> fun(f)

  defp fun(f), do: f["function"] || ""

  @doc """
  A path without scheme, host, query or fragment, build-hash segments (`[.-]<6+ hex>` before an extension) as
  `<h>` and `node_modules/<pkg>@<version>` (also pnpm's `node_modules/.pnpm/<pkg>@<version>`) collapsed to
  `node_modules/<pkg>`.
  """
  @spec normalize_path(String.t() | nil) :: String.t()
  def normalize_path(nil), do: ""

  def normalize_path(path) do
    path
    |> String.replace(~r{\A[a-z][a-z0-9+.\-]*://[^/]*}i, "")
    |> String.split(["?", "#"], parts: 2)
    |> hd()
    |> String.replace(~r/[.\-][0-9a-f]{6,}(?=\.)/i, "<h>")
    |> String.replace(~r{(node_modules/(?:\.pnpm/)?(?:@[^/@]+/)?[^/@]+)@[^/]+}, "\\1")
  end

  @placeholders [
    {~r/\b\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+\-]\d{2}:?\d{2})?/, "<ts>"},
    {~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/i, "<uuid>"},
    {~r/[\w.+\-]+@[\w\-]+(?:\.[\w\-]+)+/, "<email>"},
    {~r/\b(?:\d{1,3}\.){3}\d{1,3}\b/, "<ip>"},
    {~r/\b(?:[0-9a-f]{1,4}:){2,7}[0-9a-f]{1,4}\b/i, "<ip>"},
    {~r/\b(?:0x)?[0-9a-f]{8,}\b/i, "<hex>"},
    {~r/"[^"]{17,}"|'[^']{17,}'/, "<str>"},
    {~r/\b\d+(?:\.\d+)?\b/, "<n>"}
  ]

  @doc """
  A message with its variable parts as placeholders: ISO timestamps, UUIDs, emails, IPs, hex runs of 8 or more,
  quoted strings over 16 characters and numbers.
  """
  @spec normalize_message(String.t()) :: String.t()
  def normalize_message(text) do
    text = String.slice(text, 0, @max_rule_input)
    Enum.reduce(@placeholders, text, fn {re, ph}, acc -> String.replace(acc, re, ph) end)
  end

  defp jvm(s), do: String.replace(s, ~r/\$\$Lambda\$[^.]*|\$lambda\$\d+|\$\d+/, "")

  # `foo::bar<T>(int)` -> `foo::bar`
  defp demangled(s) do
    s = s |> String.split("(", parts: 2) |> hd()
    strip_templates(s)
  end

  @doc false
  # removes every balanced `<…>` (nested ones too), unmatched brackets stay; one linear pass (a stack of outputs)
  def strip_templates(s), do: s |> strip(<<>>, []) |> String.trim()

  defp strip(<<?<, rest::binary>>, out, stack), do: strip(rest, [out, ?<], [out | stack])
  defp strip(<<?>, rest::binary>>, _out, [out | stack]), do: strip(rest, out, stack)
  defp strip(<<c, rest::binary>>, out, stack), do: strip(rest, [out, c], stack)
  defp strip(<<>>, out, _stack), do: IO.iodata_to_binary(out)

  defp basename(p), do: p |> String.split(["/", "\\"]) |> List.last()

  # -- rules

  defp fingerprint_rule(event, rules) do
    Enum.find_value(rules, fn %{match: m, fingerprint: fp} -> if matches?(m, event), do: fp end)
  end

  defp matches?(m, event) do
    x = outer(event)
    frames = Enum.flat_map(list(event["exception"]), &frames/1)

    Enum.all?([
      m[:type] == nil or m.type == x["type"],
      re?(m[:value], x["value"] || event["message"]),
      m[:path] == nil or Enum.any?(frames, &re?(m.path, path(&1))),
      m[:function] == nil or Enum.any?(frames, &re?(m.function, fun(&1))),
      m[:tag] == nil or tag?(event, m.tag)
    ])
  end

  defp tag?(event, {k, v}), do: is_map(event["tags"]) and event["tags"][k] == v

  # an absent matcher matches; a value is capped before a (trusted, admin-written) regex runs on it
  defp re?(nil, _value), do: true
  defp re?(re, value), do: Regex.match?(re, cap(value || ""))

  defp path(f), do: f["filename"] || f["abs_path"]

  defp cap(s), do: String.slice(s, 0, @max_rule_input)

  @doc "Applies stack rules (`+app` / `-app` / `-group`) to every frame of the event's exceptions and threads."
  @spec apply_stack_rules(map(), list()) :: map()
  def apply_stack_rules(event, []), do: event

  def apply_stack_rules(event, rules) do
    event
    |> update_stacks("exception", rules)
    |> update_stacks("threads", rules)
  end

  defp update_stacks(event, key, rules) do
    case event[key] do
      list when is_list(list) -> Map.put(event, key, Enum.map(list, &update_stack(&1, rules)))
      _ -> event
    end
  end

  defp update_stack(%{"stacktrace" => %{"frames" => fs} = st} = x, rules) when is_list(fs),
    do: %{x | "stacktrace" => %{st | "frames" => Enum.map(fs, &stack_rule(&1, rules))}}

  defp update_stack(x, _rules), do: x

  defp stack_rule(frame, rules) do
    case Enum.find(rules, &frame_matches?(&1.match, frame)) do
      %{action: "+app"} -> Map.put(frame, "in_app", true)
      %{action: "-app"} -> Map.put(frame, "in_app", false)
      %{action: "-group"} -> Map.put(frame, "in_group", false)
      nil -> frame
    end
  end

  defp frame_matches?(m, f),
    do: re?(m[:path], path(f)) and re?(m[:function], fun(f)) and re?(m[:package], package(f))

  defp package(f), do: f["package"] || f["module"]

  # -- title and culprit

  @doc "`Type: value` of the outermost exception, else the message's first line, else `<unlabeled event>`."
  @spec title(map()) :: String.t()
  def title(event) do
    x = outer(event)

    {x["type"], x["value"] || event["message"]}
    |> title_text()
    |> String.split("\n", parts: 2)
    |> hd()
    |> String.slice(0, 200)
  end

  defp title_text({t, v}) when is_binary(t) and is_binary(v) and v != "", do: t <> ": " <> v
  defp title_text({t, _}) when is_binary(t) and t != "", do: t
  defp title_text({_, v}) when is_binary(v) and v != "", do: v
  defp title_text(_), do: "<unlabeled event>"

  @doc "`function (file)` of the newest in-app frame of the outermost exception (else its newest frame), or nil."
  @spec culprit(map()) :: String.t() | nil
  def culprit(event) do
    fs = event |> outer() |> frames()

    case List.last(Enum.filter(fs, &(&1["in_app"] == true))) || List.last(fs) do
      nil ->
        event["transaction"]

      f ->
        file = f["filename"] || f["module"] || f["abs_path"]
        name = f["function"] || "?"
        String.slice(if(file, do: "#{name} (#{normalize_path(file)})", else: name), 0, 200)
    end
  end

  defp outer(event), do: List.last(list(event["exception"])) || %{}

  defp list(l) when is_list(l), do: l
  defp list(_), do: []
end
