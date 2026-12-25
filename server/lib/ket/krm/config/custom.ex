defmodule Ket.Krm.Config.Custom do
  @moduledoc """
  The rules of KRM's custom collectors (26 §7, #549: `exec`, `scrape`, `checks`, `logs`, `otlp_local`) that the JSON
  Schema cannot say, so a mistake is refused where it is typed and not by the agent later: unique item names, a
  timeout within the interval, what each check kind needs, regexes, addresses, label keys, root. They mirror
  `validate` in `packages/krm/src/config/custom.rs`; what only the agent can tell (its metric catalog, JSON paths,
  globs) comes back as the ack's `config_error`.
  """

  alias Ket.Krm.Config

  @collectors ~w(exec scrape checks logs otlp_local)
  @min_interval 1000
  @max_interval 3_600_000

  @doc "The problems of the custom collectors in an effective config whose shape the schema accepted."
  @spec problems(map()) :: [Config.problem()]
  def problems(config) do
    c = config["collectors"] || %{}

    List.flatten([
      Enum.map(@collectors, &collector(&1, c[&1] || %{})),
      items(c, "exec", "commands", 60_000, &exec/2),
      items(c, "scrape", "targets", 30_000, &scrape/2),
      items(c, "checks", "checks", 60_000, &check/2),
      logs(c["logs"] || %{}),
      otlp_local(c["otlp_local"] || %{})
    ])
    |> Enum.reject(&is_nil/1)
  end

  defp problem(path, msg), do: %{path: path, message: msg}
  defp unless_ok(true, _path, _msg), do: nil
  defp unless_ok(_, path, msg), do: problem(path, msg)

  defp collector(name, cc) do
    base = "collectors.#{name}"

    [
      unless_ok(
        cc["deadline"] == nil,
        "#{base}.deadline",
        "has no effect here; set the timeout of each item"
      )
      | for(
          {m, %{"interval" => iv}} when iv != nil <- cc["metrics"] || %{},
          do: problem("#{base}.metrics.#{m}.interval", "set the interval of the item instead")
        )
    ]
  end

  defp items(c, collector, key, default_ms, rules) do
    cc = c[collector] || %{}
    list = cc[key] || []
    base = "collectors.#{collector}.#{key}"
    inherited = Config.ms(cc["interval"]) || default_ms

    each =
      for {item, i} <- Enum.with_index(list), path = "#{base}.#{i}" do
        [
          timing(path, Config.ms(item["interval"]) || inherited, Config.ms(item["timeout"])),
          labels(path, item["labels"] || %{}),
          rules.(path, item)
        ]
      end

    [names(base, list), each]
  end

  defp names(base, list) do
    list
    |> Enum.with_index()
    |> Enum.reduce({[], MapSet.new()}, fn {%{"name" => name}, i}, {out, seen} ->
      if MapSet.member?(seen, name),
        do:
          {[
             problem("#{base}.#{i}.name", "#{inspect(name)} is used twice; names are unique")
             | out
           ], seen},
        else: {out, MapSet.put(seen, name)}
    end)
    |> elem(0)
  end

  defp timing(path, interval, timeout) do
    [
      unless_ok(
        interval in @min_interval..@max_interval,
        "#{path}.interval",
        "must be between 1s and 1h"
      ),
      unless_ok(
        timeout == nil or (timeout > 0 and timeout <= interval),
        "#{path}.timeout",
        "must be above 0 and at most the interval"
      )
    ]
  end

  defp labels(path, labels) do
    for {k, v} <- labels do
      key? =
        byte_size(k) <= 64 and Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_.]*\z/, k) and
          k not in ["monitor", "host.name"]

      [
        unless_ok(
          key?,
          "#{path}.labels.#{k}",
          "keys are [A-Za-z_][A-Za-z0-9_.]*, at most 64 bytes, not monitor or host.name"
        ),
        unless_ok(byte_size(v) <= 256, "#{path}.labels.#{k}", "values are at most 256 bytes")
      ]
    end
  end

  defp json_paths(path, item, wanted?),
    do:
      unless_ok(
        not wanted? or map_size(item["json_paths"] || %{}) > 0,
        "#{path}.json_paths",
        ~s(name at least one metric and its path, such as {"depth": "$.depth"})
      )

  defp exec(path, x) do
    [
      unless_ok(
        match?([p | _] when p != "", x["command"]),
        "#{path}.command",
        "name the program, then its arguments"
      ),
      json_paths(path, x, x["parse"] == "json"),
      unless_ok(
        x["run_as"] != "root" or x["allow_root"] == true,
        "#{path}.run_as",
        "running as root needs allow_root: true"
      )
    ]
  end

  defp scrape(path, t) do
    auth = t["auth"] || %{}

    [
      unless_ok(
        http_url?(t["url"]),
        "#{path}.url",
        "must be an http(s) URL such as http://127.0.0.1:9100/metrics"
      ),
      json_paths(path, t, t["format"] == "json"),
      unless_ok(
        auth["username"] == nil == (auth["password"] == nil),
        "#{path}.auth",
        "set username and password together"
      ),
      unless_ok(
        auth["bearer"] == nil or auth["username"] == nil,
        "#{path}.auth",
        "set either bearer or username and password"
      ),
      for {r, j} <- Enum.with_index(t["metric_relabel"] || []) do
        relabel("#{path}.metric_relabel.#{j}", r, r["action"])
      end
    ]
  end

  defp relabel(path, r, action) do
    [
      regex("#{path}.regex", r["regex"]),
      unless_ok(
        action != "replace" or (r["target_label"] || "") != "",
        "#{path}.target_label",
        "replace needs a target_label"
      ),
      unless_ok(
        action == "replace" or (r["source_labels"] || []) != [],
        "#{path}.source_labels",
        "keep and drop need source_labels"
      )
    ]
  end

  defp check(path, k) do
    [
      target(path, k),
      unless_ok(
        k["kind"] != "tcp" or k["port"] != nil,
        "#{path}.port",
        "a tcp check needs a port"
      ),
      unless_ok(k["port"] != 0, "#{path}.port", "ports are 1 to 65535"),
      unless_ok(
        statuses?(k["expect_status"]),
        "#{path}.expect_status",
        "must be statuses or ranges such as 200-399, 418"
      ),
      regex("#{path}.expect_body", slashed(k["expect_body"])),
      regex("#{path}.expect", slashed(k["expect"])),
      unless_ok(
        k["server"] == nil or address?(k["server"], true),
        "#{path}.server",
        "must be an address such as 1.1.1.1 or 127.0.0.1:5353"
      )
    ]
  end

  defp target(path, %{"kind" => "http"} = k) do
    cond do
      not http_url?(k["url"]) ->
        problem("#{path}.url", "an http check needs an http(s) URL")

      URI.parse(k["url"]).userinfo != nil ->
        problem("#{path}.url", "put credentials in headers (authorization), not in the URL")

      true ->
        nil
    end
  end

  defp target(path, k),
    do:
      unless_ok(
        (k["host"] || "") != "" and not String.contains?(k["host"], ["/", " "]),
        "#{path}.host",
        "a #{k["kind"]} check needs a host name or address"
      )

  defp statuses?(nil), do: true

  defp statuses?(s) do
    s
    |> String.split(",")
    |> Enum.all?(fn part ->
      case Regex.run(~r/\A\s*(\d{3})(?:\s*-\s*(\d{3}))?\s*\z/, part) do
        [_, a] -> a >= "100" and a <= "599"
        [_, a, b] -> a >= "100" and a <= b and b <= "599"
        nil -> false
      end
    end)
  end

  defp logs(l) do
    base = "collectors.logs"
    files = l["files"] || []

    [
      names("#{base}.files", files),
      between("#{base}.poll_interval", l["poll_interval"], 100, 60_000, "100ms and 1m"),
      between("#{base}.rotate_wait", l["rotate_wait"], 1000, 3_600_000, "1s and 1h"),
      for({f, i} <- Enum.with_index(files), do: file("#{base}.files.#{i}", f)),
      # a leading dash would be read as a journalctl option
      for {m, i} <- Enum.with_index(get_in(l, ["journald", "matches"]) || []) do
        unless_ok(
          String.contains?(m, "=") and not String.starts_with?(m, "-"),
          "#{base}.journald.matches.#{i}",
          "must be FIELD=value"
        )
      end
    ]
  end

  defp file(path, f) do
    multiline = f["multiline"] || %{}

    [
      labels(path, f["labels"] || %{}),
      unless_ok(
        f["parse"] != "regex" or f["regex"] != nil,
        "#{path}.regex",
        "parse: regex needs a pattern"
      ),
      regex("#{path}.regex", f["regex"]),
      regex("#{path}.severity_from", slashed(f["severity_from"])),
      regex("#{path}.multiline.start_pattern", multiline["start_pattern"]),
      between("#{path}.multiline.timeout", multiline["timeout"], 100, 60_000, "100ms and 1m"),
      for key <- ~w(include exclude), {re, j} <- Enum.with_index(f[key] || []) do
        regex("#{path}.#{key}.#{j}", re)
      end
    ]
  end

  defp otlp_local(o) do
    [
      for key <- ~w(http grpc), o[key] not in [nil, "off"] do
        unless_ok(
          address?(o[key], false),
          "collectors.otlp_local.#{key}",
          "must be an address such as 127.0.0.1:4318, or off"
        )
      end,
      unless_ok(
        o["enabled"] != true or o["http"] != "off" or o["grpc"] not in [nil, "off"],
        "collectors.otlp_local",
        "set http or grpc to an address, or enabled to false"
      )
    ]
  end

  defp between(path, v, lo, hi, text) do
    ms = Config.ms(v)
    unless_ok(ms == nil or ms in lo..hi, path, "must be between #{text}")
  end

  defp http_url?(u) when is_binary(u) do
    case URI.new(u) do
      {:ok, %{scheme: s, host: h}} when s in ["http", "https"] and h not in [nil, ""] -> true
      _ -> false
    end
  end

  defp http_url?(_), do: false

  # `ip:port`, or an IP alone when the port has a default
  defp address?(a, port_optional?) do
    ip? = &match?({:ok, _}, :inet.parse_strict_address(to_charlist(&1)))

    case Regex.run(~r/\A(?:\[([^\]]+)\]|([^:]+)):(\d{1,5})\z/, a) do
      [_, v6, v4, port] ->
        ip?.(if v6 == "", do: v4, else: v6) and String.to_integer(port) <= 65_535

      nil ->
        port_optional? and ip?.(a)
    end
  end

  # the inside of `/…/`: only that form is a regex
  defp slashed("/" <> rest) when rest != "" do
    if String.ends_with?(rest, "/"), do: String.slice(rest, 0..-2//1)
  end

  defp slashed(_), do: nil

  # shortcut: PCRE here, the Rust engine in the agent; a pattern only PCRE knows (lookaround) comes back as config_error
  defp regex(_path, nil), do: nil

  # sobelow_skip ["DOS.Regex"]
  defp regex(path, src) do
    case Regex.compile(src) do
      {:ok, _} -> nil
      {:error, {msg, _}} -> problem(path, "bad regex: #{msg}")
    end
  end
end
