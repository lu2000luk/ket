defmodule Ket.Krm.Config.Runtimes do
  @moduledoc """
  The rules of `runtimes[]` (26 §6.1, #548), as the agent checks them (`packages/krm/src/config/runtimes.rs`), plus
  one only the server has (number ranges are in the schema): a credential of a target is a vault reference (`vault:<secret name>`), never the value.
  """
  alias Ket.Krm.Config

  @max_targets 256
  @methods %{
    "java" => ~w(hsperfdata jolokia prometheus),
    "node" => ~w(prometheus inspector),
    "python" => ~w(prometheus py-spy),
    "go" => ~w(expvar pprof prometheus),
    "dotnet" => ~w(eventpipe dotnet-counters),
    "beam" => ~w(prometheus distribution),
    "ruby" => ~w(prometheus rbspy),
    "php" => ~w(fpm-status prometheus)
  }
  @needs_endpoint ~w(jolokia prometheus expvar pprof fpm-status)
  @needs_option %{
    "py-spy" => ["py_spy_path"],
    "rbspy" => ["rbspy_path"],
    "dotnet-counters" => ["dotnet_counters_path"],
    "distribution" => ["node", "cookie"]
  }
  # {runtime, method, the options that allow it, what it is}
  @opt_ins [
    {"beam", "distribution", ["node", "cookie"], "BEAM distribution attach"},
    {"beam", "distribution", ["allow_scheduler_wall_time"], "BEAM scheduler_wall_time flag"},
    {"python", "py-spy", ["py_spy_path"], "py-spy"},
    {"ruby", "rbspy", ["rbspy_path"], "rbspy"},
    {"node", "inspector", ["allow_inspector_signal"], "Node.js inspector signal"}
  ]
  @patterns ~w(exe name cmdline user systemd_unit container)

  @doc "The problems of a config's `runtimes` and `collectors.runtimes`: `[{path, message}]`."
  @spec problems(map()) :: [{String.t(), String.t()}]
  def problems(config) do
    targets = config["runtimes"] || []
    names = Enum.map(targets, & &1["name"])
    c = get_in(config, ["collectors", "runtimes"]) || %{}

    [
      {length(targets) > @max_targets, "runtimes", "at most #{@max_targets} targets"},
      {outside?(c["detect_interval"], 10_000, 3_600_000), "collectors.runtimes.detect_interval",
       "must be between 10s and 1h"},
      {outside?(c["interval"], 1000, 3_600_000), "collectors.runtimes.interval",
       "must be between 1s and 1h"}
      | for({t, i} <- Enum.with_index(targets), p <- target(t, i, names), do: p)
    ]
    |> failed()
  end

  defp failed(checks), do: for({true, path, msg} <- checks, do: {path, msg})

  defp target(t, i, names) do
    p = "runtimes.#{i}"
    o = t["options"] || %{}
    match = for {k, v} <- t["match"] || %{}, v != nil, do: {k, v}

    [
      {String.trim(t["name"]) == "", "#{p}.name", "must be 1 to 64 bytes"},
      {t["name"] in Enum.take(names, i), "#{p}.name",
       "another target is named #{inspect(t["name"])}"},
      {match == [] and Enum.all?([t["pid"], t["endpoint"], o["node"]], &is_nil/1), p,
       "set match, pid or endpoint, so KRM knows what to read"},
      {match != [] and t["pid"] != nil, "#{p}.pid", "set match or pid, not both"},
      {outside?(t["interval"], 1000, 3_600_000), "#{p}.interval", "must be between 1s and 1h"},
      {outside?(t["timeout"], 100, 60_000), "#{p}.timeout", "must be between 100ms and 1m"}
    ] ++
      for(
        {k, v} <- match,
        k in @patterns,
        msg = Config.pattern_problem(v),
        do: {true, "#{p}.match.#{k}", msg}
      ) ++
      method(t["runtime"], t["method"] || "auto", t, o, p) ++
      options(o, p) ++ auth(t["auth"] || %{}, p)
  end

  defp method(runtime, method, t, o, p) do
    known = @methods[runtime] || []

    [
      {method not in ["auto", "process" | known], "#{p}.method",
       "#{method} is not a method of #{runtime} (use #{Enum.join(["auto", "process" | known], ", ")})"},
      {t["endpoint"] == nil and method in @needs_endpoint, "#{p}.endpoint",
       "the #{method} method needs the endpoint to read"},
      {t["endpoint"] != nil and not endpoint?(runtime, t["endpoint"]), "#{p}.endpoint",
       "must be an http(s) URL (PHP-FPM also takes fcgi://host:port and unix:///path/to.sock)"}
      | for(
          key <- @needs_option[method] || [],
          do: {o[key] == nil, "#{p}.options.#{key}", "the #{method} method needs it"}
        )
    ]
  end

  defp endpoint?("php", "fcgi://" <> _), do: true
  defp endpoint?("php", "unix:///" <> _), do: true
  defp endpoint?(_runtime, e), do: String.starts_with?(e, ["http://", "https://"])

  defp options(o, p) do
    [
      {o["node"] != nil and not Regex.match?(~r/\A[^@]+@.+\z/s, o["node"] || ""),
       "#{p}.options.node", "must be name@host, as `node()` prints it"},
      {outside?(o["sampler_interval"], 60_000, 86_400_000), "#{p}.options.sampler_interval",
       "must be between 1m and 24h"},
      {outside?(o["command_timeout"], 1000, 300_000), "#{p}.options.command_timeout",
       "must be between 1s and 5m"},
      {o["status_path"] != nil and not String.starts_with?(o["status_path"], "/"),
       "#{p}.options.status_path", "must start with /"}
    ]
  end

  defp auth(a, p) do
    [
      {a["bearer_token"] != nil and (a["username"] != nil or a["password"] != nil), "#{p}.auth",
       "set username and password, or bearer_token, not both"}
    ]
  end

  defp outside?(nil, _lo, _hi), do: false

  defp outside?(v, lo, hi) do
    ms = Config.ms(v)
    ms == nil or ms < lo or ms > hi
  end

  @doc """
  The credentials written into `runtimes` as plain values instead of `vault:<name>`, or into the URL:
  `[{path, message}]`.
  """
  @spec literal_secrets(map()) :: [{String.t(), String.t()}]
  def literal_secrets(config) do
    for {t, i} <- Enum.with_index(List.wrap(config["runtimes"])),
        {path, message} <- literal_values(t) ++ userinfo(t["endpoint"]),
        do: {"runtimes.#{i}.#{path}", message}
  end

  defp literal_values(t) do
    for path <- ["auth.password", "auth.bearer_token", "options.cookie", "headers"],
        {path, v} <- secrets_at(t, path),
        not String.starts_with?(v, "vault:"),
        do:
          {path,
           "is a secret and configs are readable: store it with secrets.create and write vault:<secret name> here"}
  end

  defp userinfo(endpoint) do
    if is_binary(endpoint) and Regex.match?(~r"\A[^:/?#]+://[^/?#]*@", endpoint),
      do: [
        {"endpoint",
         "holds a user name or password and configs are readable: put them in auth (password: vault:<secret name>), not in the URL"}
      ],
      else: []
  end

  defp secrets_at(t, "headers"),
    do: for({k, v} <- t["headers"] || %{}, is_binary(v), do: {"headers.#{k}", v})

  defp secrets_at(t, path) do
    [group, key] = String.split(path, ".")
    v = (t[group] || %{})[key]
    if is_binary(v), do: [{path, v}], else: []
  end

  @doc """
  What a config lets KRM do inside other processes (26 §24), as `"<target>: <what>"`: the BEAM attach, py-spy, rbspy
  and the Node.js inspector signal. The audit log records changes of it.
  """
  @spec opt_ins(map() | nil) :: [String.t()]
  def opt_ins(config) do
    for t <- List.wrap((config || %{})["runtimes"]),
        {runtime, method, keys, what} <- @opt_ins,
        t["runtime"] == runtime and (t["method"] || "auto") in ["auto", method],
        Enum.all?(keys, &((t["options"] || %{})[&1] not in [nil, false])),
        do: "#{t["name"]}: #{what}"
  end
end
