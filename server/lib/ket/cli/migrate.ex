defmodule Ket.CLI.Migrate do
  @moduledoc """
  `ket migrate <from> <to> [flags]` argument handling (11 §10.1). Parses and validates the kinds, the family rule
  (both app DB kinds or both analytics kinds) and the flags, then hands
  `%{from: kind, to: kind, family: :app_db | :analytics, opts: keyword}` to the migrate engine's `run/2`
  (`engine.run(plan, cli_opts)` returning an exit code; the engine module is `config :ket, :migrate_engine`,
  default `Ket.Migrate`: app DB kinds in `Ket.Migrate.AppDB` (#201), analytics kinds by #200). Without an engine
  the command exits 2 saying so.
  """

  alias Ket.CLI.Prompt

  @app_db ~w(turso sqlite postgres)
  @analytics ~w(clickhouse duckdb doris)

  @switches [
    from_url: :string,
    to_url: :string,
    from_password_file: :string,
    to_password_file: :string,
    tables: :string,
    batch_rows: :integer,
    resume: :boolean,
    restart: :boolean,
    yes: :boolean,
    verify_only: :boolean,
    accept_rollup_loss: :boolean,
    json: :boolean
  ]

  @usage """
  usage: ket migrate <from> <to> [--from-url URL] [--to-url URL] [--from-password-file F] [--to-password-file F]
                     [--tables a,b] [--batch-rows N] [--resume | --restart] [--yes] [--verify-only] [--accept-rollup-loss]
                     [--json]
  kinds: app DB      turso | sqlite | postgres
         analytics   clickhouse | duckdb | doris
  """

  @doc "The usage text."
  def usage, do: @usage

  @doc "Validated migrate arguments, or `{:error, message}`."
  @spec parse([String.t()]) :: {:ok, map} | {:error, String.t()}
  def parse(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [from, to], []} -> plan(from, to, opts)
      {_, _, [{flag, _} | _]} -> {:error, "unknown or invalid flag #{flag}"}
      {_, _, []} -> {:error, "expected <from> and <to>"}
    end
  end

  defp plan(from, to, opts) do
    cond do
      family(from) == nil ->
        # never echo the argument: a forgotten flag may put a connection string with a password here
        {:error, "unknown source kind (one of #{Enum.join(@app_db ++ @analytics, ", ")})"}

      family(to) == nil ->
        {:error, "unknown target kind (one of #{Enum.join(@app_db ++ @analytics, ", ")})"}

      family(from) != family(to) ->
        {:error,
         "#{from} and #{to} are not the same family (app DB: #{Enum.join(@app_db, ", ")}; analytics: #{Enum.join(@analytics, ", ")})"}

      opts[:resume] && opts[:restart] ->
        {:error, "--resume and --restart exclude each other"}

      (opts[:batch_rows] || 1) < 1 ->
        {:error, "--batch-rows must be at least 1"}

      true ->
        opts = Keyword.update(opts, :tables, nil, &String.split(&1, ",", trim: true))
        {:ok, %{from: from, to: to, family: family(from), opts: opts}}
    end
  end

  defp family(kind) when kind in @app_db, do: :app_db
  defp family(kind) when kind in @analytics, do: :analytics
  defp family(_kind), do: nil

  @doc "Runs `ket migrate`; returns the exit code."
  @spec run([String.t()], keyword) :: non_neg_integer
  def run(args, opts) do
    engine = Application.get_env(:ket, :migrate_engine, Ket.Migrate)

    case parse(args) do
      {:ok, plan} ->
        if Code.ensure_loaded?(engine) and function_exported?(engine, :run, 2) do
          engine.run(plan, opts)
        else
          Prompt.status(
            :error,
            "ket migrate: the migrate engine is not in this build",
            Keyword.put(opts, :fix, "use the official image or binary of this release")
          )

          2
        end

      {:error, message} ->
        Prompt.status(:error, "ket migrate: " <> message, opts)
        IO.write(:stderr, @usage)
        2
    end
  end
end
