defmodule Ket.Insights.ReportRun do
  @moduledoc """
  One run of a scheduled report (`report_runs`, `rpr_` ids; 02 §10.9). `status`: `running` → `delivered` (every
  tile frozen and every delivery sent) or `failed` (`error` says why; `deliveries` holds each channel's outcome).
  `results_ref` is the `Ket.Storage` key (kind `report-runs`) of the frozen document: every tile's result at
  `ran_at`, so the run page never re-queries. `narrative_status`: `validated` (the AI summary passed the number
  validator), `fallback` (it failed twice: the fact-sheet template was sent), `unavailable` (no model) or nil (off).

  A public share link is a random token whose SHA-256 is `share_token_hash` (shown once), valid until
  `share_expires_at` (≤ 365 d); unknown, expired and revoked tokens all read as not found (08 §2.14).
  """
  use Ket.ID.Schema, prefix: "rpr"

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}

  @type t :: %__MODULE__{}

  @statuses ~w(running delivered failed)
  @max_share_days 365

  schema "report_runs" do
    field :report_id, Ket.ID.Type, prefix: "rpt"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :trigger, :string, default: "schedule"
    field :status, :string
    field :ran_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    field :window_from, :utc_datetime_usec
    field :window_to, :utc_datetime_usec
    field :results_ref, :string
    field :summary, Ket.Types.JSON, default: %{}
    field :narrative, :string
    field :narrative_status, :string
    field :deliveries, Ket.Types.JSON, default: []
    field :error, Ket.Types.JSON
    field :share_token_hash, :binary, redact: true
    field :share_expires_at, :utc_datetime_usec
  end

  @doc "A new `running` run of `report` started at `ran_at` by `trigger` (`schedule` | `manual`)."
  @spec start(map, String.t(), DateTime.t()) :: {:ok, t} | {:error, Error.t()}
  def start(report, trigger, ran_at) do
    %__MODULE__{
      report_id: report.id,
      env_id: report.env_id,
      trigger: trigger,
      status: "running",
      ran_at: ran_at
    }
    |> Repo.insert()
    |> result()
  end

  @doc "Records the outcome of a run (`attrs`: status, finished_at, window, results_ref, summary, narrative, …)."
  @spec finish(t, map) :: {:ok, t} | {:error, Error.t()}
  def finish(%__MODULE__{} = run, attrs) do
    if Map.get(attrs, :status, run.status) in @statuses do
      run
      |> Ecto.Changeset.change(attrs)
      |> Repo.update()
      |> result()
    else
      {:error, Error.new(:invalid_input, "unknown run status")}
    end
  end

  @spec get(String.t(), String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def get(env_id, report_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(__schema__(:type, :id), id),
         {:ok, rid} when is_binary(rid) <-
           Ecto.Type.cast(__schema__(:type, :report_id), report_id),
         %__MODULE__{} = r <-
           Repo.one(
             from r in __MODULE__,
               where: r.id == ^id and r.env_id == ^env_id and r.report_id == ^rid
           ) do
      {:ok, r}
    else
      _ -> {:error, Error.new(:not_found, "report run not found")}
    end
  end

  @doc "A run by id alone (the run job)."
  @spec fetch(String.t()) :: t | nil
  def fetch(id), do: Repo.get(__MODULE__, id)

  @doc "One page of a report's runs, newest first."
  @spec page(String.t(), String.t(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(env_id, report_id, opts) do
    case Ecto.Type.cast(__schema__(:type, :report_id), report_id) do
      {:ok, rid} when is_binary(rid) ->
        Repo.Page.query(
          from(r in __MODULE__, where: r.env_id == ^env_id and r.report_id == ^rid),
          [desc: :ran_at, desc: :id],
          opts[:limit],
          opts[:after]
        )

      _ ->
        {:error, Error.new(:not_found, "report not found")}
    end
  end

  @doc "The latest run of each report in `report_ids` (`%{report_id => run}`), for list pages."
  @spec latest(String.t(), [String.t()]) :: %{String.t() => t}
  def latest(_env_id, []), do: %{}

  def latest(env_id, report_ids) do
    from(r in __MODULE__,
      where: r.env_id == ^env_id and r.report_id in ^report_ids,
      order_by: [desc: r.ran_at]
    )
    |> Repo.all()
    |> Enum.reduce(%{}, fn r, acc -> Map.put_new(acc, r.report_id, r) end)
  end

  @doc "The newest run of `report_id` that stored frozen results (`reports.export` without a run id)."
  @spec latest_frozen(String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def latest_frozen(env_id, report_id) do
    q =
      from r in __MODULE__,
        where: r.env_id == ^env_id and r.report_id == ^report_id and not is_nil(r.results_ref),
        order_by: [desc: r.ran_at],
        limit: 1

    case Repo.one(q) do
      %__MODULE__{} = r -> {:ok, r}
      nil -> {:error, Error.new(:not_found, "this report has no run with frozen results yet")}
    end
  end

  @doc """
  Creates (or replaces) the run's public link: `{:ok, run, token}`, the token shown once. `days` 1..365.
  """
  @spec share(t, pos_integer()) :: {:ok, t, String.t()} | {:error, Error.t()}
  def share(%__MODULE__{} = run, days) when is_integer(days) and days in 1..@max_share_days do
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    expires = DateTime.add(DateTime.utc_now(), days * 86_400)

    with {:ok, run} <-
           run
           |> Ecto.Changeset.change(share_token_hash: hash(token), share_expires_at: expires)
           |> Repo.update()
           |> result(),
         do: {:ok, run, token}
  end

  def share(_run, _days),
    do: {:error, Error.new(:invalid_input, "a share link lasts 1 to #{@max_share_days} days")}

  @spec unshare(t) :: {:ok, t} | {:error, Error.t()}
  def unshare(%__MODULE__{} = run),
    do:
      run
      |> Ecto.Changeset.change(share_token_hash: nil, share_expires_at: nil)
      |> Repo.update()
      |> result()

  @doc "The run of `env_id` a live share `token` opens, or `:error` (unknown, expired, revoked: the same answer)."
  @spec shared(String.t(), String.t()) :: {:ok, t} | :error
  def shared(env_id, token) when is_binary(token) and byte_size(token) in 20..128 do
    now = DateTime.utc_now()

    case Repo.one(from r in __MODULE__, where: r.share_token_hash == ^hash(token)) do
      %__MODULE__{env_id: ^env_id, share_expires_at: %DateTime{} = exp} = r ->
        if DateTime.compare(exp, now) == :gt, do: {:ok, r}, else: :error

      _ ->
        :error
    end
  end

  def shared(_env_id, _token), do: :error

  defp hash(token), do: :crypto.hash(:sha256, token)

  defp result({:ok, _} = ok), do: ok
  defp result({:error, cs}), do: {:error, Error.from_changeset(cs)}
end
