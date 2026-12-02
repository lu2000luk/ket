defmodule Ket.Users do
  @moduledoc """
  End users of customer apps (02 §8, §9).

    * `Ket.Users.Identity`: derived ids, merge processing, canonical ids, the node-local hot map (`child_spec/1`
      starts it on every node: readers resolve ids too) and the reconcile replay.
    * `Ket.Users.Unmerge` (02 §8.2), `Ket.Users.Links` (linked environments, 02 §8.6).
    * `Ket.Users.Read`: the users list, profiles, devices, event counts and event rows on ClickHouse (02 §15 Ops).
    * Jobs (`jobs/0`, run by `Ket.Jobs` on `jobs`-role nodes): `Ket.Users.Jobs.Squash` (daily literal-mapping
      squash, 02 §8.4) and `Ket.Users.Jobs.Reconcile` (identity replay backstop, 02 §8.3 step 3).

  ClickHouse: `config :ket, Ket.Users, ch: pool, database:, cluster:` (tests), else the `Ket.Analytics` pools.
  """
  use Boundary,
    deps: [
      Ket.Analytics,
      Ket.Error,
      Ket.ID,
      Ket.Keys,
      Ket.Query,
      Ket.Repo,
      Ket.Shard,
      Ket.Tenancy,
      Ket.UserKV
    ],
    exports: [Identity, Unmerge, Links, Read]

  alias Ket.Users.Jobs.{Reconcile, Squash}

  defdelegate child_spec(arg), to: Ket.Users.Identity.Hot

  @doc "Every id of a data subject in `env_id` (06 §9, DSRs): `Ket.Users.Subject.resolve/3`."
  defdelegate resolve_subject(env_id, subject, opts \\ []), to: Ket.Users.Subject, as: :resolve

  @doc "This context's `Ket.Jobs` contribution: the `ch_maint` queue and the squash and reconcile cron entries."
  def jobs, do: [queues: [ch_maint: 2], crontab: [Squash.cron(), Reconcile.cron()]]
end
