defmodule Ket.Compliance.DSR.Store do
  @moduledoc """
  A store holding data subject data (06 §5.6.2). `Ket.Compliance.DSR.Registry` lists every one; the DSR jobs call
  them through this behaviour.

    * `erase/2` gets a list of subject sets of one environment: an `:immediate` store (app DB) is called with one set
      as soon as the subject is resolved, a `:batched` store (ClickHouse) by `Ket.Compliance.DeleteBatcher` with
      every set of the env's window, so each table gets one mutation per window. Opts: `before` (unix ms: the
      SweepLate re-run, only rows with a timestamp at or before it where the table has one).
    * `verify/2` counts what is still visible after the erasure (0 = logically erased); opts `before` (unix ms:
      the request time) bounds it to rows at or before the request where the table has a timestamp.
    * `export/2` writes the subject's rows to an `Ket.Compliance.ExportSink` (access requests).
    * `restrict/2` (optional): stop processing the subject's data (`:unsupported` when the store cannot).
    * `tables/0` / `app_tables/0` (optional): the ClickHouse / app-DB tables the store covers, checked by the
      store-registry coverage test against the migrations' `-- ket:dsr` headers and the schemas' `__data_classes__/0`.

  `use Ket.Compliance.DSR.Store, name: "ch:x", tables: [...]` builds a batched ClickHouse store over `tables`
  (`Ket.Compliance.DSR.CH`: subject columns from the migration headers); `objects:` adds
  `{table, key_expression}` pairs whose object keys are deleted from `Ket.Storage` before the rows.
  """
  alias Ket.Compliance.{ExportSink, Subject}

  @callback name() :: String.t()
  @callback mode() :: :immediate | :batched
  @callback export(Subject.t(), ExportSink.t()) ::
              {:ok, non_neg_integer()} | {:error, Ket.Error.t()}
  @callback erase([Subject.t()], opts :: keyword()) ::
              {:ok, non_neg_integer()} | {:error, Ket.Error.t()}
  @callback verify(Subject.t(), opts :: keyword()) ::
              {:ok, remaining :: non_neg_integer()} | {:error, Ket.Error.t()}
  @callback restrict(Subject.t(), boolean()) :: :ok | :unsupported
  @callback tables() :: [String.t()]
  @callback app_tables() :: [String.t()]
  @optional_callbacks restrict: 2, tables: 0, app_tables: 0

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Ket.Compliance.DSR.Store
      alias Ket.Compliance.DSR.CH

      @dsr_name Keyword.fetch!(opts, :name)
      @dsr_tables Keyword.fetch!(opts, :tables)
      @dsr_objects Keyword.get(opts, :objects, [])

      @impl true
      def name, do: @dsr_name

      @impl true
      def mode, do: :batched

      @impl true
      def tables, do: @dsr_tables

      @impl true
      def export(subject, sink) do
        with {:ok, n} <- CH.export(@dsr_name, @dsr_tables, subject, sink),
             {:ok, files} <- CH.export_objects(@dsr_objects, subject, sink),
             do: {:ok, n + files}
      end

      @impl true
      def erase(subjects, opts) do
        with :ok <- CH.delete_objects(@dsr_objects, subjects, opts),
             do: CH.delete(@dsr_tables, subjects, opts)
      end

      @impl true
      def verify(subject, opts), do: CH.count(@dsr_tables, subject, opts)

      @impl true
      def restrict(_subject, _on), do: :unsupported

      defoverridable export: 2, erase: 2, verify: 2, restrict: 2
    end
  end
end
