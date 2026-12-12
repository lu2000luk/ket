defmodule Ket.Ops.Links.Item do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "TrackedLink",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`lnk_` id"},
      env_id: %Schema{type: :string},
      slug: %Schema{type: :string},
      url: %Schema{
        type: :string,
        description:
          "the short link `<public URL>/l/<slug>`, or `<links_base_url>/<slug>` (links.settings_update)"
      },
      name: %Schema{type: :string, nullable: true},
      destination_url: %Schema{type: :string},
      utm: %Schema{type: :object},
      target: %Schema{
        type: :string,
        description: "where the link redirects: destination with UTMs"
      },
      click_filters: %Schema{
        type: :boolean,
        description:
          "false: every visit counts (the env's click filters, links.settings_update, are skipped)"
      },
      created_by: %Schema{type: :string},
      expires_at: %Schema{type: :string, format: :"date-time", nullable: true},
      archived_at: %Schema{type: :string, format: :"date-time", nullable: true},
      inserted_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })

  @doc false
  def properties,
    do: %{
      name: %Schema{type: :string, minLength: 1, maxLength: 200, nullable: true},
      destination_url: %Schema{type: :string, maxLength: 4096, description: "an http(s) URL"},
      utm: %Schema{
        type: :object,
        description: "added as utm_<k> query parameters",
        properties:
          Map.new(
            ~w(source medium campaign term content id)a,
            &{&1, %Schema{type: :string, maxLength: 200}}
          ),
        additionalProperties: false
      },
      expires_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "after this the link answers 404"
      },
      click_filters: %Schema{
        type: :boolean,
        description: "false: every visit counts, skipping the env's click filters (default true)"
      }
    }

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "lnk_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          slug: "aZ3kQ9x",
          url: "https://ket.example.com/l/aZ3kQ9x",
          name: "Spring newsletter",
          destination_url: "https://example.com/pricing",
          utm: %{"source" => "newsletter", "campaign" => "spring"},
          target: "https://example.com/pricing?utm_campaign=spring&utm_source=newsletter",
          click_filters: true,
          created_by: "mem_01h455vb4pex5vsknk084sn02q",
          expires_at: nil,
          archived_at: nil,
          inserted_at: "2026-11-21T10:00:00.000000Z",
          updated_at: "2026-11-21T10:00:00.000000Z"
        },
        over
      )

  @doc false
  def id_input,
    do: %{
      env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
      id: %Schema{type: :string, description: "`lnk_` id or slug"}
    }
end
