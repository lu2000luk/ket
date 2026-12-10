defmodule Ket.Foo do
  @moduledoc """
  Reads `events FINAL` (docs are not SQL).
  """
  # a comment about ARRAY JOIN is fine
  @doc "uniq(x) in a doc"
  def a(t), do: "SELECT * FROM #{t} FINAL"
  def b(d), do: "SELECT #{d.uniq("u")} FROM x WHERE env_id = {env:UUID}"
  def c, do: ~s(SELECT argMax(v, version) FROM t)
  def d, do: ~r/FINAL/
  def e, do: ?"
  def f, do: "SELECT 1 SETTINGS readonly = 2"
  def g, do: %{"metric" => "system.cpu.utilization", "attr" => "db.system.name"}
end
