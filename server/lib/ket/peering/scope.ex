defmodule Ket.Peering.Scope do
  @moduledoc """
  What a pairing asks for (21 §8.3): `projects`, `envs` (ids or slugs, or `"*"`), `data_kinds`, `mode`, `ops`,
  `push` kinds, `duration_s`. `cast/1` checks an untrusted request; `resolve/2` turns it into share fields in the
  org that decides; `narrow/3` applies the approver's changes and refuses a wider scope.
  """
  alias Ket.{Error, Tenancy}
  alias Ket.Peering.Share

  @ref ~r/\A[a-zA-Z0-9_-]{1,64}\z/
  @op ~r/\A[a-z0-9_.*]{1,100}\z/
  @max_refs 100
  @max_duration_s 10 * 365 * 86_400
  @share_fields ~w(name description projects envs data_kinds row_filters mode ops push limits ip_allow sql expires_at)a

  @doc "The checked request with string keys; `{:error, [message]}` names every bad field."
  @spec cast(map()) :: {:ok, map()} | {:error, [String.t()]}
  def cast(req) when is_map(req) do
    r = Map.new(req, fn {k, v} -> {to_string(k), v} end)
    unknown = Map.keys(r) -- Enum.map(fields(), &elem(&1, 0))

    errors =
      if(unknown == [], do: [], else: ["unknown fields: #{inspect(unknown)}"]) ++
        for({k, want} <- fields(), not valid?(k, r[k]), do: "#{k}: #{want}") ++
        if(nothing?(r), do: ["ask for at least one data kind, Op or push"], else: [])

    if errors == [], do: {:ok, defaults(r)}, else: {:error, errors}
  end

  def cast(_req), do: {:error, ["the request must be an object"]}

  defp fields,
    do: [
      {"projects", "\"*\" or 1 to #{@max_refs} project ids or slugs"},
      {"envs", "\"*\" or 1 to #{@max_refs} environment ids or slugs"},
      {"data_kinds", "a list of #{Enum.join(Share.kinds(), ", ")}"},
      {"mode", "read or read_write"},
      {"ops", "null or a list of Op names or patterns"},
      {"push", "a list of #{Enum.join(Share.push_kinds(), ", ")}"},
      {"duration_s", "null or 60 to #{@max_duration_s} seconds"}
    ]

  defp valid?(k, v) when k in ["projects", "envs"], do: refs?(v)
  defp valid?("data_kinds", v), do: subset?(v, Share.kinds())
  defp valid?("mode", v), do: v in [nil, "read", "read_write"]
  defp valid?("ops", v), do: ops?(v)
  defp valid?("push", v), do: subset?(v, Share.push_kinds())
  defp valid?("duration_s", v), do: duration?(v)

  defp defaults(r) do
    %{
      "projects" => r["projects"] || "*",
      "envs" => r["envs"] || "*",
      "data_kinds" => Enum.uniq(r["data_kinds"] || []),
      "mode" => r["mode"] || "read",
      "ops" => r["ops"],
      "push" => Enum.uniq(r["push"] || []),
      "duration_s" => r["duration_s"]
    }
  end

  defp refs?(v) when v in [nil, "*"], do: true

  defp refs?(l) when is_list(l) and l != [] and length(l) <= @max_refs,
    do: Enum.all?(l, &(is_binary(&1) and &1 =~ @ref))

  defp refs?(_), do: false

  defp subset?(nil, _allowed), do: true
  defp subset?(l, allowed) when is_list(l), do: Enum.all?(l, &(&1 in allowed))
  defp subset?(_, _allowed), do: false

  defp ops?(nil), do: true

  defp ops?(l) when is_list(l) and l != [] and length(l) <= @max_refs,
    do: Enum.all?(l, &(is_binary(&1) and &1 =~ @op))

  defp ops?(_), do: false

  defp duration?(nil), do: true
  defp duration?(n), do: is_integer(n) and n in 60..@max_duration_s

  defp nothing?(r), do: Enum.all?(~w(data_kinds ops push), &(r[&1] in [nil, []]))

  @doc """
  `requested` as share fields in `org_id`: ids for the named projects and environments. The refs that name nothing
  there are listed under `:unknown`.
  """
  @spec resolve(map(), String.t()) :: map()
  def resolve(requested, org_id) do
    all = Tenancy.list_projects(org_id)
    {projects, unknown_p} = pick(requested["projects"], all)
    envs = for p <- projects || all, e <- Tenancy.list_environments(p.id), do: e
    {envs, unknown_e} = pick(requested["envs"], envs)

    %{
      projects: ids(projects),
      envs: ids(envs),
      data_kinds: requested["data_kinds"],
      mode: requested["mode"],
      ops: requested["ops"],
      push: requested["push"],
      duration_s: requested["duration_s"],
      unknown: unknown_p ++ unknown_e
    }
  end

  defp pick("*", _rows), do: {nil, []}

  defp pick(refs, rows) do
    {Enum.filter(rows, &(&1.id in refs or &1.slug in refs)),
     Enum.reject(refs, fn r -> Enum.any?(rows, &(r in [&1.id, &1.slug])) end)}
  end

  defp ids(nil), do: nil
  defp ids(rows), do: Enum.map(rows, & &1.id)

  @doc """
  The share fields of an approval: `asked` (`resolve/2`) with the approver's `changes` over it. Every change must
  stay inside what was asked (`invalid_input` names the wider fields); `ops` are compared by the caller, which has
  the Op registry. `push` becomes `%{kind => %{env_id, filter}}` from the approver's targets.
  """
  @spec narrow(map(), map(), DateTime.t()) :: {:ok, map()} | {:error, Error.t()}
  def narrow(asked, changes, now) do
    limit = asked.duration_s && DateTime.add(now, asked.duration_s, :second)

    changes =
      Map.reject(changes, fn {k, v} -> is_nil(v) and k not in [:projects, :envs, :ops] end)

    fields =
      asked
      |> Map.take([:projects, :envs, :data_kinds, :mode, :ops])
      |> Map.merge(%{push: %{}, expires_at: limit})
      |> Map.merge(changes)

    case wider(fields, asked, limit) do
      [] ->
        {:ok, Map.take(fields, @share_fields)}

      wider ->
        {:error,
         Error.new(
           :invalid_input,
           "an approval can only narrow the request: #{Enum.join(wider, ", ")} would be wider than asked. Approve it narrower, then widen the share with ket_shares.update",
           %{reason: "wider_than_requested", fields: wider}
         )}
    end
  end

  defp wider(fields, asked, limit) do
    checks = [
      projects: wider_ids?(fields.projects, asked.projects),
      envs: wider_ids?(fields.envs, asked.envs),
      data_kinds: fields.data_kinds -- asked.data_kinds != [],
      mode: fields.mode == "read_write" and asked.mode == "read",
      push: Map.keys(fields.push) -- asked.push != [],
      expires_at: limit != nil and DateTime.after?(fields.expires_at, limit)
    ]

    for {k, true} <- checks, do: k
  end

  defp wider_ids?(_ids, nil), do: false
  defp wider_ids?(nil, _asked), do: true
  defp wider_ids?(ids, asked), do: ids -- asked != []
end
