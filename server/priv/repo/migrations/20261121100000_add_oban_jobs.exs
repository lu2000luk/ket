defmodule Ket.Repo.Migrations.AddObanJobs do
  use Ecto.Migration

  # Oban picks the Postgres or SQLite table by repo (01 §5.2, spike S1)
  def up, do: Oban.Migration.up()
  def down, do: Oban.Migration.down(version: 1)
end
