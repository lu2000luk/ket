defmodule Ket.UiKit.Tailwind do
  @moduledoc """
  The Tailwind v4 step of a UI compile (19 §6.1 step 5, §6.3): the standalone CLI (`KET_TAILWIND_BIN`, 4.3.5, no
  Node) compiles the item's `styles.css`, or a generated `@import "tailwindcss";` when the item uses class names
  without one, with the look theme block appended and source detection limited to the compile's directory (the
  item, its components and nothing else), minified.

  - `theme/0`: the `@theme inline` block mapping the look tokens (`--ket-*` custom properties set by the kit runtime)
    to Tailwind theme variables (`bg-ket-surface`, `text-ket-fg`, `ring-ket-accent`, `rounded-ket`, `font-ket`, …).
  - `shadow/1`: the rewrite for `sandbox: shadow`: `:root` becomes `:host`, and the `@property` registrations
    (ignored inside shadow roots) become plain initial values on `:host, :host *` (and their `::before`/`::after`)
    in the lowest layer, so every `--tw-*` variable has its default.
  """

  @theme """
  @theme inline {
    --color-ket-surface: var(--ket-surface);
    --color-ket-fg: var(--ket-fg);
    --color-ket-muted: var(--ket-muted);
    --color-ket-accent: var(--ket-accent);
    --color-ket-accent-fg: var(--ket-accent-fg);
    --color-ket-border: var(--ket-border);
    --color-ket-line: var(--ket-line);
    --color-ket-error: var(--ket-error);
    --color-ket-backdrop: var(--ket-backdrop);
    --radius-ket: var(--ket-radius);
    --font-ket: var(--ket-font);
  }
  """
  @css_load ~r/@(import|reference|source|plugin|config)\b([^;{]*)/
  @quoted ~r/["']([^"']*)["']/
  @class_use ~r/\bclass(?:Name)?\s*=|\bclsx\s*\(/
  @cmd_ms 10_000

  @doc "The look theme block appended to every Tailwind input."
  def theme, do: @theme

  @doc "Whether an item needs the Tailwind step: a `styles.css`, or class names in its code or HTML."
  @spec needed?(%{String.t() => binary()}) :: boolean()
  def needed?(files) do
    Map.has_key?(files, "styles.css") or
      Enum.any?(files, fn {p, b} ->
        Path.extname(p) in ~w(.tsx .jsx .ts .js .html) and Regex.match?(@class_use, b)
      end)
  end

  @doc """
  The Tailwind directives of a stylesheet that would run JavaScript (`@plugin`, `@config`) or read files outside
  the compile (`@import`/`@reference`/`@source` of anything but `tailwindcss` or a `./` path without `..`):
  `[{line, message}]`, empty when the stylesheet is safe to hand to the CLI.
  """
  @spec css_violations(binary()) :: [{pos_integer(), String.t()}]
  def css_violations(css) do
    for [{at, _}, {na, nl}, {ra, rl}] <- Regex.scan(@css_load, css, return: :index),
        msg = violation(binary_part(css, na, nl), binary_part(css, ra, rl)),
        msg != nil,
        do: {line_of(css, at), msg}
  end

  defp violation(d, _rest) when d in ["plugin", "config"],
    do: "@#{d} is not allowed: it runs JavaScript during the compile"

  defp violation(d, rest) do
    paths = for [_, p] <- Regex.scan(@quoted, rest), do: p

    cond do
      d == "source" and Regex.match?(~r/\A\s*(?:not\s+)?inline\s*\(/, rest) -> nil
      paths != [] and Enum.all?(paths, &css_path?/1) -> nil
      true -> "@#{d} may only name \"tailwindcss\" or a ./ path inside the item"
    end
  end

  defp css_path?("tailwindcss"), do: true
  defp css_path?("tailwindcss/" <> rest), do: not String.contains?(rest, "..")

  defp css_path?("./" <> rest),
    do: not String.contains?(rest, "\\") and ".." not in String.split(rest, "/")

  defp css_path?(_), do: false

  defp line_of(css, at),
    do: css |> binary_part(0, at) |> :binary.matches("\n") |> length() |> Kernel.+(1)

  @doc """
  The environment of a compile tool (tailwindcss, esbuild, tsc): every inherited variable cleared (the server's
  secrets never reach the child), `PATH` kept, `HOME` and `TMPDIR` set to the compile dir, plus `extra`.
  """
  @spec tool_env(String.t(), [{String.t(), String.t()}]) :: [{String.t(), String.t() | nil}]
  def tool_env(dir, extra \\ []) do
    keep = [
      {"PATH", System.get_env("PATH", "/usr/bin:/bin")},
      {"HOME", dir},
      {"TMPDIR", dir} | extra
    ]

    names = MapSet.new(keep, &elem(&1, 0))
    for({k, _} <- System.get_env(), not MapSet.member?(names, k), do: {k, nil}) ++ keep
  end

  @doc """
  Compiles `input_rel` (relative to `dir`, written by the caller) into minified CSS: `{:ok, css}` or
  `{:error, diagnostics}`. Runs under `MuonTrap.cmd` with a 10 s timeout.
  """
  @spec run(String.t(), String.t()) :: {:ok, binary()} | {:error, [map()]}
  # the output path is a fixed name inside the private compile dir
  # sobelow_skip ["Traversal.FileModule"]
  def run(dir, input_rel) do
    bin = Keyword.get(Application.get_env(:ket, :boot, []), :tailwind_bin) || "tailwindcss"
    out = "tw-out.css"

    if System.find_executable(bin) do
      args = ["-i", input_rel, "-o", out, "--minify", "--cwd", dir]

      case MuonTrap.cmd(bin, args,
             cd: dir,
             env: tool_env(dir),
             stderr_to_stdout: true,
             timeout: @cmd_ms
           ) do
        {_, 0} ->
          read_out(Path.join(dir, out))

        {_, :timeout} ->
          {:error, [diag("ui_compile_timeout", "tailwindcss timed out after 10 s")]}

        {out, _} ->
          {:error, [diag("ui_tailwind", "tailwindcss: " <> String.slice(out, 0, 2_000))]}
      end
    else
      {:error,
       [diag("ui_tool_missing", "tailwindcss is not installed (KET_TAILWIND_BIN=#{bin})")]}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_out(path) do
    case File.read(path) do
      {:ok, css} -> {:ok, css}
      {:error, _} -> {:error, [diag("ui_tailwind", "tailwindcss wrote no output")]}
    end
  end

  @property ~r/@property\s+(--[A-Za-z0-9_-]+)\s*\{([^}]*)\}/
  @initial ~r/initial-value\s*:\s*([^;]+?)\s*(?:;|$)/

  @doc """
  Rewrites Tailwind output for a shadow root: `:root` → `:host`, `@property` rules removed and their initial
  values declared on `:host, :host *` (with `::before`/`::after`) in `@layer properties`, prepended so the
  `properties` layer stays the lowest.
  """
  @spec shadow(binary()) :: binary()
  def shadow(css) do
    defaults =
      for [_, name, body] <- Regex.scan(@property, css),
          [_, v] <- [Regex.run(@initial, body)],
          uniq: true,
          do: name <> ":" <> String.trim(v)

    rest =
      css
      |> String.replace(@property, "")
      |> String.replace(~r/:root\b/, ":host")

    case defaults do
      [] ->
        rest

      _ ->
        "@layer properties{:host,:host *,:host *::before,:host *::after{" <>
          Enum.join(defaults, ";") <> "}}" <> rest
    end
  end

  defp diag(code, msg),
    do: %{"severity" => "error", "code" => code, "message" => msg, "line" => 1, "col" => 1}
end
