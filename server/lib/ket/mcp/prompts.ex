defmodule Ket.MCP.Prompts do
  @moduledoc """
  MCP prompts (07 §4.6): the EEx templates in `priv/agent/prompts/*.md.eex` (the agent's quick actions use the same
  files). A file starts with a front matter block:

      ---
      title: Investigate a crash issue
      description: One line for the picker.
      arg env_id!: Environment id (`env_...`)     <- `!` = required
      arg period: optional argument
      ---
      body, with `<%= args["env_id"] %>`

  Templates compile into this module (no runtime eval); argument values are strings of at most 2000 characters.
  """
  require EEx

  @dir Path.expand("../../../priv/agent/prompts", __DIR__)
  @files @dir |> Path.join("*.md.eex") |> Path.wildcard() |> Enum.sort()
  for f <- @files, do: @external_resource(f)
  @external_resource @dir
  @max_arg 2000

  parse = fn file ->
    ["", meta, body] = file |> File.read!() |> String.split(~r/^---\s*$/m, parts: 3)

    fields =
      for line <- String.split(meta, "\n", trim: true), reduce: %{args: []} do
        acc ->
          case Regex.run(~r/^arg\s+([a-z_]+)(!?):\s*(.+)$/, line) do
            [_, name, req, desc] ->
              %{
                acc
                | args:
                    acc.args ++
                      [%{"name" => name, "description" => desc, "required" => req == "!"}]
              }

            nil ->
              [k, v] = String.split(line, ":", parts: 2)
              Map.put(acc, String.trim(k), String.trim(v))
          end
      end

    %{
      name: Path.basename(file, ".md.eex"),
      title: fields["title"],
      description: fields["description"],
      arguments: fields.args,
      body: String.trim_leading(body)
    }
  end

  @prompts Enum.map(@files, parse)

  @doc false
  def list do
    for p <- @prompts,
        do: %{
          "name" => p.name,
          "title" => p.title,
          "description" => p.description,
          "arguments" => p.arguments
        }
  end

  for p <- @prompts do
    compiled = EEx.compile_string(p.body, file: Path.join(@dir, p.name <> ".md.eex"))
    defp body(unquote(p.name), args), do: unquote(compiled)
  end

  defp body(_name, _args), do: nil

  @doc false
  @spec get(String.t(), map()) :: {:ok, map()} | {:error, integer(), String.t(), nil}
  def get(name, args) when is_map(args) do
    with %{} = p <-
           Enum.find(@prompts, &(&1.name == name)) ||
             {:error, -32_602, "no prompt #{inspect(name)}", nil},
         :ok <- check(p, args) do
      {:ok,
       %{
         "description" => p.description,
         "messages" => [
           %{"role" => "user", "content" => %{"type" => "text", "text" => body(name, args)}}
         ]
       }}
    end
  end

  def get(_name, _args), do: {:error, -32_602, "arguments must be an object of strings", nil}

  defp check(p, args) do
    known = Enum.map(p.arguments, & &1["name"])
    missing = for %{"required" => true, "name" => n} <- p.arguments, args[n] in [nil, ""], do: n

    cond do
      missing != [] ->
        {:error, -32_602, "missing arguments: #{Enum.join(missing, ", ")}", nil}

      Enum.any?(args, fn {k, v} ->
        k not in known or not is_binary(v) or String.length(v) > @max_arg
      end) ->
        {:error, -32_602,
         "arguments must be #{Enum.join(known, ", ")} as strings of at most #{@max_arg} chars",
         nil}

      true ->
        :ok
    end
  end
end
