defmodule Ket.Scripts.Render do
  @moduledoc """
  The server render worker (15 §6.3): `runtime/render` (bundled into `priv/runtime/render/render.js`, a Ket-owned
  worker beside the script shim) turns an insight or SQL result into the shared shaper's table and an ECharts SVG.
  It runs on the **sandbox** workerd pool (the default pool only on a node without sandbox processes), like
  scratch runs and `scripts.test`, with no bridge context: every bridge call and fetch it made would be refused,
  and a render that runs past its deadline is killed by the watchdog on a sandbox process, never a production one.

  Limits: input ≤ 16 MiB (JSON), the worker's answer ≤ 8 MiB (the host transport cap), 20 s per render; at most
  `KET_RENDER_MAX_CONCURRENCY` renders per node (default 2), the rest wait up to 10 s, then `render_busy` (429).

  shortcut: the worker draws SVG and shapes tables; PNG (`@resvg/resvg-wasm`) and PDF (`pdf-lib`) need dependencies
  not yet in the lockfile (plan 15 §6.3 as built). SQL results without a chart are written by the Elixir encoders
  straight from their rows (the worker's answer would cap them at 8 MiB).
  """

  alias Ket.Error
  alias Ket.Scripts.{Bridge, Runtime}
  alias Ket.Scripts.Runtime.Router

  @bundle_path Path.expand("../../../priv/runtime/render/render.js", __DIR__)
  @external_resource @bundle_path
  @bundle File.read!(@bundle_path)
  @sha :sha256 |> :crypto.hash(@bundle) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  @key "ket-render:" <> @sha <> ":-"

  @slots Ket.Scripts.Render.Slots
  @max_input 16 * 1024 * 1024
  @deadline_ms 20_000
  @queue_ms 10_000

  @type input :: %{
          required(:source) => :insight | :sql,
          required(:result) => map(),
          optional(:viz) => map() | nil,
          optional(:want) => [:table | :svg],
          optional(:theme) => String.t() | map(),
          optional(:width) => pos_integer(),
          optional(:height) => pos_integer(),
          optional(:locale) => String.t(),
          optional(:timezone) => String.t(),
          optional(:segment) => String.t()
        }

  @doc "The version key the worker bundle is served under (changes with the bundle)."
  def key, do: @key

  @doc """
  Renders `input` (see `t:input/0`; `theme` is `"light"`, `"dark"` or a `{background, accent, contrast}` triple of
  OKLCH lists). Returns `{:ok, %{"table" => %{"columns", "rows"}, "svg" => svg | nil}}` (the parts `want` asks for,
  default both) or a `%Ket.Error{}`: `render_busy`, `invalid_input` (input over 16 MiB, rejected by the worker),
  `render_failed` (the worker threw) or the runtime's `script_*` codes (`script_unavailable` while the sandbox
  process restarts: retry). `opts`: `:deadline_ms` (default 20 s),
  `:queue_ms` (default 10 s), `:max_concurrency` (default `KET_RENDER_MAX_CONCURRENCY`).
  """
  @spec render(input(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def render(input, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :queue_ms, @queue_ms)
    max = Keyword.get_lazy(opts, :max_concurrency, &max_concurrency/0)

    with :ok <- acquire(max, deadline) do
      try do
        invoke(input, Keyword.get(opts, :deadline_ms, @deadline_ms))
      after
        Registry.unregister(@slots, :render)
      end
    end
  end

  @doc "The render slots per node (`KET_RENDER_MAX_CONCURRENCY`, default 2)."
  def max_concurrency,
    do: Keyword.get(Application.get_env(:ket, :boot, []), :render_max_concurrency, 2)

  @doc "Renders running on this node now."
  def running, do: Registry.count_match(@slots, :render, :_)

  defp invoke(input, deadline_ms) do
    if Bridge.running?() do
      Bridge.put_bundle(@key, %{
        "mainModule" => "render.js",
        "modules" => %{"render.js" => @bundle}
      })

      # a restarting sandbox process means script_unavailable, never a render beside production hooks
      pool = if Router.configured?(:sandbox), do: :sandbox, else: :default

      @key
      |> Runtime.invoke("render", %{input: input},
        pool: pool,
        deadline_ms: deadline_ms,
        max_body: @max_input
      )
      |> answer()
    else
      {:error, Error.new(:unavailable, "the scripts runtime is not running on this node")}
    end
  end

  defp answer({:ok, %{"error" => %{"message" => m}}}),
    do: {:error, Error.new(:render_failed, "render failed: " <> m)}

  defp answer({:ok, %{"result" => result}}) when is_map(result), do: {:ok, result}

  defp answer({:ok, _}),
    do: {:error, Error.new(:render_failed, "the render worker answered without a result")}

  defp answer({:error, _} = e), do: e

  # register first, then count: two racing callers may both back off, but the limit is never exceeded
  # (the same slots as Ket.Insights.with_slot/2)
  defp acquire(max, deadline) do
    {:ok, _} = Registry.register(@slots, :render, nil)

    cond do
      running() <= max ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        Registry.unregister(@slots, :render)
        {:error, Error.new(:render_busy, "too many renders running, retry later")}

      true ->
        Registry.unregister(@slots, :render)
        Process.sleep(20 + :rand.uniform(80))
        acquire(max, deadline)
    end
  end
end
