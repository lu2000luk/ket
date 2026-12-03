defmodule Ket.Insights.Reports do
  @moduledoc """
  Scheduled reports (`reports`, `rpt_` ids, one environment; 02 §10.9 "Reports", §15 `reports.*`).

  A report names its `source` (`%{"dashboard" => "dsh_…"}` or `%{"insights" => ["ins_…", …]}`, ≤ 24 insights),
  a `schedule` (`%{"cron" => "0 8 * * 1", "timezone" => "Europe/Rome" | nil}`, nil = the project timezone),
  frozen `params` (`range` 1h..90d or `window` = the previous complete calendar `day | week | month | year` in the
  timezone, R-12; `interval`, `filters`, SQL `params`), a `delivery` list (`email` to members or addresses,
  `slack` through a secret, `webhook` to a `whk_` endpoint or a secret URL) and `narrative` (an AI summary whose
  numbers pass `Ket.Insights.Narrative.validate/2`). `attachments` (15 §6.8, #290) picks what a run's deliveries
  carry beyond the text: `inline_charts` (default on), `xlsx`, `csv` (a zip of per-tile CSVs) and `pdf`; nil is
  the defaults (`attachments/1`).

  The cron and timezone are checked by the caller (`Ket.Ops.Reports.Runner.schedule/2`), which also computes
  `next_run_at`; the per-minute tick runs the reports whose `next_run_at` has passed. Runs are
  `Ket.Insights.ReportRun`.
  """
  use Ket.ID.Schema, prefix: "rpt"

  import Ecto.Query, only: [from: 2]

  alias Ket.{Error, Repo}
  alias Ket.Insights.{Dashboards, Saved}

  @type t :: %__MODULE__{}

  @max_insights 24
  @max_deliveries 10
  @max_recipients 50
  @ranges ~w(1h 24h 7d 30d 90d)
  @windows ~w(day week month year)
  @intervals ~w(minute hour day week month year)
  @param_keys ~w(range window interval filters params)
  @email ~r/\A[^@\s<>,;]+@[^@\s<>,;]+\.[^@\s<>,;]+\z/
  @secret_name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/
  @attachments %{"inline_charts" => true, "xlsx" => false, "csv" => false, "pdf" => false}

  schema "reports" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :env_id, Ket.ID.Type, prefix: "env"
    field :name, :string
    field :description, :string
    field :source, Ket.Types.JSON
    field :schedule, Ket.Types.JSON
    field :params, Ket.Types.JSON, default: %{}
    field :delivery, Ket.Types.JSON, default: []
    field :narrative, :boolean, default: false
    field :attachments, Ket.Types.JSON
    field :enabled, :boolean, default: true
    field :created_by, :string
    field :next_run_at, :utc_datetime_usec
    field :last_run_at, :utc_datetime_usec
    timestamps()
    field :deleted_at, :utc_datetime_usec
  end

  @doc "The `range` presets and calendar `window`s `params` accepts."
  def ranges, do: @ranges
  def windows, do: @windows

  @doc "What a run of `r` delivers beyond the text (15 §6.8): its `attachments` over the defaults."
  @spec attachments(t) :: map
  def attachments(%__MODULE__{attachments: a}), do: Map.merge(@attachments, a || %{})

  @doc false
  def changeset(r, attrs) do
    r
    |> cast(attrs, [
      :name,
      :description,
      :source,
      :schedule,
      :params,
      :delivery,
      :narrative,
      :attachments,
      :enabled,
      :next_run_at
    ])
    |> validate_required([:name, :source, :schedule])
    |> validate_length(:name, min: 1, max: 200)
    |> validate_length(:description, max: 1000)
  end

  @doc "Creates a report of `env_id` (in `project_id`); `attrs` carries the checked schedule and `next_run_at`."
  @spec create(String.t(), String.t(), map, String.t()) :: {:ok, t} | {:error, Error.t()}
  def create(project_id, env_id, attrs, created_by) do
    with {:ok, attrs} <- checked(project_id, attrs) do
      %__MODULE__{project_id: project_id, env_id: env_id, created_by: created_by}
      |> changeset(attrs)
      |> Repo.insert()
      |> result()
    end
  end

  @doc "Changes the fields in `attrs`; the others are kept."
  @spec update(String.t(), String.t(), map) :: {:ok, t} | {:error, Error.t()}
  def update(env_id, id, attrs) do
    with {:ok, r} <- get(env_id, id),
         {:ok, attrs} <- checked(r.project_id, attrs) do
      r |> changeset(attrs) |> Repo.update() |> result()
    end
  end

  @spec delete(String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def delete(env_id, id) do
    with {:ok, r} <- get(env_id, id) do
      r
      |> Ecto.Changeset.change(deleted_at: DateTime.utc_now(), next_run_at: nil)
      |> Repo.update()
      |> result()
    end
  end

  @spec get(String.t(), String.t()) :: {:ok, t} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, id} when is_binary(id) <- Ecto.Type.cast(__schema__(:type, :id), id),
         %__MODULE__{} = r <- Repo.one(from r in live(env_id), where: r.id == ^id) do
      {:ok, r}
    else
      _ -> {:error, Error.new(:not_found, "report not found")}
    end
  end

  @doc """
  One page of the environment's live reports, newest first, and the count of matches: `opts` `limit`, `after`, `q`
  (name or description).
  """
  @spec page(String.t(), keyword()) ::
          {:ok, {[t], String.t() | nil, non_neg_integer()}} | {:error, Error.t()}
  def page(env_id, opts),
    do:
      env_id
      |> live()
      |> Repo.Page.search([:name, :description], opts[:q])
      |> Repo.Page.counted([desc: :inserted_at, desc: :id], opts[:limit], opts[:after])

  @doc "The enabled live reports whose `next_run_at` is at or before `now` (at most `limit`, oldest first)."
  @spec due(DateTime.t(), pos_integer()) :: [t]
  def due(now, limit \\ 100),
    do:
      Repo.all(
        from(r in __MODULE__,
          where:
            is_nil(r.deleted_at) and r.enabled and not is_nil(r.next_run_at) and
              r.next_run_at <= ^now,
          order_by: [asc: r.next_run_at],
          limit: ^limit
        )
      )

  @doc """
  Moves a due report on: `next_run_at` to `next`, `last_run_at` to `ran_at`, only while `next_run_at` is still
  `expected` (two ticks never start the same occurrence). `true` when this caller claimed it.
  """
  @spec claim(t, DateTime.t(), DateTime.t()) :: boolean()
  def claim(%__MODULE__{} = r, next, ran_at) do
    {n, _} =
      Repo.update_all(
        from(x in __MODULE__, where: x.id == ^r.id and x.next_run_at == ^r.next_run_at),
        set: [next_run_at: next, last_run_at: ran_at]
      )

    n == 1
  end

  @doc "Sets `last_run_at` (a manual run)."
  @spec touch(t, DateTime.t()) :: :ok
  def touch(%__MODULE__{} = r, at) do
    Repo.update_all(from(x in __MODULE__, where: x.id == ^r.id), set: [last_run_at: at])
    :ok
  end

  @doc """
  The tiles a run freezes: a dashboard's tiles in layout order (a deleted dashboard is an error), or one
  insight tile per listed insight (full width).
  """
  @spec tiles(t) :: {:ok, [map]} | {:error, Error.t()}
  def tiles(%__MODULE__{source: %{"dashboard" => id}} = r) do
    # widgets draw live pages (15 §5.1); a report freezes insight results
    # a dashboard turned private runs only in its owner's reports (15 §5.1)
    with {:ok, d} <- Dashboards.get(r.project_id, id, r.created_by),
         do: {:ok, Enum.reject(d.tiles, &(&1["type"] == "widget"))}
  end

  def tiles(%__MODULE__{source: %{"insights" => ids}}),
    do:
      {:ok,
       ids
       |> Enum.with_index()
       |> Enum.map(fn {id, i} ->
         %{"id" => "i#{i}", "type" => "insight", "insight_id" => id, "w" => 12, "h" => 3}
       end)}

  @doc "The dashboard variables of a dashboard source (nil for an insight list)."
  @spec dashboard_variables(t) :: map | nil
  def dashboard_variables(%__MODULE__{source: %{"dashboard" => id}} = r) do
    case Dashboards.get(r.project_id, id, r.created_by) do
      {:ok, d} -> d.variables
      _ -> nil
    end
  end

  def dashboard_variables(_r), do: nil

  defp live(env_id),
    do: from(r in __MODULE__, where: r.env_id == ^env_id and is_nil(r.deleted_at))

  defp result({:ok, _} = ok), do: ok
  defp result({:error, cs}), do: {:error, Error.from_changeset(cs)}

  # ---- checks ----

  defp checked(project_id, attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {k, stringify(v)} end)

    with :ok <- source(project_id, attrs[:source]),
         :ok <- params(attrs[:params]),
         :ok <- deliveries(attrs[:delivery]),
         :ok <- attachments_check(attrs[:attachments]),
         do: {:ok, attrs}
  end

  defp source(_project_id, nil), do: :ok

  defp source(project_id, %{"dashboard" => id} = s) when map_size(s) == 1 and is_binary(id) do
    case Dashboards.get(project_id, id) do
      {:ok, _} -> :ok
      _ -> bad("dashboard #{id} is not a dashboard of this project")
    end
  end

  defp source(project_id, %{"insights" => [_ | _] = ids} = s) when map_size(s) == 1 do
    cond do
      length(ids) > @max_insights -> bad("a report lists at most #{@max_insights} insights")
      not Enum.all?(ids, &is_binary/1) -> bad("insights are ins_ ids")
      length(Enum.uniq(ids)) != length(ids) -> bad("an insight is listed twice")
      true -> Enum.find_value(ids, :ok, &missing_insight(project_id, &1))
    end
  end

  defp source(_project_id, _s),
    do: bad(~s(source is {"dashboard": "dsh_…"} or {"insights": ["ins_…", …]}))

  defp missing_insight(project_id, id) do
    case Saved.get(project_id, id) do
      {:ok, _} -> nil
      _ -> bad("insight #{id} is not a saved insight of this project")
    end
  end

  defp params(nil), do: :ok

  defp params(p) when is_map(p) do
    cond do
      map_size(Map.drop(p, @param_keys)) > 0 ->
        bad("report params are #{Enum.join(@param_keys, ", ")}")

      p["range"] && p["window"] ->
        bad("params take a range or a window, not both")

      not (is_nil(p["filters"]) or is_list(p["filters"])) ->
        bad("filters is a list")

      not (is_nil(p["params"]) or is_map(p["params"])) ->
        bad("params.params is an object")

      true ->
        choices(p)
    end
  end

  defp params(_p), do: bad("params is an object")

  defp choices(p) do
    cond do
      p["range"] not in [nil | @ranges] ->
        bad("range is one of #{Enum.join(@ranges, ", ")}")

      p["window"] not in [nil | @windows] ->
        bad("window is one of #{Enum.join(@windows, ", ")} (the previous complete one)")

      p["interval"] not in [nil | @intervals] ->
        bad("interval is one of #{Enum.join(@intervals, ", ")}")

      byte_size(Jason.encode!(p)) > 16_384 ->
        bad("params are at most 16384 bytes")

      true ->
        :ok
    end
  end

  defp attachments_check(nil), do: :ok

  defp attachments_check(%{} = a) do
    cond do
      map_size(Map.drop(a, Map.keys(@attachments))) > 0 ->
        bad("attachments are #{Enum.join(Map.keys(@attachments), ", ")}")

      not Enum.all?(Map.values(a), &is_boolean/1) ->
        bad("attachments are booleans")

      # shortcut: no PDF until the render worker has its PDF step (plan 15 §6.3 as built); then drop this
      a["pdf"] == true ->
        {:error,
         Error.new(
           :unavailable,
           "pdf attachments need the render worker's PDF step, which this server does not have yet: use xlsx or csv"
         )}

      true ->
        :ok
    end
  end

  defp attachments_check(_a), do: bad("attachments is an object")

  defp deliveries(nil), do: :ok

  defp deliveries(list) when is_list(list) do
    if length(list) > @max_deliveries,
      do: bad("a report has at most #{@max_deliveries} deliveries"),
      else: Enum.find_value(list, :ok, &delivery_error/1)
  end

  defp deliveries(_), do: bad("delivery is a list")

  defp delivery_error(%{"kind" => "email", "to" => [_ | _] = to} = d) when map_size(d) == 2 do
    cond do
      length(to) > @max_recipients ->
        bad("an email delivery has at most #{@max_recipients} recipients")

      Enum.all?(to, &recipient?/1) ->
        nil

      true ->
        bad("email recipients are mem_ ids or email addresses")
    end
  end

  defp delivery_error(%{"kind" => "slack", "secret" => s} = d)
       when map_size(d) in [2, 3] and is_binary(s) do
    cond do
      not Regex.match?(@secret_name, s) -> bad("slack secret is a secret name")
      map_size(d) == 3 and not is_binary(d["channel"]) -> bad("slack takes secret and channel")
      true -> nil
    end
  end

  defp delivery_error(%{"kind" => "webhook", "whk" => "whk_" <> _} = d) when map_size(d) == 2,
    do: nil

  defp delivery_error(%{"kind" => "webhook", "url_secret" => s} = d)
       when map_size(d) in [2, 3] and is_binary(s) do
    cond do
      not Regex.match?(@secret_name, s) ->
        bad("url_secret is a secret name")

      map_size(d) == 3 and not is_binary(d["signing_secret"]) ->
        bad("webhook takes signing_secret")

      true ->
        nil
    end
  end

  defp delivery_error(_d),
    do:
      bad(
        ~s(a delivery is {"kind": "email", "to": [...]}, {"kind": "slack", "secret", "channel"?} or ) <>
          ~s({"kind": "webhook", "whk": "whk_…"} / {"kind": "webhook", "url_secret", "signing_secret"?})
      )

  defp recipient?("mem_" <> _), do: true
  defp recipient?(s) when is_binary(s), do: byte_size(s) <= 254 and Regex.match?(@email, s)
  defp recipient?(_), do: false

  defp stringify(v) when is_map(v) or is_list(v), do: v |> Jason.encode!() |> Jason.decode!()
  defp stringify(v), do: v

  defp bad(msg), do: {:error, Error.new(:invalid_input, msg)}
end
