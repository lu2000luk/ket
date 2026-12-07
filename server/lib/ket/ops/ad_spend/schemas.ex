defmodule Ket.Ops.AdSpend.Schemas do
  @moduledoc false
  # shared input properties, views and examples of the `ad_spend_sources.*` and `ad_spend.*` Ops (22 §11)
  alias Ket.AdSpend
  alias Ket.AdSpend.{Run, Source}
  alias Ket.Integrations.AdSpend.Versions
  alias OpenApiSpex.Schema

  @ids %{
    env_id: "env_01h455vb4pex5vsknk084sn02q",
    id: "ads_01h455vb4pex5vsknk084sn02q",
    integration_id: "int_01h455vb4pex5vsknk084sn02q",
    run_id: "isr_01h455vb4pex5vsknk084sn02q"
  }

  def ids, do: @ids

  def env, do: %{env_id: %Schema{type: :string, description: "Environment id (`env_...`)"}}

  def id, do: %Schema{type: :string, description: "spend source id (`ads_...`) or name"}

  def date(description),
    do: %Schema{type: :string, pattern: "^\\d{4}-\\d{2}-\\d{2}$", description: description}

  def map(description),
    do: %Schema{type: :object, additionalProperties: true, description: description}

  @doc false
  # the settings of create and update
  def fields,
    do: %{
      name: %Schema{
        type: :string,
        pattern: "^[a-z0-9][a-z0-9_-]{0,62}$",
        description: "unique in the environment"
      },
      platform: %Schema{
        type: :string,
        maxLength: 40,
        description: "a label such as tiktok_ads (integration sources: the install's kind)"
      },
      integration: %Schema{
        type: :string,
        description:
          "kind integration: the install (`int_` id or name) of google_ads, meta_ads or linkedin_ads"
      },
      accounts: %Schema{
        type: :array,
        items: %Schema{type: :string, maxLength: 64},
        maxItems: 100,
        description: "ad account ids of the install (empty: every account it reaches)"
      },
      level: %Schema{
        type: :string,
        enum: Source.levels(),
        description: "campaign (default), ad_group or ad"
      },
      restatement_days: %Schema{type: :integer, minimum: 0, maximum: 28, description: "default 7"},
      schedule_hours: %Schema{
        type: :integer,
        minimum: 1,
        maximum: 168,
        description: "sync interval, default 6"
      },
      api_version: %Schema{
        type: :string,
        description: "pinned API version (default: the kind's default)"
      },
      conversions:
        map(
          "platform-reported conversions (22 §9.8): Meta action_types, action_attribution_windows, " <>
            "use_unified_attribution_setting; Google metric (conversions|all_conversions), conversion_actions; " <>
            "LinkedIn conversion_ids"
        ),
      column_map:
        map(
          "upload, sheet, object_store, table: {preset?, fields: {field: {column}|{const}|{expr}}, decimal?, " <>
            "date_format?, delimiter?}; {expr} (SQL) for table sources only"
        ),
      file: file(),
      credentials: credentials(),
      table: table(),
      currency: %Schema{
        type: :string,
        pattern: "^[A-Za-z]{3}$",
        description: "default currency of rows without one"
      },
      url: %Schema{
        type: :string,
        maxLength: 2048,
        description: "kind sheet: an https CSV or XLSX URL"
      },
      script: %Schema{
        type: :string,
        maxLength: 300,
        description: "kind script: the script's path or `scr_` id"
      },
      job: %Schema{
        type: :string,
        maxLength: 200,
        description: "kind script: its schedules.cron job name"
      },
      enabled: %Schema{type: :boolean}
    }

  def file,
    do: %Schema{
      type: :object,
      properties: %{
        provider: %Schema{type: :string, enum: ~w(s3 r2 gcs azure)},
        bucket: %Schema{type: :string, description: "bucket, or the Azure container"},
        prefix: %Schema{type: :string, description: "listed prefix (default none)"},
        glob: %Schema{
          type: :string,
          description: "matched below the prefix: * (not /), ** (anything), ? (default *)"
        },
        format: %Schema{
          type: :string,
          enum: ~w(csv xlsx json ndjson),
          description: "default: by extension"
        },
        pick: %Schema{type: :string, enum: ~w(latest all), description: "default latest"},
        endpoint: %Schema{
          type: :string,
          description: "custom endpoint (MinIO, an emulator, R2 by URL)"
        },
        region: %Schema{type: :string},
        account_id: %Schema{type: :string, description: "R2 account id"}
      },
      required: [:provider, :bucket],
      additionalProperties: false,
      description: "kind object_store: where the spend files are (22 §9.6)"
    }

  def credentials,
    do: %Schema{
      type: :object,
      properties: %{
        access_key_id: %Schema{type: :string, maxLength: 256},
        secret_access_key: %Schema{type: :string, maxLength: 512},
        account: %Schema{type: :string, maxLength: 256, description: "Azure storage account"},
        key: %Schema{type: :string, maxLength: 512, description: "Azure account key (base64)"}
      },
      additionalProperties: false,
      description:
        "kind object_store: access_key_id and secret_access_key (S3, R2, GCS HMAC) or the Azure account and " <>
          "key; sealed in the vault, never returned"
    }

  def table,
    do: %Schema{
      type: :object,
      properties: %{
        table: %Schema{
          type: :string,
          maxLength: 128,
          description: "a table or view the SQL editor reads (name or database.name)"
        }
      },
      required: [:table],
      additionalProperties: false,
      description:
        "kind table: the analytics table or view holding spend (needs sql:read and pii:read)"
    }

  @doc false
  # a table source runs SQL as the env's editor user and copies its values: sql:read and pii:read, as the editor
  def table_allowed(%Ket.Actor{kind: :script}, _target, _kind), do: :ok

  def table_allowed(actor, target, "table") do
    case Enum.reject(~w(sql:read pii:read), &Ket.Authz.can?(actor, &1, target)) do
      [] ->
        :ok

      [p | _] ->
        {:error,
         Ket.Error.new(:forbidden, "table sources need sql:read and pii:read", %{permission: p})}
    end
  end

  def table_allowed(_actor, _target, _kind), do: :ok

  @doc false
  # string keys all the way down (Op inputs are atom-keyed structs)
  def params(input, drop \\ [:env_id, :id]) do
    input
    |> Ket.Op.params()
    |> Map.drop(drop)
    |> strings()
  end

  def strings(%{__struct__: _} = s), do: s |> Map.from_struct() |> strings()
  def strings(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), strings(v)} end)
  def strings(l) when is_list(l), do: Enum.map(l, &strings/1)
  def strings(v), do: v

  def created_by(%Ket.Actor{kind: kind, id: id}), do: "#{kind}:#{id}"

  @doc false
  # one row of ad_spend.upsert (22 §9.4, the script AdSpendRow in snake case)
  def upsert_row do
    str = %Schema{type: :string, maxLength: 512}

    %Schema{
      type: :object,
      properties: %{
        date: date("the platform's reporting day"),
        spend: %Schema{type: :number, description: "major units of currency"},
        currency: %Schema{
          type: :string,
          pattern: "^[A-Za-z]{3}$",
          description: "default: the source's currency"
        },
        platform: str,
        account_id: str,
        campaign_id: str,
        campaign_name: str,
        ad_group_id: str,
        ad_group_name: str,
        ad_id: str,
        impressions: %Schema{type: :integer, minimum: 0},
        clicks: %Schema{type: :integer, minimum: 0},
        platform_conversions: %Schema{type: :number},
        platform_conversion_value: %Schema{type: :number, description: "major units of currency"},
        utm_source: str,
        utm_medium: str,
        utm_campaign: str,
        utm_content: str,
        utm_term: str
      },
      required: [:date, :spend],
      additionalProperties: false
    }
  end

  # -- views ----------------------------------------------------------------------------------------------------------

  def source(%Source{} = s, last \\ nil) do
    %{
      id: s.id,
      env_id: s.env_id,
      name: s.name,
      kind: s.kind,
      platform: s.platform,
      integration_id: s.integration_id,
      accounts: s.accounts || [],
      level: s.level,
      restatement_days: s.restatement_days,
      schedule_hours: s.schedule_hours,
      api_version: s.api_version,
      api_version_sunset: s.api_version && sunset(s),
      conversions: s.conversions || %{},
      column_map: s.column_map || %{},
      currency: s.currency,
      url: s.url,
      script: s.script,
      job: s.job,
      template: s.template,
      file: s.file,
      table: s.table_ref,
      has_credentials: s.credentials_enc != nil,
      has_script_state: s.script_state_enc != nil,
      status: s.status,
      status_reason: s.status_reason,
      failures: s.failures,
      enabled: s.enabled,
      last_synced_day: s.last_synced_day && Date.to_iso8601(s.last_synced_day),
      last_sync_at: s.last_sync_at,
      last_success_at: s.last_success_at,
      freshness_hours:
        s.last_success_at &&
          Float.round(DateTime.diff(DateTime.utc_now(), s.last_success_at) / 3600, 2),
      last_error: s.last_error,
      next_sync_at: s.next_sync_at,
      last_run: last && run(last),
      created_by: s.created_by,
      created_at: s.inserted_at,
      updated_at: s.updated_at
    }
  end

  defp sunset(s) do
    case Versions.sunset(s.platform, s.api_version) do
      nil -> nil
      d -> Date.to_iso8601(d)
    end
  end

  def run(%Run{} = r),
    do: %{
      id: r.id,
      source_id: r.source_id,
      kind: r.kind,
      status: r.status,
      params: r.params || %{},
      stats: r.stats || %{},
      cursor: r.cursor || %{},
      error: r.error,
      job_id: r.job_id,
      created_by: r.created_by,
      started_at: r.started_at,
      finished_at: r.finished_at
    }

  def with_last(%Source{} = s), do: source(s, AdSpend.last_runs([s.id])[s.id])

  # -- examples -------------------------------------------------------------------------------------------------------

  def run_example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.run_id,
          source_id: @ids.id,
          kind: "sync",
          status: "ok",
          params: %{},
          stats: %{
            "accounts" => 1,
            "rows_read" => 62,
            "written" => 31,
            "from" => "2026-11-28",
            "to" => "2026-12-05"
          },
          cursor: %{},
          error: nil,
          job_id: 4812,
          created_by: "system",
          started_at: "2026-12-05T06:00:00.000Z",
          finished_at: "2026-12-05T06:00:04.000Z"
        },
        extra
      )

  def example(extra \\ %{}),
    do:
      Map.merge(
        %{
          id: @ids.id,
          env_id: @ids.env_id,
          name: "google-main",
          kind: "integration",
          platform: "google_ads",
          integration_id: @ids.integration_id,
          accounts: ["1234567890"],
          level: "campaign",
          restatement_days: 7,
          schedule_hours: 6,
          api_version: "v25",
          api_version_sunset: nil,
          conversions: %{"metric" => "conversions"},
          column_map: %{},
          currency: nil,
          url: nil,
          script: nil,
          job: nil,
          template: nil,
          file: nil,
          table: nil,
          has_credentials: false,
          has_script_state: false,
          status: "ok",
          status_reason: nil,
          failures: 0,
          enabled: true,
          last_synced_day: "2026-12-05",
          last_sync_at: "2026-12-05T06:00:04.000Z",
          last_success_at: "2026-12-05T06:00:04.000Z",
          freshness_hours: 1.5,
          last_error: nil,
          next_sync_at: "2026-12-05T12:00:00.000Z",
          last_run: run_example(),
          created_by: "member:mem_01h455vb4pex5vsknk084sn02q",
          created_at: "2026-12-01T10:00:00.000Z",
          updated_at: "2026-12-05T06:00:04.000Z"
        },
        extra
      )
