defmodule Ket.Repo.Migrations.FollowForgePullRequests do
  use Ecto.Migration
  import Ket.Migration

  # 14 §7.5 (R-32, #269): the life of a forge pull/merge request beside its deploy request. Settings of the git source,
  # what the forge says about a pull request, who approved a deploy request and where, who pushed a forge commit, and
  # the forge accounts of members. deploy_requests.source takes `forge_pr`: the CHECK widens the way
  # 20270201190001_add_external_scripts does.
  @sources ~w(push dashboard api remote flag)

  def up do
    alter table(:git_sources) do
      enum(:deploy_approval, ~w(forge_or_ket ket forge), null: false, default: "forge_or_ket")
      enum(:match_email, ~w(verified any off), null: false, default: "verified")
      add :checks, :boolean, null: false, default: true
      add :delete_branches, :boolean, null: false, default: true
      add :pr_poll_seconds, :integer, null: false, default: 300
      add :test_timeout_s, :integer, null: false, default: 120
      add :last_pulls_at, :utc_datetime_usec
      add :pulls_error, :text
      add :checks_error, :text
    end

    alter table(:forge_pull_requests) do
      add :author, :map
      add :draft, :boolean, null: false, default: false
      add :fork, :boolean, null: false, default: false
      add :commit, :text
      add :base_commit, :text
      add :authors, :map, null: false, default: fragment("'[]'")
      add :author_accounts, :map, null: false, default: fragment("'[]'")
      add :authors_partial, :boolean, null: false, default: false
      add :approvals, :map, null: false, default: fragment("'[]'")
      add :checks, :map, null: false, default: fragment("'{}'")
      add :merge_sha, :text
      add :merged_by, :map
      id(:deploy_request_id)
      add :error, :text
      add :synced_at, :utc_datetime_usec
    end

    create index(:forge_pull_requests, [:deploy_request_id])
    create index(:forge_pull_requests, [:project_id, :merge_sha])

    alter table(:deploy_requests) do
      add :approved_by, :text
      add :approved_at, :utc_datetime_usec
      enum(:approved_via, ~w(ket forge))
    end

    create table(:git_source_pushes, primary_key: false) do
      add :source_id, references(:git_sources, on_delete: :delete_all),
        primary_key: true,
        null: false

      add :branch, :text, primary_key: true, null: false
      add :sha, :text, primary_key: true, null: false
      add :pusher, :map, null: false
      add :at, :utc_datetime_usec, null: false
    end

    create table(:member_forge_identities, primary_key: false) do
      add :org_id, references(:orgs, on_delete: :delete_all), primary_key: true, null: false
      add :host, :text, primary_key: true, null: false
      add :user_id, :text, primary_key: true, null: false
      add :member_id, references(:members, on_delete: :delete_all), null: false
      add :login, :text, null: false
      add :created_by, :text, null: false
      timestamps()
    end

    create index(:member_forge_identities, [:member_id])
    source_check(@sources, @sources ++ ["forge_pr"])
  end

  def down do
    execute("DELETE FROM deploy_requests WHERE source = 'forge_pr'")
    source_check(@sources ++ ["forge_pr"], @sources)
    drop table(:member_forge_identities)
    drop table(:git_source_pushes)

    alter table(:deploy_requests) do
      for c <- ~w(approved_by approved_at approved_via)a, do: remove(c)
    end

    drop index(:forge_pull_requests, [:deploy_request_id])
    drop index(:forge_pull_requests, [:project_id, :merge_sha])

    alter table(:forge_pull_requests) do
      for c <-
            ~w(author draft fork commit base_commit authors author_accounts authors_partial approvals checks merge_sha merged_by
                  deploy_request_id error synced_at)a,
          do: remove(c)
    end

    alter table(:git_sources) do
      for c <-
            ~w(deploy_approval match_email checks delete_branches pr_poll_seconds test_timeout_s last_pulls_at
                  pulls_error checks_error)a,
          do: remove(c)
    end
  end

  defp source_check(from, to) do
    if Ket.Repo.dialect(repo()) == :postgres do
      execute("ALTER TABLE deploy_requests DROP CONSTRAINT deploy_requests_source_check")

      execute(
        "ALTER TABLE deploy_requests ADD CONSTRAINT deploy_requests_source_check CHECK (#{in_list(to)})"
      )
    else
      flush()
      %{rows: [[version]]} = repo().query!("PRAGMA schema_version")

      %{rows: [[sql]]} =
        repo().query!(
          "SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'deploy_requests'"
        )

      unless String.contains?(sql, in_list(from)),
        do: raise("deploy_requests has no CHECK (#{in_list(from)})")

      repo().query!("PRAGMA writable_schema = ON")

      repo().query!(
        "UPDATE sqlite_master SET sql = ? WHERE type = 'table' AND name = 'deploy_requests'",
        [String.replace(sql, in_list(from), in_list(to))]
      )

      repo().query!("PRAGMA writable_schema = OFF")
      # other connections reload the schema when they see the new version
      repo().query!("PRAGMA schema_version = #{version + 1}")
    end
  end

  defp in_list(values), do: "source IN (#{Enum.map_join(values, ", ", &"'#{&1}'")})"
end
