defmodule Ket.Audit do
  @moduledoc """
  Audit entries (01 §4.6). `Ket.Ops` writes one per write Op, in the Op's transaction; callers redact secrets
  before they reach `changes`.
  """
  use Boundary, deps: [Ket.ID, Ket.Repo, Ket.Types.JSON], exports: []

  alias Ket.Audit.Entry

  @spec record(map()) :: {:ok, struct()} | {:error, Ecto.Changeset.t()}
  def record(attrs), do: Ket.Repo.insert(Entry.changeset(%Entry{}, attrs))
end
