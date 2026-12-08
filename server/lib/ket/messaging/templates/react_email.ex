defmodule Ket.Messaging.Templates.ReactEmail do
  @moduledoc """
  React email templates (19 §10, R-38, roadmap #378): an email body written in TSX with `react-email` components,
  the fourth source format beside MJML, HTML and text. The UI compiler (`Ket.UiKit.Compile`, kind `email`) bundles
  the template with `@react-email/render`; the bundle runs on the workerd **sandbox** pool (the default pool on a
  node without sandbox processes) with no bridge context, like `Ket.Scripts.Render`.

  The helpers of `@ket/ui-kit/email` (`<V path fallback>`, `<If when>`, `<Each of as>`, `v(path)`) and, in `static`
  mode, the variables proxy the component receives as props print Liquid as tokens `[[ket<nonce>:<hex>]]`; after the
  render the tokens become Liquid again, so React never escapes it. The nonce is new per render: end-user text that
  looks like a token stays text.

    * **`static`** (front matter `render: static`, the default): `compile/3` renders once with the proxy; the result
      is an ordinary Liquid HTML (and plain text) template that #211 renders per message.
    * **`per_message`**: `compile/3` does the same render to validate the template (variables, CAN-SPAM) and keeps
      the bundle; `render_message/3` runs the component per recipient with the real variables as props within
      200 ms (`config :ket, Ket.Messaging.Templates.ReactEmail, message_ms:`). Its output is split into the
      helpers' Liquid and the component's own text, which goes in as data (`ketseg.*`, printed raw: React escaped
      it), so recipient data is never parsed as Liquid. A failure fails that delivery only.
  """
  alias Ket.Error
  alias Ket.Messaging.Templates.Context
  alias Ket.Scripts.{Bridge, Runtime}
  alias Ket.UiKit.{Compile, Manifest, Source, Vendor}

  @cache :ket_message_templates
  @compile_ms 10_000
  @message_ms 200
  @max_body 1024 * 1024
  @token ~r/\[\[ket([0-9a-f]+):([0-9a-f]*)\]\]/i
  @seg "ketseg"
  # a busy, cold or absent sandbox: the send can be retried, unlike a render exception
  @transient [
    :script_timeout,
    :script_overloaded,
    :script_unavailable,
    :script_crashed,
    :unavailable
  ]

  @worker """
  import { WorkerEntrypoint } from "cloudflare:workers";
  import { __ketRender } from "./email.js";
  export default class EmailEntrypoint extends WorkerEntrypoint {
    ping() { return "pong"; }
    manifest() { return { apiVersion: "render", hooks: [], capabilities: {}, schedules: [] }; }
    async invoke(call) {
      try {
        return { result: await __ketRender(call.input || {}), logs: [], effects: [] };
      } catch (e) {
        const message = String((e && e.message) || e);
        return { result: null, error: { name: String((e && e.name) || "Error"), message }, logs: [], effects: [] };
      }
    }
  }
  """

  @doc "The data key the per-message text segments live under."
  def segment_root, do: @seg

  @doc """
  Compiles the TSX source `src` of project `pid` (repo path `path`, for diagnostics) and renders it once in `static`
  mode. `{:ok, %{"html", "text", "render", "bundle"}, warnings}` (`html` and `text` are Liquid; `bundle` is the
  stored entry file) or `{:error, diagnostics}` (`file`, `line`, `col`, `severity`, `code`, `message`).
  """
  @spec compile(String.t() | nil, String.t(), String.t()) ::
          {:ok, map(), [map()]} | {:error, [map()]}
  def compile(nil, path, _src),
    do: {:error, [diag(path, "email_project_missing", "a React email needs a project")]}

  def compile(pid, path, src) do
    files = %{"email.tsx" => src}

    with {:ok, out, w1} <-
           Manifest.check("email", path, files, %{packages: Vendor.extra_names()}),
         {:ok, build, w2} <-
           Compile.run(%{
             project_id: pid,
             kind: "email",
             path: path,
             files: files,
             manifest: out,
             typecheck: Source.typecheck(pid),
             store: true
           }),
         nonce = nonce(),
         input = %{"mode" => "static", "nonce" => nonce, "roots" => Context.roots()},
         {:ok, r} <- invoke(pid, build["entry"], input, @compile_ms) |> rendered(path) do
      {:ok,
       %{
         "html" => liquid(r["html"], nonce),
         "text" => liquid(r["text"], nonce),
         "render" => get_in(out, ["manifest", "render"]) || "static",
         "bundle" => build["entry"]
       }, w1 ++ w2}
    end
  end

  defp rendered({:ok, %{"html" => h, "text" => t}}, _path) when is_binary(h) and is_binary(t),
    do: {:ok, %{"html" => h, "text" => t}}

  defp rendered({:ok, _}, path),
    do: {:error, [diag(path, "email_render_failed", "the render returned no HTML")]}

  defp rendered({:error, %Error{} = e}, path),
    do: {:error, [diag(path, "email_render_failed", "the React render failed: " <> e.message)]}

  @doc """
  Renders the `per_message` bundle `file` of project `pid` for one recipient (`data`: the template namespace).
  `{:ok, %{"html" => liquid, "text" => liquid}, segments}`: Liquid sources to render over `data` merged with
  `%{"ketseg" => segments}`, or `{:error, %Ket.Error{}}`: code `unavailable` when the sandbox was busy, slow or
  not running (retry later), `render_failed` when the component itself failed.
  """
  @spec render_message(String.t(), String.t(), map()) ::
          {:ok, map(), map()} | {:error, Error.t()}
  def render_message(pid, file, data) do
    nonce = nonce()
    input = %{"mode" => "per_message", "nonce" => nonce, "props" => data}

    case invoke(pid, file, input, message_ms()) do
      {:ok, %{"html" => h, "text" => t}} when is_binary(h) and is_binary(t) ->
        {hs, segs} = segmented(h, nonce, "h")
        {ts, segs2} = segmented(t, nonce, "t")
        {:ok, %{"html" => hs, "text" => ts}, Map.merge(segs, segs2)}

      {:ok, _} ->
        {:error, Error.new(:render_failed, "the React render returned no HTML")}

      {:error, %Error{code: c} = e} when c in @transient ->
        {:error, %{e | code: :unavailable, status: 503}}

      {:error, _} = e ->
        e
    end
  end

  @doc "The per-message render limit in ms (default #{@message_ms})."
  def message_ms,
    do: Keyword.get(Application.get_env(:ket, __MODULE__, []), :message_ms, @message_ms)

  @doc """
  Renders per second the sandbox pool sustains at the per-message limit (renders run one at a time per process):
  what a broadcast with a `per_message` template is throttled to (#118). At least one process is assumed.
  """
  @spec capacity() :: pos_integer()
  def capacity do
    procs = max(Runtime.ready(pool()), 1)
    procs * max(div(1000, max(message_ms(), 1)), 1)
  end

  @doc "Whether a compiled template version renders per message in any locale."
  @spec per_message?(map() | nil) :: boolean()
  def per_message?(%{"locales" => %{} = locs}),
    do: Enum.any?(Map.values(locs), &match?(%{"render" => "per_message"}, &1))

  def per_message?(_), do: false

  @doc "The Liquid of a rendered output: tokens of `nonce` decoded, everything else kept."
  @spec liquid(String.t(), String.t()) :: String.t()
  def liquid(text, nonce) do
    Regex.replace(@token, text, fn whole, n, hex ->
      case own(n, hex, nonce) do
        {:ok, liquid} -> liquid
        :error -> whole
      end
    end)
  end

  @doc false
  # tokens of `nonce` → Liquid; the text between → `{{ ketseg.<p><i> | raw }}` with the text in the segments map
  def segmented(text, nonce, prefix) do
    {parts, segs, _} =
      @token
      |> Regex.split(text, include_captures: true)
      |> Enum.reduce({[], %{}, 0}, fn piece, {acc, segs, i} ->
        case token(piece, nonce) do
          {:ok, liquid} ->
            {[liquid | acc], segs, i}

          :error when piece == "" ->
            {acc, segs, i}

          :error ->
            key = prefix <> Integer.to_string(i)
            {["{{ #{@seg}.#{key} | raw }}" | acc], Map.put(segs, key, piece), i + 1}
        end
      end)

    {parts |> Enum.reverse() |> IO.iodata_to_binary(), segs}
  end

  defp token(piece, nonce) do
    case Regex.run(@token, piece) do
      [^piece, n, hex] -> own(n, hex, nonce)
      _ -> :error
    end
  end

  defp own(n, hex, nonce) do
    if String.downcase(n) == nonce, do: Base.decode16(hex, case: :mixed), else: :error
  end

  defp nonce, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  # --- the sandbox ---------------------------------------------------------------------------------------------

  defp invoke(_pid, nil, _input, _ms),
    do: {:error, Error.new(:render_failed, "the email was compiled without a bundle")}

  defp invoke(pid, file, input, deadline_ms) do
    with {:ok, js} <- bundle(pid, file) do
      if Bridge.running?() do
        key = "ket-email:" <> binary_part(file, 0, min(12, byte_size(file))) <> ":-"

        Bridge.put_bundle(key, %{
          "mainModule" => "main.js",
          "modules" => %{"main.js" => @worker, "email.js" => js}
        })

        key
        |> Runtime.invoke("render", %{input: input},
          pool: pool(),
          deadline_ms: deadline_ms,
          max_body: @max_body
        )
        |> answer()
      else
        {:error, Error.new(:unavailable, "the scripts runtime is not running on this node")}
      end
    end
  end

  defp pool, do: if(Runtime.ready(:sandbox) > 0, do: :sandbox, else: :default)

  defp answer({:ok, %{"error" => %{"message" => m}}}),
    do: {:error, Error.new(:render_failed, m)}

  defp answer({:ok, %{"result" => %{} = r}}), do: {:ok, r}

  defp answer({:ok, _}),
    do: {:error, Error.new(:render_failed, "the email worker answered without a result")}

  defp answer({:error, _} = e), do: e

  # the bundle's JS, cached per node (files are content-addressed: never stale)
  defp bundle(pid, file) do
    key = {:react_email, pid, file}

    case Cachex.get(@cache, key) do
      {:ok, js} when is_binary(js) -> {:ok, js}
      _ -> load(pid, file, key)
    end
  catch
    :exit, _ -> load(pid, file, nil)
  end

  defp load(pid, file, key) do
    case Compile.file(pid, file) do
      {:ok, js} ->
        if key, do: Cachex.put(@cache, key, js)
        {:ok, js}

      _ ->
        {:error, Error.new(:not_found, "the compiled email #{file} is missing")}
    end
  end

  defp diag(path, code, msg),
    do: %{
      "file" => path,
      "line" => 1,
      "col" => 1,
      "severity" => "error",
      "code" => code,
      "message" => msg
    }
end
