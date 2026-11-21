if Code.ensure_loaded?(Plug) do
  defmodule KetSdk.Plug do
    @moduledoc """
    Request context for crash reports (compiled only when `Plug` is available). Put it early in the pipeline
    (endpoint or router):

        plug KetSdk.Plug

    It records the method, the URL without its query string and the request headers (credentials and cookies
    removed) for this request process; an exception raised later in the request is logged by the adapter
    (Bandit, Cowboy) and reported by `KetSdk.Crash.Handler` with that context. Inside a `Plug.ErrorHandler`'s
    `handle_errors/2` call `KetSdk.Plug.report/3` instead: the adapter's own log of the same exception is then
    skipped. Exceptions whose `Plug.Exception` status is below 500 are not reported.

    Opts: `:name` (the `KetSdk` instance, for `report/3`), `:headers` (false: no headers).
    """
    @behaviour Plug

    @dropped ~w(cookie authorization proxy-authorization set-cookie ket-user-token x-sentry-auth x-api-key)

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      KetSdk.Crash.set_request(request(conn, opts))
      Process.put(:"$ket_plug_name", Keyword.get(opts, :name, KetSdk))
      conn
    end

    @doc "Reports a `Plug.ErrorHandler` error (`%{kind, reason, stack}`) for `conn`."
    @spec report(Plug.Conn.t(), map(), keyword()) :: :ok
    def report(conn, %{kind: kind, reason: reason, stack: stack}, opts \\ []) do
      name = opts[:name] || Process.get(:"$ket_plug_name", KetSdk)

      KetSdk.Crash.report(name, kind, reason, stack,
        handled: false,
        mechanism: "plug",
        request: request(conn, opts)
      )
    end

    defp request(conn, opts) do
      port =
        if {conn.scheme, conn.port} in [{:http, 80}, {:https, 443}], do: "", else: ":#{conn.port}"

      headers =
        if opts[:headers] == false,
          do: %{},
          else: for({k, v} <- conn.req_headers, k not in @dropped, into: %{}, do: {k, v})

      %{
        "method" => conn.method,
        "url" => "#{conn.scheme}://#{conn.host}#{port}#{conn.request_path}",
        "headers" => headers
      }
    end
  end
end

if Code.ensure_loaded?(:telemetry) do
  defmodule KetSdk.Oban do
    @moduledoc """
    Reports failed Oban jobs (`[:oban, :job, :exception]` telemetry) as handled crashes tagged with the worker and
    queue; compiled when `:telemetry` is available. Call `KetSdk.Oban.attach(MyKet)` once at start.
    """

    @doc "Attaches the telemetry handler for the `KetSdk` instance `name`."
    @spec attach(atom()) :: :ok | {:error, :already_exists}
    def attach(name \\ KetSdk),
      do:
        :telemetry.attach(
          {__MODULE__, name},
          [:oban, :job, :exception],
          &__MODULE__.handle/4,
          name
        )

    @doc false
    def handle(_event, _measurements, meta, name) do
      job = meta[:job] || %{}

      KetSdk.Crash.report(
        name,
        meta[:kind] || :error,
        meta[:reason] || meta[:error],
        meta[:stacktrace] || [],
        handled: true,
        mechanism: "oban",
        tags: %{"oban.worker" => Map.get(job, :worker), "oban.queue" => Map.get(job, :queue)},
        extra: %{"oban.attempt" => Map.get(job, :attempt), "oban.id" => Map.get(job, :id)}
      )
    end
  end
end
