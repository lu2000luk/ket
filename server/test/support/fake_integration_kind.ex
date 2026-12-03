defmodule Ket.Test.FakeIntegrationKind do
  @moduledoc """
  An integration kind with every capability and every callback (12 §2, roadmap #230), for the framework tests:
  `config.mode` `"fail"` makes test and health fail (the error names the token, so masking shows), `deliver/3` and
  `receive/3` tell the process in `:persistent_term` `{__MODULE__, :pid}`, `sync/3` counts pages in the cursor and
  `query/3` echoes. It receives with the `bearer` scheme.
  """
  use Boundary, check: [in: false, out: false]
  @behaviour Ket.Integrations.Kind

  @impl true
  def meta,
    do: %{
      title: "Fake",
      category: :testing,
      description: "Every capability, for tests.",
      inbound: [scheme: :bearer]
    }

  @impl true
  def config_schema,
    do: %{
      "type" => "object",
      "properties" => %{
        "url" => %{"type" => "string", "format" => "uri"},
        "mode" => %{"type" => "string", "enum" => ["ok", "fail"]},
        "token" => %{"type" => "string", "writeOnly" => true, "minLength" => 8}
      },
      "required" => ["url", "token"]
    }

  @impl true
  def capabilities, do: Ket.Integrations.capabilities()

  @impl true
  def test(i, _opts) do
    if i.config["mode"] == "fail",
      do: {:error, "refused token #{i.credentials["token"]}"},
      else: {:ok, %{"token_length" => String.length(i.credentials["token"])}}
  end

  @impl true
  def health(i, _opts) do
    if i.config["mode"] == "fail", do: {:error, "down for #{i.credentials["token"]}"}, else: :ok
  end

  @impl true
  def deliver(i, msg, _opts) do
    tell({:delivered, i.name, msg})
    :ok
  end

  @impl true
  def receive(i, req, _opts) do
    tell({:received, i.name, req.body})
    {:ok, %{}}
  end

  @impl true
  def sync(_i, %{cursor: cursor, kind: kind}, _opts),
    do:
      {:ok, %{"rows_read" => 3, "kind" => to_string(kind)},
       Map.put(cursor, "page", (cursor["page"] || 0) + 1)}

  @impl true
  def query(_i, q, _opts), do: {:ok, %{"echo" => q}}

  defp tell(msg) do
    case :persistent_term.get({__MODULE__, :pid}, nil) do
      nil -> :ok
      pid -> send(pid, msg)
    end
  end
end
