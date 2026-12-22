defmodule Ket.Jobs do
  @moduledoc """
  The app's one Oban instance (01 §7.5, D8), the default `Oban` name, so `Oban.insert/1` works on every node.

    * Started by `Ket.Application` on every node with an app DB: any node inserts jobs.
    * Only a `jobs`-role node runs queues and plugins (`Oban.Plugins.Lifeline` after 3 h, longer than a squash may
      run, so a running job is never rescued into a second copy; `Oban.Cron` with `Ket.Jobs.Prune` and the
      contexts' crontab) and takes part in leadership (`Oban.Peers.Global`).
    * Pruning (01 §7.5) is `Ket.Jobs.Prune`, not `Oban.Plugins.Pruner` (one `max_age` only): completed and
      cancelled jobs go after 7 days, discarded ones (dead letters, `Ket.Scripts.DeadLetters`) after 30.
    * Engine by dialect: `Oban.Engines.Basic` on Postgres, `Oban.Engines.Lite` on the SQLite family (spike S1);
      `Oban.Notifiers.PG`.
    * Contexts contribute `[queues: [name: limit], crontab: [{expr, worker} | {expr, worker, opts}]]` (e.g.
      `Ket.Users.jobs/0`); `Ket.Application` passes them to `child_specs/2`. Base queue: `default: 10`. The queues
      contributed today: `default` 10, `ch_maint` 2 (users), `webhooks` 20, `cohorts` 1, `exports` 2 (pipelines),
      `scripts` 20 (01 §7.5 lists the full set, with the contexts that will add the others).
    * `config :ket, Ket.Jobs, ...` merges over the options (e.g. `queues:` per node).
  """
  use Boundary,
    deps: [
      Ket.Config,
      Ket.Repo
    ],
    exports: [Prune]

  alias Ket.Jobs.Prune

  @base_queues [default: 10]

  @doc "The Oban instance name."
  def name, do: Oban

  @doc "The Oban child for `boot` (none without an app DB); `contributions` are the contexts' `jobs/0` lists."
  def child_specs(boot, contributions) do
    if boot[:app_db_url],
      do: [
        %{
          id: __MODULE__,
          type: :supervisor,
          start: {__MODULE__, :start_link, [:jobs in boot[:roles], contributions]}
        }
      ],
      else: []
  end

  @doc false
  # the repo module is chosen at boot (`Ket.Repo.impl/0`), after the child specs are built
  def start_link(jobs?, contributions), do: jobs? |> options(contributions) |> Oban.start_link()

  @doc false
  def options(jobs?, contributions) do
    repo = Ket.Repo.impl()

    engine =
      if Ket.Repo.dialect(repo) == :postgres, do: Oban.Engines.Basic, else: Oban.Engines.Lite

    base = [name: name(), repo: repo, engine: engine, notifier: Oban.Notifiers.PG]

    run =
      if jobs?,
        do: [
          peer: Oban.Peers.Global,
          queues: @base_queues ++ Enum.flat_map(contributions, &Keyword.get(&1, :queues, [])),
          plugins: [
            {Oban.Plugins.Lifeline, rescue_after: :timer.hours(3)},
            {Oban.Cron,
             crontab: [
               Prune.cron()
               | Enum.flat_map(contributions, &Keyword.get(&1, :crontab, []))
             ]}
          ]
        ],
        else: [peer: false, queues: [], plugins: []]

    Keyword.merge(base ++ run, Application.get_env(:ket, __MODULE__, []))
  end
end
