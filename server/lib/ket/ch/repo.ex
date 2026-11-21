defmodule Ket.CH.Repo do
  @moduledoc "Ecto repo for low-volume, schema-mapped ClickHouse reads. Analytics go through `Ket.CH.Read`."
  use Ecto.Repo, otp_app: :ket, adapter: Ecto.Adapters.ClickHouse
end
