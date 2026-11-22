defmodule Ket.Ops.Flags.DryRun do
  @moduledoc """
  Op `flags.dry_run` (05 §16 "dry run"): applies a proposed change of a flag's env state (a `flags.update`
  patch, a `flags.copy_state` source or a `flags.restore_revision` version) inside a transaction that is rolled
  back (`Ket.Flags.Store.preview/2`), and evaluates sample contexts against the current and the proposed state.
  Nothing is stored, broadcast or audited.
  """

  alias Ket.Flags.Eval.Result
  alias Ket.Flags.{Snapshot, Store}
  alias Ket.Ops.Flags.{Definition, EnvFlag, Evaluate}
  alias OpenApiSpex.Schema

  @max_samples 100

  defmodule Input do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsDryRunInput",
      type: :object,
      properties: %{
        env_id: %Schema{type: :string, description: "Environment id (`env_...`)"},
        key: Definition.key_property(),
        changes: %Schema{
          type: :object,
          description: "a flags.update patch (state fields), optionally with enabled",
          properties: Map.put(EnvFlag.state_properties(), :enabled, %Schema{type: :boolean}),
          additionalProperties: false
        },
        from_env_id: %Schema{
          type: :string,
          description: "or: preview flags.copy_state from there"
        },
        revision: %Schema{
          type: :integer,
          minimum: 1,
          description: "or: preview flags.restore_revision"
        },
        contexts: %Schema{
          type: :array,
          maxItems: 100,
          items: %Schema{type: :object},
          description: "sample evaluation contexts (05 §3.5)"
        },
        app_user_ids: %Schema{
          type: :array,
          maxItems: 100,
          items: %Schema{type: :string},
          description: "sample real users (their overrides and User Store data are used)"
        }
      },
      required: [:env_id, :key],
      additionalProperties: false
    })
  end

  defmodule Output do
    @moduledoc false
    require OpenApiSpex

    OpenApiSpex.schema(%{
      title: "FlagsDryRunOutput",
      type: :object,
      properties: %{
        changes: %Schema{type: :object, description: "field -> [current, proposed]"},
        proposed: %Schema{type: :object, description: "the proposed env state (flags.get shape)"},
        samples: %Schema{
          type: :array,
          items: %Schema{
            type: :object,
            description:
              "{context | app_user_id, before, after (flags.evaluate results), changed}"
          }
        },
        changed: %Schema{type: :integer, description: "samples whose variant or value changes"}
      }
    })
  end

  use Ket.Op,
    name: "flags.dry_run",
    summary: "Preview a flag change against sample users",
    description: """
    Shows what a change to a flag's state in this environment would do, without saving it. Give exactly one of:
    changes (a flags.update patch, may include enabled), from_env_id (a flags.copy_state preview) or revision (a
    flags.restore_revision preview). Returns the field diff, the proposed state, and for each sample (contexts
    and/or app_user_ids, at most 100 in total) the result before and after and whether it changes. Validation
    errors are the ones the real change would return.
    """,
    permission: "flags:read",
    resource_key: {:flag, :key},
    scope: :environment,
    input: Input,
    output: Output,
    http: {:post, "/api/v1/environments/:env_id/flags/:key/dry_run"},
    risk: :read,
    toolset: :flags,
    examples: [
      %{
        input: %{
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          key: "new-checkout",
          changes: %{default_serve: %{"variant" => "on"}},
          app_user_ids: ["u_1", "u_2"]
        },
        output: %{
          changes: %{default_serve: [%{variant: "off"}, %{variant: "on"}]},
          proposed: %{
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
            targets: %{},
            prerequisites: [],
            bucket_by: "user",
            track_exposures: true,
            hook_enabled: false,
            allow_user_overrides: true,
            allow_script_control: false,
            locality: "local",
            updated_by: "mem_01h455vb4pex5vsknk084sn02q"
          },
          samples: [
            %{
              app_user_id: "u_1",
              before: %{"value" => false, "variant" => "off", "reason" => "DEFAULT"},
              after: %{"value" => true, "variant" => "on", "reason" => "DEFAULT"},
              changed: true
            },
            %{
              app_user_id: "u_2",
              before: %{"value" => false, "variant" => "off", "reason" => "DEFAULT"},
              after: %{"value" => true, "variant" => "on", "reason" => "DEFAULT"},
              changed: true
            }
          ],
          changed: 2
        },
        note: "who flips if everyone gets on"
      }
    ]

  @impl true
  def run(actor, input, opts) do
    t = opts[:target]
    samples = samples(input)

    with :ok <- one_change(input),
         :ok <-
           if(length(samples) <= @max_samples,
             do: :ok,
             else: {:error, Ket.Error.new(:invalid_input, "at most #{@max_samples} samples")}
           ),
         :ok <-
           if(input.from_env_id,
             do: Definition.can_read(actor, t, input.from_env_id, input.key),
             else: :ok
           ),
         {:ok, old} <- Store.get(t.env_id, input.key),
         {:ok, new, {:ok, version, loaded}} <-
           Store.preview(fn -> write(t.env_id, input, actor) end, fn ->
             Snapshot.compile(t.env_id)
           end) do
      results =
        for {label, ctx} <- samples do
          before = eval(t.env_id, input.key, ctx, [])
          aft = eval(t.env_id, input.key, ctx, loaded: {version, loaded})

          Map.merge(label, %{
            before: before,
            after: aft,
            changed: before["variant"] != aft["variant"] or before["value"] != aft["value"]
          })
        end

      {:ok,
       %{
         changes: Store.diff(old, new),
         proposed: EnvFlag.render(new),
         samples: results,
         changed: Enum.count(results, & &1.changed)
       }}
    end
  end

  defp one_change(input) do
    case Enum.count([input.changes, input.from_env_id, input.revision], &(&1 != nil)) do
      1 ->
        :ok

      _ ->
        {:error,
         Ket.Error.new(:invalid_input, "give exactly one of changes, from_env_id, revision")}
    end
  end

  defp write(env_id, %{changes: %{} = c} = input, actor) do
    attrs = Map.reject(c, &is_nil(elem(&1, 1)))

    with {:ok, _} <- Store.update(env_id, input.key, Map.delete(attrs, :enabled), actor) do
      case attrs do
        %{enabled: e} -> Store.toggle(env_id, input.key, e, actor)
        _ -> Store.get(env_id, input.key)
      end
    end
  end

  defp write(env_id, %{from_env_id: from} = input, actor) when is_binary(from),
    do: Store.copy_state(from, env_id, input.key, actor)

  defp write(env_id, input, actor),
    do: Store.restore_revision(env_id, input.key, input.revision, actor)

  defp samples(input) do
    ctxs = for c <- input.contexts || [], do: {%{context: c}, Evaluate.json(c)}

    users =
      for u <- input.app_user_ids || [], do: {%{app_user_id: u}, %{"user" => %{"appId" => u}}}

    ctxs ++ users
  end

  defp eval(env_id, key, ctx, opts) do
    case Snapshot.evaluate_all(env_id, ctx, [keys: [key]] ++ opts) do
      {:ok, _v, %{^key => r}} -> Result.json(r)
      _ -> %{"value" => nil, "reason" => "ERROR", "errorCode" => "FLAG_NOT_FOUND"}
    end
  end
end
