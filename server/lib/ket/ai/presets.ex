defmodule Ket.AI.Presets do
  @moduledoc """
  Provider presets (`priv/ai/presets.json`, 04 §4.1): data that prefills `base_url`, `api_type`, `headers`, `auth`
  and `settings` of `ai_providers.create`. A preset is never referenced again once the row exists, and there is no
  vendor list anywhere in the request path (R-8).
  """
  @path Path.expand("../../../priv/ai/presets.json", __DIR__)
  @external_resource @path
  # `verify` (a fact to re-check against the vendor's docs) stays in the file, out of every answer
  @presets @path
           |> File.read!()
           |> Jason.decode!()
           |> Map.fetch!("presets")
           |> Enum.map(&Map.delete(&1, "verify"))
  @by_id Map.new(@presets, &{&1["id"], &1})

  @doc "Every preset, as stored (string keys)."
  @spec all() :: [map()]
  def all, do: @presets

  @doc "One preset by id."
  @spec get(String.t()) :: {:ok, map()} | :error
  def get(id), do: Map.fetch(@by_id, id)
end
