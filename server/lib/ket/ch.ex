defmodule Ket.CH do
  @moduledoc """
  ClickHouse pools (01 §6.2): `Ket.CH.Write`, `Ket.CH.Read`, `Ket.CH.Batch` (`ch`, HTTP RowBinary) and
  `Ket.CH.Repo` (`ecto_ch`, low-volume schema-mapped reads), plus the migrator (`Ket.CH.Migrator`).
  """
  use Boundary, deps: [], exports: [Migrator, Repo]

  @pools [
    {Ket.CH.Write, 4, [async_insert: 0, wait_end_of_query: 1]},
    {Ket.CH.Read, 16, [readonly: 2, max_execution_time: 30, max_memory_usage: 2_000_000_000]},
    {Ket.CH.Batch, 4, [max_execution_time: 600, max_memory_usage: 4_000_000_000]}
  ]

  @doc """
  Supervisor child specs for the pools. `opts` are plain connection options:
  `:hostname`, `:port`, `:scheme`, `:username`, `:password`, `:database`.
  """
  @spec child_specs(keyword) :: [Supervisor.child_spec()]
  def child_specs(opts) do
    pools =
      for {name, size, settings} <- @pools do
        Supervisor.child_spec(
          Ch.child_spec([name: name, pool_size: size, settings: settings] ++ opts),
          id: name
        )
      end

    pools ++ [{Ket.CH.Repo, [pool_size: 2] ++ opts}]
  end
end
