defmodule Ket.Cloudflare.Logpush.Datasets do
  @moduledoc """
  The Logpush datasets Ket takes (28 §11.1), from `priv/cloudflare/logpush_datasets.json`
  (`scripts/cloudflare/logpush-datasets.mjs` writes it from Cloudflare's field lists): `scopes` (what the job can read:
  zone, account), `map` (the mapper), `service` (the service name of its logs), `time` (the timestamp field),
  `severity`, `summary` (the fields of a log's text) and `fields` (those Ket stores; bodies, tokens, cookies and query
  strings are not among them).
  """
  @file_path Path.expand("../../../../priv/cloudflare/logpush_datasets.json", __DIR__)
  @external_resource @file_path

  @datasets @file_path
            |> File.read!()
            |> Jason.decode!()
            |> Map.fetch!("datasets")
            |> Map.new(fn {name, d} ->
              {name,
               %{
                 name: name,
                 scopes: d["scopes"],
                 map: d["map"],
                 service: d["service"],
                 time: d["time"],
                 severity: d["severity"],
                 summary: d["summary"],
                 fields: d["fields"]
               }}
            end)
  @names @datasets |> Map.keys() |> Enum.sort()

  @type t :: %{
          name: String.t(),
          scopes: [String.t()],
          map: String.t(),
          service: String.t(),
          time: String.t(),
          severity: String.t(),
          summary: [String.t()],
          fields: [String.t()]
        }

  @spec names() :: [String.t()]
  def names, do: @names

  @doc "Dataset `name`, or nil when Ket has no mapper for it."
  @spec get(String.t()) :: t() | nil
  def get(name), do: @datasets[name]
end
