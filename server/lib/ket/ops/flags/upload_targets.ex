defmodule Ket.Ops.Flags.UploadTargets do
  @moduledoc """
  Op `flags.upload_targets` (05 §2.1 `flag_target_sets`): individual-target lists larger than the 1000 inline ids,
  uploaded in chunks (`ids` and/or `csv`, at most 10,000 per call) under an upload id, then swapped into the
  state in one call (`commit`, default true). CSV: one id per line in the first column; `header: true` skips the
  first line; surrounding double quotes are removed and blank lines skipped.
  """

  alias Ket.Flags.Store
  alias Ket.Ops.Flags.{Definition, EnvFlag}
  alias OpenApiSpex.Schema

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsUploadTargetsInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        variant: %Schema{type: :string, description: "the variant these units get"},
        ids: %Schema{type: :array, maxItems: 10_000, items: %Schema{type: :string}},
        csv: %Schema{type: :string, maxLength: 2_700_000, description: "ids, one per line"},
        header: %Schema{type: :boolean, description: "the csv's first line is a header"},
        upload_id: %Schema{
          type: :string,
          description: "continue this upload (from an earlier call)"
        },
        commit: %Schema{type: :boolean, description: "swap the upload in now (default true)"},
        mode: %Schema{
          type: :string,
          enum: ["replace", "add"],
          description: "replace the variant's targets (default) or add to them"
        }
      },
      required: [:env_id, :key, :variant],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsUploadTargetsOutput",
      type: :object,
      properties: %{
        upload_id: %Schema{type: :string},
        count: %Schema{type: :integer, description: "ids in the upload so far"},
        committed: %Schema{type: :boolean},
        flag: %Schema{
          allOf: [EnvFlag],
          nullable: true,
          description: "the new state once committed"
        }
      }
    })
  end

  use Ket.Op,
    name: "flags.upload_targets",
    summary: "Upload a large target list for a flag variant",
    description: """
    Uploads unit ids (user ids, or whatever the flag's bucket_by uses) that get `variant`, for lists beyond the
    1000 ids flags.update takes inline (up to 1,000,000 per set). Send ids (array) or csv (one id per line,
    first column), at most 10,000 per call. With commit false the ids are staged under the returned upload_id;
    pass it on the next calls and commit with the last one. Committing sets targets[variant] to the set
    (mode replace) or adds the variant's previous targets to it (mode add). Sets over 50,000 ids make the flag
    evaluated by Ket instead of SDKs.
    """,
    permission: "flags:write",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/targets/upload"},
    risk: :write,
    toolset: :flags,
    confirm: :production,
    approval: true,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "beta",
          variant: "on",
          csv: "user_id\nu_1\nu_2\n",
          header: true
        },
        output: %{
          upload_id: "tus_01h455vb4pex5vsknk084sn02q",
          count: 2,
          committed: true,
          flag: %{
            id: "flg_01h455vb4pex5vsknk084sn02q",
            project_id: "prj_01h455vb4pex5vsknk084sn02q",
            key: "new-checkout",
            name: "New checkout",
            description: nil,
            value_type: "boolean",
            variants: [%{key: "on", value: true}, %{key: "off", value: false}],
            value_schema: nil,
            enum_values: nil,
            lifecycle: "temporary",
            owner_member_id: nil,
            tags: [],
            expires_on: nil,
            client_visible: false,
            archived_at: nil,
            updated_at: "2026-03-01T10:00:00.000Z",
            env_id: "env_01h455vb4pex5vsknk084sn02q",
            version: 8,
            enabled: true,
            off_variant: "off",
            default_serve: %{variant: "off"},
            rules: [],
            targets: %{"on" => %{"count" => 2}},
            prerequisites: [],
            bucket_by: "user",
            track_exposures: true,
            hook_enabled: false,
            allow_user_overrides: true,
            allow_script_control: false,
            locality: "local",
            updated_by: "mem_01h455vb4pex5vsknk084sn02q"
          }
        },
        note: "one-shot CSV upload"
      }
    ]

  # staging ids changes nothing; the committing call is the change
  @impl Ket.Op
  def approval_exempt?(input), do: input.commit == false

  @impl Ket.Op
  def approval_base(input, t), do: EnvFlag.approval_base(t.env_id, input.key)

  @impl true
  def run(actor, input, opts) do
    env_id = opts[:target].env_id
    ids = (input.ids || []) ++ csv(input.csv, input.header == true)
    mode = if input.mode == "add", do: :add, else: :replace

    with {:ok, old} <- Store.get(env_id, input.key),
         {:ok, up} <- Store.stage_targets(env_id, input.key, input.variant, input.upload_id, ids) do
      if input.commit == false,
        do:
          {:ok, %{upload_id: up.set_id, count: up.count, committed: false, flag: nil, id: old.id},
           %{upload_id: [nil, up.set_id], staged: [nil, length(ids)]}},
        else: commit(env_id, input, up, old, mode, actor)
    end
  end

  defp commit(env_id, input, up, old, mode, actor) do
    with {:ok, new} <- Store.commit_targets(env_id, input.key, up.set_id, mode, actor) do
      {:ok,
       %{
         upload_id: up.set_id,
         count: get_in(new.targets, [input.variant, "count"]),
         committed: true,
         flag: EnvFlag.render(new),
         id: new.id
       }, Map.put(Definition.diff(old, new, [:version, :targets]), :upload_id, [nil, up.set_id])}
    end
  end

  defp csv(nil, _header), do: []

  defp csv(text, header) do
    lines = String.split(text, ~r/\r?\n/)
    lines = if header, do: Enum.drop(lines, 1), else: lines

    lines
    |> Enum.map(
      &(&1
        |> String.split(",", parts: 2)
        |> hd()
        |> String.trim()
        |> String.trim(~s(")))
    )
    |> Enum.reject(&(&1 == ""))
  end
end
