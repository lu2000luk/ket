defmodule Ket.AI.ComplianceSource do
  @moduledoc """
  The AI entries of the subprocessor list (`Ket.Compliance.Subprocessors`, 06 §5.13): every live provider of the
  registry (org and project level) and every search provider of the org's projects. AI egress is the one path
  where personal data leaves the install by default (06 §5.7).
  """
  @behaviour Ket.Compliance.Subprocessors.Source

  import Ecto.Query, only: [from: 2]

  alias Ket.AI.{ProviderRow, SearchProvider}
  alias Ket.Compliance.Subprocessors
  alias Ket.Repo

  # by host, not by API format: `openai` is also the format of every OpenAI-compatible server
  @vendors [
    {"openai.com", "OpenAI"},
    {"anthropic.com", "Anthropic"},
    {"googleapis.com", "Google (Gemini)"},
    {"openrouter.ai", "OpenRouter"}
  ]

  @impl true
  def subprocessors(org_id), do: providers(org_id) ++ search(org_id)

  defp providers(org_id) do
    for p <-
          Repo.all(
            from(p in ProviderRow,
              where: p.org_id == ^org_id and is_nil(p.deleted_at) and is_nil(p.disabled_at)
            )
          ),
        do:
          Subprocessors.entry(
            "ai_provider",
            vendor(p),
            p.base_url,
            "AI proxy upstream (#{p.slug})",
            "prompts, completions and files sent through the AI proxy",
            p.env_id || p.project_id || "org",
            region: (p.settings || %{})["region"]
          )
  end

  defp vendor(p) do
    host = Subprocessors.host(p.base_url) || ""

    Enum.find_value(@vendors, p.name, fn {domain, name} ->
      if host == domain or String.ends_with?(host, "." <> domain), do: name
    end)
  end

  defp search(org_id) do
    projects = Enum.map(Ket.Tenancy.list_projects(org_id), & &1.id)

    for s <-
          Repo.all(
            from(s in SearchProvider,
              where: s.project_id in ^projects and is_nil(s.disabled_at)
            )
          ),
        do:
          Subprocessors.entry(
            "ai_search",
            "Web search (#{s.kind})",
            s.base_url || SearchProvider.default_url(s.kind),
            "web search for the AI `web` plugin",
            "search queries derived from prompts",
            s.project_id
          )
  end
end
