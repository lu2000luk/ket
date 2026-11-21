ExUnit.start()

defmodule KetSdk.TestJSON do
  @moduledoc false
  # JSON with objects as ordered `{key, value}` lists (`%{}` when empty), the encoder's ordered-object form
  def ordered(bin) do
    {:ok, v} =
      KetSdk.JSON.decode(bin, %{
        object_finish: fn acc, old -> {if(acc == [], do: %{}, else: Enum.reverse(acc)), old} end
      })

    v
  end

  def plain(bin) do
    {:ok, v} = KetSdk.JSON.decode(bin)
    v
  end
end
