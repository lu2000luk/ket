defmodule Ket.Repo.PG do
  @moduledoc "Postgres/AlloyDB repo; use through `Ket.Repo`."
  use Ecto.Repo, otp_app: :ket, adapter: Ecto.Adapters.Postgres
end
