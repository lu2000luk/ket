defmodule Ket.Ops.Dsr.Item do
  @moduledoc "A data subject request as the `dsr.*` Ops return it (06 §5.6.1)."
  require OpenApiSpex

  alias Ket.Compliance.{DSR, Jurisdictions}
  alias OpenApiSpex.Schema

  @time %Schema{type: :string, format: :"date-time", nullable: true}

  OpenApiSpex.schema(%{
    title: "DataSubjectRequest",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`dsr_` id"},
      env_id: %Schema{type: :string},
      type: %Schema{type: :string, enum: DSR.types()},
      status: %Schema{type: :string, enum: DSR.statuses()},
      subject: %Schema{
        type: :object,
        properties: %{
          kind: %Schema{type: :string, enum: ~w(app_user_id anonymous_id user_id email)},
          value: %Schema{type: :string, nullable: true, description: "null without pii:read"}
        }
      },
      reference: %Schema{type: :string, nullable: true},
      region: %Schema{
        type: :string,
        nullable: true,
        enum: DSR.regions(),
        description: "older name of jurisdiction, null for the ones it lacks"
      },
      jurisdiction: %Schema{type: :string, nullable: true, enum: Jurisdictions.names()},
      submission_id: %Schema{
        type: :string,
        nullable: true,
        description: "the data request form submission it came from (`dss_`)"
      },
      contact: %Schema{
        type: :string,
        enum: ~w(none email),
        description: "email: Ket tells the requester when it is done"
      },
      options: %Schema{type: :object, additionalProperties: true},
      requested_by: %Schema{type: :string},
      requested_at: @time,
      deadline_at: @time,
      logically_done_at: %{
        @time
        | description: "erase: when no store showed the person's data any more"
      },
      completed_at: %{@time | description: "erase: when the deletes were physically applied"},
      error: %Schema{type: :string, nullable: true},
      tasks: %Schema{
        type: :array,
        description: "one per store holding subject data",
        items: %Schema{
          type: :object,
          properties: %{
            store: %Schema{type: :string},
            state: %Schema{type: :string, enum: ~w(pending queued running done failed skipped)},
            rows_affected: %Schema{type: :integer, nullable: true},
            attempts: %Schema{type: :integer},
            error: %Schema{type: :string, nullable: true}
          }
        }
      },
      report_url: %Schema{
        type: :string,
        nullable: true,
        description: "completion report (JSON) link, valid 15 minutes"
      },
      export_ready: %Schema{
        type: :boolean,
        description: "access: the export can be downloaded (dsr.download)"
      },
      export_expires_at: @time
    }
  })

  @doc false
  def view(r, opts) do
    %{
      id: r.id,
      env_id: r.env_id,
      type: r.type,
      status: r.status,
      subject: %{
        kind: r.subject_kind,
        value: if(opts[:mask_pii], do: nil, else: DSR.subject_value(r))
      },
      reference: r.reference,
      region: r.region,
      jurisdiction: r.jurisdiction || r.region,
      submission_id: r.submission_id,
      contact: r.contact,
      options: r.options,
      requested_by: r.requested_by,
      requested_at: r.requested_at,
      deadline_at: r.deadline_at,
      logically_done_at: r.logically_done_at,
      completed_at: r.completed_at,
      error: r.error,
      tasks:
        for(
          t <- DSR.tasks(r.id),
          do: Map.take(t, [:store, :state, :rows_affected, :attempts, :error])
        ),
      report_url: DSR.report_url(r),
      export_ready:
        is_binary(r.export_key) and r.export_expires_at != nil and
          DateTime.compare(r.export_expires_at, DateTime.utc_now()) == :gt,
      export_expires_at: r.export_expires_at
    }
  end

  @doc false
  def example(overrides \\ %{}),
    do:
      Map.merge(
        %{
          id: "dsr_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          type: "erase",
          status: "processing",
          subject: %{kind: "app_user_id", value: "u_123"},
          reference: "ZD-4411",
          region: "gdpr",
          jurisdiction: "gdpr",
          submission_id: nil,
          contact: "none",
          options: %{"retain_consent_proof" => true, "include_derived" => true},
          requested_by: "key_01h455vb4pex5vsknk084sn02q",
          requested_at: "2026-11-21T10:00:00.000000Z",
          deadline_at: "2026-12-21T10:00:00.000000Z",
          logically_done_at: nil,
          completed_at: nil,
          error: nil,
          tasks: [
            %{store: "app:user_kv", state: "done", rows_affected: 3, attempts: 1, error: nil},
            %{store: "ch:events", state: "queued", rows_affected: nil, attempts: 0, error: nil}
          ],
          report_url: nil,
          export_ready: false,
          export_expires_at: nil
        },
        overrides
      )
end
