defmodule Ket.Audit.SensitiveRead do
  @moduledoc """
  Audit rows for sensitive reads (06 §5.9): op `read:<name>`, best effort (a read has no transaction to roll back,
  and a failed audit insert never fails the read; it is logged). `Ket.Ops` writes one for every `audit_read: true`
  Op and for every PII-output Op an agent or MCP client calls; `record/4` is for reads outside an Op, `download/4`
  for presigned object downloads (`KetWeb.Objects`: exports, attachments, replays), where the link is the
  credential and the actor is the link (`actor_kind` `link`, `actor_id` the first 16 hex chars of its SHA-256).
  """
  require Logger

  @doc """
  Records `read:<name>` by `actor` on `target` (`org_id`, optional `project_id`/`env_id`). Attrs: `resource_type`
  (default the name's first segment), `resource_id`, `changes` (`field => [nil, value]`, no secrets), `ip`,
  `user_agent`.
  """
  @spec record(map(), String.t(), map(), map()) :: :ok
  def record(actor, name, target, attrs \\ %{}) do
    %{
      org_id: target[:org_id],
      project_id: target[:project_id],
      env_id: target[:env_id],
      actor_kind: to_string(actor.kind),
      actor_id: actor.id,
      on_behalf_of: Map.get(actor, :on_behalf_of),
      key_id: Map.get(actor, :key_id),
      via: Map.get(actor, :via) && to_string(actor.via),
      op: "read:" <> name,
      resource_type: attrs[:resource_type] || name |> String.split(".") |> hd(),
      resource_id: attrs[:resource_id],
      changes: attrs[:changes] || %{},
      request_id: Map.get(actor, :request_id),
      ip: attrs[:ip],
      user_agent: attrs[:user_agent]
    }
    |> insert(name)
  end

  @doc "Records a presigned download of object `key` (`read:objects.download`); keys outside an org are skipped."
  @spec download(String.t(), String.t(), String.t() | nil, String.t() | nil) :: :ok
  def download(key, token, ip, user_agent) do
    with {org, prj, env, kind, id} <- parts(String.split(key, "/")),
         true <- Ket.ID.decode(org, "org") != :error do
      link = :crypto.hash(:sha256, token) |> Base.encode16(case: :lower) |> binary_part(0, 16)

      record(
        %{kind: "link", id: link},
        "objects.download",
        %{org_id: org, project_id: id_or_nil(prj, "prj"), env_id: id_or_nil(env, "env")},
        %{
          resource_type: kind,
          resource_id: id,
          changes: %{key: [nil, key]},
          ip: ip,
          user_agent: user_agent
        }
      )
    else
      _ -> :ok
    end
  end

  # a legal document's file (22 §14.5): <org>/<prj>/legal/<lgd>/<ldv>/<file>
  defp parts([org, prj, "legal", doc | _]), do: {org, prj, nil, "legal_documents", doc}

  defp parts([org, prj, env, kind | _] = segs),
    do: {org, prj, env, kind, List.last(segs)}

  defp parts(_), do: nil

  defp id_or_nil(nil, _prefix), do: nil
  defp id_or_nil(id, prefix), do: if(Ket.ID.decode(id, prefix) == :error, do: nil, else: id)

  defp insert(attrs, name) do
    case Ket.Audit.record(attrs) do
      {:ok, _} -> :ok
      {:error, _} -> Logger.error("sensitive read audit of #{name} failed")
    end

    :ok
  rescue
    e ->
      Logger.error("sensitive read audit of #{name} failed: #{Exception.message(e)}")
      :ok
  end
end
