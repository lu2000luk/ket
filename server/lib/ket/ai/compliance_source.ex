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
    {"openai.com",
     %{
       name: "OpenAI",
       country: "US",
       mechanism: "sccs",
       dpa_url: "https://openai.com/policies/data-processing-addendum/"
     }},
    {"anthropic.com",
     %{
       name: "Anthropic",
       country: "US",
       mechanism: "sccs",
       dpa_url: "https://www.anthropic.com/legal/data-processing-addendum"
     }},
    {"googleapis.com",
     %{
       name: "Google (Gemini)",
       country: "US",
       mechanism: "sccs",
       dpa_url: "https://cloud.google.com/terms/data-processing-addendum"
     }},
    {"openrouter.ai", %{name: "OpenRouter", country: "US", mechanism: "sccs"}},
    {"mistral.ai", %{name: "Mistral AI", country: "FR"}},
    {"deepseek.com", %{name: "DeepSeek", country: "CN"}},
    {"x.ai", %{name: "xAI", country: "US", mechanism: "sccs"}},
    {"groq.com", %{name: "Groq", country: "US", mechanism: "sccs"}},
    {"cohere.com", %{name: "Cohere", country: "CA", mechanism: "adequacy"}},
    {"azure.com", %{name: "Microsoft Azure", country: "US", mechanism: "sccs"}},
    {"amazonaws.com",
     %{
       name: "Amazon Web Services",
       country: "US",
       mechanism: "sccs",
       dpa_url: "https://aws.amazon.com/compliance/gdpr-center/"
     }}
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
            (vendor(p) || p).name,
            p.base_url,
            "AI features",
            "prompts, answers and files of AI features",
            p.env_id || p.project_id || "org",
            Keyword.merge(Subprocessors.vendor_opts(vendor(p)),
              region: (p.settings || %{})["region"],
              since: p.inserted_at
            )
          )
  end

  defp vendor(p), do: Subprocessors.by_host(@vendors, Subprocessors.host(p.base_url))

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
            engine(s.kind),
            s.base_url || SearchProvider.default_url(s.kind),
            "web search for AI features",
            "search queries derived from prompts",
            s.project_id,
            since: s.inserted_at
          )
  end

  defp engine(:brave), do: "Brave Search"
  defp engine(:searxng), do: "SearXNG"
  defp engine(kind), do: kind |> to_string() |> String.capitalize()
end