end

defmodule Ket.Ops.AdSpend.RunView do
  @moduledoc false
  require OpenApiSpex
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "AdSpendRun",
    type: :object,
    description: "a run of a spend source (`isr_`)",
    properties: %{
      id: %Schema{type: :string, description: "`isr_` run id"},
      source_id: %Schema{type: :string},
      kind: %Schema{type: :string, enum: ~w(sync backfill upload repin recompute_fx)},
      status: %Schema{type: :string, enum: ~w(running ok partial error cancelled)},
      params: %Schema{type: :object, additionalProperties: true},
      stats: %Schema{
        type: :object,
        additionalProperties: true,
        description:
          "rows read, written and rejected, errors (upload: file lines), calls, rate-limit waits, window"
      },
      cursor: %Schema{
        type: :object,
        additionalProperties: true,
        description: "backfill: next window start"
      },
      error: %Schema{type: :string, nullable: true},
      job_id: %Schema{type: :integer, nullable: true},
      created_by: %Schema{type: :string},
      started_at: %Schema{type: :string, format: :"date-time"},
      finished_at: %Schema{type: :string, format: :"date-time", nullable: true}
    }
  })
end

defmodule Ket.Ops.AdSpend.SourceView do
  @moduledoc false
  require OpenApiSpex
  alias Ket.AdSpend.Source
  alias Ket.Ops.AdSpend.RunView
  alias OpenApiSpex.Schema

  str = %Schema{type: :string, nullable: true}
  at = %Schema{type: :string, format: :"date-time", nullable: true}

  OpenApiSpex.schema(%{
    title: "AdSpendSource",
    type: :object,
    description: "a spend source (`ads_`); script_state and credentials are never returned",
    properties: %{
      id: %Schema{type: :string, description: "`ads_` id"},
      env_id: %Schema{type: :string},
      name: %Schema{type: :string},
      kind: %Schema{type: :string, enum: Source.kinds()},
      platform: %Schema{type: :string},
      integration_id: str,
      accounts: %Schema{type: :array, items: %Schema{type: :string}},
      level: %Schema{type: :string},
      restatement_days: %Schema{type: :integer},
      schedule_hours: %Schema{type: :integer},
      api_version: str,
      api_version_sunset: %Schema{
        type: :string,
        nullable: true,
        description: "known sunset date of the pin"
      },
      conversions: %Schema{type: :object, additionalProperties: true},
      column_map: %Schema{type: :object, additionalProperties: true},
      currency: str,
      url: str,
      script: str,
      job: str,
      template: str,
      file: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description: "kind object_store: provider, bucket, prefix, glob, format, pick"
      },
      table: %Schema{
        type: :object,
        nullable: true,
        additionalProperties: true,
        description: "kind table: {table}"
      },
      has_credentials: %Schema{type: :boolean, description: "object_store credentials are set"},
      has_script_state: %Schema{type: :boolean},
      status: %Schema{type: :string, enum: Source.statuses()},
      status_reason: str,
      failures: %Schema{type: :integer},
      enabled: %Schema{type: :boolean},
      last_synced_day: %Schema{
        type: :string,
        nullable: true,
        description: "newest day written (YYYY-MM-DD)"
      },
      last_sync_at: at,
      last_success_at: at,
      freshness_hours: %Schema{
        type: :number,
        nullable: true,
        description: "hours since the last successful write"
      },
      last_error: str,
      next_sync_at: at,
      last_run: %Schema{allOf: [RunView], nullable: true},
      created_by: %Schema{type: :string},
      created_at: %Schema{type: :string, format: :"date-time"},
      updated_at: %Schema{type: :string, format: :"date-time"}
    }
  })
end
