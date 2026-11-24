defmodule Ket.Compliance.PII.Finding do
  @moduledoc "A sampled PII finding (`pii_findings`, `pif_`, 06 §5.4.2): ids and paths only, never the value."
  use Ket.ID.Schema, prefix: "pif"

  @type t :: %__MODULE__{}

  schema "pii_findings" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :context, :string
    field :detector, :string
    field :class, :string
    field :action, :string
    field :path, :string
    field :ref, :string
    field :inserted_at, :utc_datetime_usec
  end
end

defmodule Ket.Compliance.PII.Findings do
  @moduledoc """
  The PII review queue (06 §5.4.2, Op `pii_findings.list`). Every scrub with findings counts them
  (`ket_compliance_pii_findings_total{detector, context}`); a sample goes to `pii_findings`: per node at most one
  row per (env, context, detector) a minute (an ETS throttle), with up to 5 paths of that detector, the item ref
  and the action, never the value. Writing a sample is best effort: an unavailable app DB loses it, never the
  item. Rows older than 30 days are deleted when the env's next sample is written.
  """
  import Ecto.Query

  alias Ket.Compliance.PII
  alias Ket.Compliance.PII.Finding
  alias Ket.Repo

  require Logger

  @table :ket_pii_findings_throttle
  @window_ms 60_000
  @paths 5
  @keep_days 30

  @doc false
  def create,
    do: :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])

  @doc "Drops throttle entries older than the window."
  @spec sweep() :: :ok
  def sweep do
    cutoff = System.monotonic_time(:millisecond) - @window_ms
    :ets.select_delete(@table, [{{:_, :"$1"}, [{:<, :"$1", cutoff}], [true]}])
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Forgets the throttle (tests)."
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Counts `findings` of one item and samples them (see the moduledoc). `ref`: the item's id (event uuid, crash event
  id) or nil.
  """
  @spec record(String.t(), atom(), String.t() | nil, [Ket.Compliance.PII.finding()]) :: :ok
  def record(_env_id, _context, _ref, []), do: :ok

  def record(env_id, context, ref, findings) do
    by_detector = Enum.group_by(findings, &to_string(&1.detector))

    for {d, fs} <- by_detector do
      :telemetry.execute([:ket, :compliance, :pii, :findings], %{count: length(fs)}, %{
        detector: d,
        context: context
      })
    end

    rows =
      for {d, fs} <- by_detector, allow?({env_id, context, d}), f <- Enum.take(fs, @paths) do
        %{
          id: Ket.ID.generate("pif"),
          env_id: env_id,
          context: Atom.to_string(context),
          detector: d,
          class: Atom.to_string(f.class),
          action: Atom.to_string(f.action),
          path: pointer(f.path),
          ref: ref,
          inserted_at: DateTime.utc_now()
        }
      end

    write(env_id, rows)
  end

  defp write(_env_id, []), do: :ok

  defp write(env_id, rows) do
    cutoff = DateTime.add(DateTime.utc_now(), -@keep_days * 86_400, :second)
    Repo.delete_all(from(f in Finding, where: f.env_id == ^env_id and f.inserted_at < ^cutoff))
    Repo.insert_all(Finding, rows)
    :ok
  rescue
    e ->
      Logger.warning("pii finding sample of #{env_id} not stored: #{Exception.message(e)}")
      :ok
  end

  # one sample per key and window on this node
  defp allow?(key) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, key) do
      [{_, at}] when now - at < @window_ms -> false
      _ -> :ets.insert(@table, {key, now})
    end
  rescue
    ArgumentError -> true
  end

  defp pointer(path), do: "/" <> Enum.map_join(path, "/", &segment/1)

  # map keys are never scanned at ingest: a key that holds PII or is oversized is not stored as given
  @doc false
  def segment(s) do
    s = if PII.mask(s) == s, do: s, else: "[redacted]"
    s = if String.length(s) > 64, do: String.slice(s, 0, 64) <> "...", else: s
    s |> String.replace("~", "~0") |> String.replace("/", "~1")
  end

  @doc """
  The env's findings, newest first (`Ket.Repo.Page`); `filters`: `context`, `detector`, `class` (strings).
  """
  @spec list(String.t(), map(), keyword()) ::
          {:ok, Ket.Repo.Page.page()} | {:error, Ket.Error.t()}
  def list(env_id, filters, opts) do
    q =
      Enum.reduce(
        [:context, :detector, :class],
        from(f in Finding, where: f.env_id == ^env_id),
        fn k, q ->
          case filters[k] do
            v when is_binary(v) -> where(q, [f], field(f, ^k) == ^v)
            _ -> q
          end
        end
      )

    Repo.Page.query(q, [desc: :id], opts[:limit], opts[:after])
  end
end
