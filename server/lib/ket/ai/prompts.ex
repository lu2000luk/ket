defmodule Ket.AI.Prompts do
  @moduledoc """
  Managed prompts (04 §15.1, OD-14): `Ket.AI.Prompt` (project, `prm_`), immutable `Ket.AI.PromptVersion`s (`pmv_`,
  numbered 1, 2, …) and per-env `Ket.AI.PromptLabel`s (`production`, `staging`, custom). Moving a label keeps the
  version it replaced, so `rollback_label/4` moves it back.

  A version's `template` is a list of `%{"role" => system | developer | user | assistant, "content" => text}` with
  mustache `{{name}}` (or `{{a.b}}`) placeholders; `variables_schema` (the `Ket.Flags.Schema` subset) validates the
  variables and its `properties.*.default` fill missing ones. `params` are request defaults in OpenAI Chat names
  (`temperature`, `top_p`, `max_tokens`, `stop`, … ; mapped for the other formats), `cache_breakpoints` the template
  message indexes that end a cached prefix (at most 4): rendered as `cache_control` for Anthropic Messages and for
  OpenRouter targets of OpenAI Chat; other providers cache prefixes implicitly. A variable inside the cached prefix
  is allowed but reported as a warning (§8.2: variables belong after the last breakpoint).

  Use (§15.1): `model: "ket/prompt:<slug>[@<label>]"` on any chat ingress (label default `production`) with
  `ket_prompt_variables` and extra turns in the body (`render/5`), `GET /ai/v1/prompts/<slug>` for SDKs, or Op
  `ai_prompts.render`.

  A prompt's `type` (owner item 3k) is `managed` (all of the above) or `basic`: a versioned plain text (`content`, at
  most 100 KB, stored as one system message without a model) that requests include in a system message as
  `%{ket:prompts:<slug>}` (`Ket.AI.PromptTemplating`) and scripts read with `ai.prompts.get`. Changing the type
  (`update/3`) writes a converted copy of the latest version and returns warnings: labels keep their versions.
  """
  import Ecto.Query

  alias Ket.AI.{Prompt, PromptCache, PromptLabel, PromptVersion, Snapshot}
  alias Ket.{Error, Repo}
  alias Ket.Flags.Schema

  @slug ~r/\A[a-z0-9][a-z0-9_-]{0,63}\z/
  @label ~r/\A[a-z0-9][a-z0-9_.-]{0,63}\z/
  @var ~r/\{\{\s*([A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*)\s*\}\}/
  @roles ~w(system developer user assistant)
  @reserved ~w(model messages input contents system systemInstruction stream ket_prompt_variables)
  @max_messages 100
  @max_content 100_000
  @default_label "production"
  @an_default_max_tokens 1024
  @types ~w(managed basic)

  @doc "The prompt types."
  def types, do: @types

  @doc "The label a `ket/prompt:<slug>` reference without `@label` uses."
  def default_label, do: @default_label

  @doc "Parses `ket/prompt:<slug>[@<label>]`; `:no` for any other model name."
  @spec parse_ref(term()) :: {:ok, String.t(), String.t()} | :no
  def parse_ref("ket/prompt:" <> rest) do
    case String.split(rest, "@", parts: 2) do
      [slug] -> {:ok, slug, @default_label}
      [slug, label] -> {:ok, slug, label}
    end
  end

  def parse_ref(_), do: :no

  # --- prompts ----------------------------------------------------------------------------------------------------

  @doc "A page of the project's prompts by slug."
  @spec list(String.t(), keyword()) ::
          {:ok, {[Prompt.t()], String.t() | nil}} | {:error, Error.t()}
  def list(project_id, opts) do
    from(p in Prompt, where: p.project_id == ^project_id and is_nil(p.deleted_at))
    |> Repo.Page.query([asc: :slug], opts[:limit], opts[:after])
  end

  @doc "A prompt of the project by id (`prm_…`) or slug."
  @spec fetch(String.t(), String.t()) :: {:ok, Prompt.t()} | {:error, Error.t()}
  def fetch(project_id, ref) when is_binary(ref) do
    q = from(p in Prompt, where: p.project_id == ^project_id and is_nil(p.deleted_at))

    q =
      case Ket.ID.decode(ref, "prm") do
        {:ok, _} -> where(q, [p], p.id == ^ref)
        :error -> where(q, [p], p.slug == ^ref)
      end

    case Repo.one(q) do
      nil -> {:error, Error.new(:not_found, "no prompt #{inspect(ref)} in this project")}
      p -> {:ok, p}
    end
  end

  @doc "The prompt's latest version number (0 without versions) and its labels in every environment."
  @spec details(Prompt.t()) :: %{latest: non_neg_integer(), labels: [map()]}
  def details(%Prompt{id: id}) do
    latest =
      Repo.one(from(v in PromptVersion, where: v.prompt_id == ^id, select: max(v.number))) || 0

    labels =
      Repo.all(
        from(l in PromptLabel,
          join: v in PromptVersion,
          on: v.id == l.version_id,
          where: l.prompt_id == ^id,
          order_by: [asc: l.env_id, asc: l.label],
          select: %{
            env_id: l.env_id,
            label: l.label,
            version_id: l.version_id,
            version: v.number,
            previous_version_id: l.previous_version_id,
            updated_at: l.updated_at
          }
        )
      )

    %{latest: latest, labels: labels}
  end

  @doc "Creates a prompt; with `template` in `attrs` also its version 1. Returns `{prompt, version_or_nil, warnings}`."
  @spec create(String.t(), map(), String.t()) ::
          {:ok, {Prompt.t(), PromptVersion.t() | nil, [String.t()]}} | {:error, Error.t()}
  def create(project_id, attrs, created_by) do
    tx(fn ->
      type = attrs[:type] || "managed"

      with :ok <- slug_ok(attrs[:slug]),
           :ok <- type_ok(type),
           :ok <- description_ok(attrs[:description]),
           :ok <- free(project_id, attrs.slug) do
        now = DateTime.utc_now()

        p =
          Repo.insert!(%Prompt{
            project_id: project_id,
            slug: attrs.slug,
            description: attrs[:description],
            type: type,
            inserted_at: now,
            updated_at: now
          })

        first_version(p, attrs, created_by)
      end
    end)
  end

  defp first_version(p, attrs, created_by) do
    if attrs[:template] not in [nil, false] or attrs[:content] != nil do
      with {:ok, {v, warnings}} <- insert_version(p, attrs, created_by),
           do: {:ok, {p, v, warnings}}
    else
      {:ok, {p, nil, []}}
    end
  end

  defp type_ok(t) when t in @types, do: :ok
  defp type_ok(_), do: {:error, Error.new(:invalid_input, "type is managed or basic")}

  @doc """
  Updates the description and, with `type`, converts the prompt: the latest version is copied as version N+1 of the
  new type (to basic: its system and developer messages joined; to managed: the text as one system message on
  `model`, which is then required). Returns `{new, old, warnings}`; labels keep pointing at their versions.
  """
  @spec update(String.t(), String.t(), map(), String.t() | nil) ::
          {:ok, {Prompt.t(), Prompt.t(), [String.t()]}} | {:error, Error.t()}
  def update(project_id, ref, attrs, created_by \\ nil) do
    tx(fn ->
      with {:ok, old} <- fetch(project_id, ref),
           :ok <- description_ok(attrs[:description]),
           :ok <- type_ok(attrs[:type] || old.type),
           p = old |> Ecto.Changeset.change(changes(old, attrs)) |> Repo.update!(),
           {:ok, warnings} <- convert(old, p, attrs, created_by || "system"),
           do: {:ok, {p, old, warnings}}
    end)
  end

  defp changes(old, attrs) do
    [updated_at: DateTime.utc_now(), type: attrs[:type] || old.type] ++
      if Map.has_key?(attrs, :description), do: [description: attrs.description], else: []
  end

  defp convert(%Prompt{type: t}, %Prompt{type: t}, _attrs, _by), do: {:ok, []}

  defp convert(_old, p, attrs, by) do
    # the snapshot of each env with a label on this prompt carries the labelled version's prompt type
    from(l in PromptLabel, where: l.prompt_id == ^p.id, distinct: true, select: l.env_id)
    |> Repo.all()
    |> Enum.each(&changed/1)

    case version(p, nil) do
      {:ok, latest} -> convert_version(p, latest, attrs, by)
      {:error, _} -> {:ok, []}
    end
  end

  defp convert_version(%Prompt{type: "basic"} = p, latest, _attrs, by) do
    dropped =
      [
        latest.model && "model",
        latest.params not in [nil, %{}] && "params",
        latest.variables_schema not in [nil, %{}] && "variables schema",
        Enum.any?(latest.template, &(&1["role"] not in ["system", "developer"])) &&
          "non-system messages"
      ]
      |> Enum.filter(&is_binary/1)

    with {:ok, {v, _}} <- insert_version(p, %{content: text(latest)}, by) do
      {:ok,
       [
         "version #{v.number} is a basic copy of version #{latest.number}" <>
           if(dropped == [], do: "", else: " without its #{Enum.join(dropped, ", ")}")
       ] ++ label_warning(p, v)}
    end
  end

  defp convert_version(p, latest, attrs, by) do
    with {:ok, {v, _}} <-
           insert_version(
             p,
             %{
               template: [%{"role" => "system", "content" => text(latest)}],
               model: attrs[:model]
             },
             by
           ),
         do:
           {:ok,
            ["version #{v.number} is a managed copy of version #{latest.number}"] ++
              label_warning(p, v)}
  end

  defp label_warning(p, v) do
    if Repo.exists?(from(l in PromptLabel, where: l.prompt_id == ^p.id)),
      do: [
        "labels still point at the #{if p.type == "basic", do: "managed", else: "basic"} versions; " <>
          "move them to version #{v.number}"
      ],
      else: []
  end

  @doc """
  The text a basic prompt's version expands to: its content, or for a managed version its system and developer
  messages joined by a blank line (every message when it has none).
  """
  @spec text(PromptVersion.t()) :: String.t()
  def text(%PromptVersion{model: nil, template: [%{"content" => c}]}), do: c

  def text(%PromptVersion{template: t}) do
    sys = Enum.filter(t, &(&1["role"] in ["system", "developer"]))
    Enum.map_join(if(sys == [], do: t, else: sys), "\n\n", & &1["content"])
  end

  @doc "Whether `v` is a basic version (no model: one system message of text)."
  @spec basic_version?(PromptVersion.t()) :: boolean()
  def basic_version?(%PromptVersion{model: nil}), do: true
  def basic_version?(_), do: false

  @doc "Soft-deletes a prompt and drops its labels (its slug becomes free)."
  @spec delete(String.t(), String.t()) :: {:ok, Prompt.t()} | {:error, Error.t()}
  def delete(project_id, ref) do
    tx(fn ->
      with {:ok, p} <- fetch(project_id, ref), do: {:ok, soft_delete(p)}
    end)
  end

  defp soft_delete(p) do
    Repo.delete_all(from(l in PromptLabel, where: l.prompt_id == ^p.id))
    p = p |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update!()
    Repo.after_commit(fn -> Snapshot.flush(:all, nil) end)
    p
  end

  defp free(project_id, slug) do
    if Repo.exists?(
         from(p in Prompt,
           where: p.project_id == ^project_id and p.slug == ^slug and is_nil(p.deleted_at)
         )
       ),
       do: {:error, Error.new(:conflict, "a prompt #{slug} already exists in this project")},
       else: :ok
  end

  defp slug_ok(s) when is_binary(s) do
    if Regex.match?(@slug, s),
      do: :ok,
      else: {:error, Error.new(:invalid_input, "slug is 1 to 64 of a-z 0-9 _ -")}
  end

  defp slug_ok(_), do: {:error, Error.new(:invalid_input, "slug is required")}

  defp description_ok(nil), do: :ok
  defp description_ok(d) when is_binary(d) and byte_size(d) <= 2000, do: :ok

  defp description_ok(_),
    do: {:error, Error.new(:invalid_input, "description is at most 2000 bytes")}

  # --- versions ---------------------------------------------------------------------------------------------------

  @doc "Adds an immutable version (next number). Returns `{version, warnings}`."
  @spec create_version(String.t(), String.t(), map(), String.t()) ::
          {:ok, {PromptVersion.t(), [String.t()]}} | {:error, Error.t()}
  def create_version(project_id, ref, attrs, created_by) do
    tx(fn ->
      with {:ok, p} <- fetch(project_id, ref), do: insert_version(p, attrs, created_by)
    end)
  end

  defp insert_version(%Prompt{type: "basic"} = p, attrs, created_by) do
    with :ok <- basic_attrs_ok(attrs),
         :ok <- content_ok(attrs[:content]) do
      v =
        put_version(p, created_by, %{
          template: [%{"role" => "system", "content" => attrs.content}],
          variables_schema: %{},
          model: nil,
          params: %{},
          cache_breakpoints: []
        })

      {:ok, {v, []}}
    end
  end

  defp insert_version(p, attrs, created_by) do
    template = attrs[:template]
    schema = attrs[:variables_schema] || %{}
    bps = attrs[:cache_breakpoints] || []
    params = attrs[:params] || %{}

    with :ok <- template_ok(template),
         :ok <- schema_ok(schema),
         :ok <- breakpoints_ok(bps, length(template)),
         :ok <- params_ok(params),
         :ok <- model_ok(attrs[:model]),
         :ok <- no_content(attrs) do
      v =
        put_version(p, created_by, %{
          template: Enum.map(template, &Map.take(&1, ["role", "content"])),
          variables_schema: schema,
          model: attrs.model,
          params: params,
          cache_breakpoints: Enum.sort(Enum.uniq(bps))
        })

      {:ok, {v, warnings(v)}}
    end
  end

  defp put_version(p, created_by, fields) do
    n =
      (Repo.one(from(v in PromptVersion, where: v.prompt_id == ^p.id, select: max(v.number))) ||
         0) + 1

    v =
      Repo.insert!(
        struct!(
          PromptVersion,
          Map.merge(fields, %{
            prompt_id: p.id,
            number: n,
            created_by: created_by,
            inserted_at: DateTime.utc_now()
          })
        )
      )

    Repo.update_all(from(x in Prompt, where: x.id == ^p.id),
      set: [updated_at: DateTime.utc_now()]
    )

    v
  end

  defp basic_attrs_ok(attrs) do
    case Enum.find([:template, :model, :variables_schema, :params, :cache_breakpoints], fn k ->
           attrs[k] not in [nil, [], %{}]
         end) do
      nil ->
        :ok

      k ->
        {:error, Error.new(:invalid_input, "a basic prompt takes content, not #{k}")}
    end
  end

  defp no_content(%{content: c}) when is_binary(c),
    do:
      {:error, Error.new(:invalid_input, "a managed prompt takes template messages, not content")}

  defp no_content(_), do: :ok

  defp content_ok(c) when is_binary(c) and byte_size(c) in 1..@max_content, do: :ok

  defp content_ok(_),
    do: {:error, Error.new(:invalid_input, "content is the prompt text (1 byte to 100 KB)")}

  @doc "Editor warnings for a version: variables inside the cached prefix, variables the schema does not declare."
  @spec warnings(PromptVersion.t()) :: [String.t()]
  def warnings(v) do
    last_bp = Enum.max(v.cache_breakpoints, fn -> -1 end)

    props =
      if is_map(v.variables_schema["properties"]), do: v.variables_schema["properties"], else: nil

    v.template
    |> Enum.with_index()
    |> Enum.flat_map(fn {m, i} ->
      for name <- vars(m["content"]), do: warning(name, i, last_bp, props)
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp warning(name, i, last_bp, props) do
    cond do
      i <= last_bp ->
        "variable #{name} is inside the cached prefix (message #{i}); put it after the last breakpoint"

      props != nil and not Map.has_key?(props, hd(String.split(name, "."))) ->
        "variable #{name} is not declared in variables_schema"

      true ->
        nil
    end
  end

  defp vars(content), do: for([_, name] <- Regex.scan(@var, content), uniq: true, do: name)

  defp template_ok(t) when is_list(t) and length(t) in 1..@max_messages do
    if Enum.all?(t, fn
         %{"role" => r, "content" => c} when r in @roles and is_binary(c) ->
           byte_size(c) <= @max_content

         _ ->
           false
       end),
       do: :ok,
       else:
         {:error,
          Error.new(
            :invalid_input,
            "template messages are {role: system|developer|user|assistant, content: text ≤ 100 KB}"
          )}
  end

  defp template_ok(_),
    do:
      {:error, Error.new(:invalid_input, "template is a list of 1 to #{@max_messages} messages")}

  defp schema_ok(s) when is_map(s) do
    case Schema.check(s) do
      :ok ->
        :ok

      {:error, {path, msg}} ->
        {:error, Error.new(:invalid_input, "variables_schema#{path} #{msg}")}
    end
  end

  defp schema_ok(_),
    do: {:error, Error.new(:invalid_input, "variables_schema is a JSON Schema object")}

  defp breakpoints_ok(bps, n) when is_list(bps) and length(bps) <= 4 do
    if Enum.all?(bps, &(is_integer(&1) and &1 >= 0 and &1 < n)),
      do: :ok,
      else: {:error, Error.new(:invalid_input, "cache_breakpoints are template message indexes")}
  end

  defp breakpoints_ok(_, _),
    do: {:error, Error.new(:invalid_input, "cache_breakpoints is a list of at most 4 indexes")}

  defp params_ok(p) when is_map(p) and map_size(p) <= 32 do
    case Map.keys(p) -- (Map.keys(p) -- @reserved) do
      [] -> :ok
      [k | _] -> {:error, Error.new(:invalid_input, "params cannot set #{k}")}
    end
  end

  defp params_ok(_),
    do: {:error, Error.new(:invalid_input, "params is an object of at most 32 keys")}

  defp model_ok(m) when is_binary(m) and byte_size(m) in 1..512, do: :ok

  defp model_ok(_),
    do:
      {:error,
       Error.new(:invalid_input, "model is an alias slug or <provider>/<model> (1 to 512 bytes)")}

  @doc "A page of a prompt's versions, newest first."
  @spec list_versions(String.t(), String.t(), keyword()) ::
          {:ok, {[PromptVersion.t()], String.t() | nil}} | {:error, Error.t()}
  def list_versions(project_id, ref, opts) do
    with {:ok, p} <- fetch(project_id, ref) do
      from(v in PromptVersion, where: v.prompt_id == ^p.id)
      |> Repo.Page.query([desc: :number], opts[:limit], opts[:after])
    end
  end

  @doc "One version of a prompt: by number, by `pmv_` id, or (nil) the latest."
  @spec version(Prompt.t(), integer() | String.t() | nil) ::
          {:ok, PromptVersion.t()} | {:error, Error.t()}
  def version(%Prompt{id: id}, ref) do
    q = from(v in PromptVersion, where: v.prompt_id == ^id)

    q =
      case ref do
        nil -> q |> order_by(desc: :number) |> limit(1)
        n when is_integer(n) -> where(q, [v], v.number == ^n)
        s when is_binary(s) -> where(q, [v], v.id == ^s)
      end

    case if(match?({:ok, _}, valid_ref(ref)), do: Repo.one(q)) do
      nil -> {:error, Error.new(:not_found, "no such version of this prompt")}
      v -> {:ok, v}
    end
  end

  defp valid_ref(s) when is_binary(s), do: Ket.ID.decode(s, "pmv")
  defp valid_ref(_), do: {:ok, nil}

  # --- labels -----------------------------------------------------------------------------------------------------

  @doc """
  Points `label` of the prompt in `env_id` at a version (number or id). Returns `{label_row, previous_version_id}`.
  """
  @spec set_label(String.t(), String.t(), String.t(), String.t(), integer() | String.t()) ::
          {:ok, {PromptLabel.t(), String.t() | nil}} | {:error, Error.t()}
  def set_label(env_id, project_id, ref, label, version_ref) do
    tx(fn ->
      with :ok <- label_ok(label),
           {:ok, p} <- fetch(project_id, ref),
           {:ok, v} <- version(p, version_ref) do
        prev = Repo.get_by(PromptLabel, prompt_id: p.id, env_id: env_id, label: label)

        {:ok,
         {put_label(p.id, env_id, label, v.id, prev && prev.version_id), prev && prev.version_id}}
      end
    end)
  end

  @doc "Moves `label` back to the version it pointed at before the last move."
  @spec rollback_label(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, {PromptLabel.t(), String.t()}} | {:error, Error.t()}
  def rollback_label(env_id, project_id, ref, label) do
    tx(fn ->
      with {:ok, p} <- fetch(project_id, ref),
           {:ok, l} <- label_row(p, env_id, label),
           do: rollback(l, label)
    end)
  end

  defp rollback(%PromptLabel{previous_version_id: prev} = l, label) when is_binary(prev),
    do: {:ok, {put_label(l.prompt_id, l.env_id, label, prev, l.version_id), l.version_id}}

  defp rollback(%PromptLabel{}, label),
    do: {:error, Error.new(:invalid_input, "label #{label} has no previous version")}

  @doc "Removes a label from the environment. Returns the removed row."
  @spec delete_label(String.t(), String.t(), String.t(), String.t()) ::
          {:ok, PromptLabel.t()} | {:error, Error.t()}
  def delete_label(env_id, project_id, ref, label) do
    tx(fn ->
      with {:ok, p} <- fetch(project_id, ref),
           {:ok, l} <- label_row(p, env_id, label) do
        Repo.delete!(l)
        changed(env_id)
        {:ok, l}
      end
    end)
  end

  defp label_row(p, env_id, label) do
    case Repo.get_by(PromptLabel, prompt_id: p.id, env_id: env_id, label: label) do
      nil -> {:error, Error.new(:not_found, "label #{label} is not set in this environment")}
      l -> {:ok, l}
    end
  end

  defp put_label(prompt_id, env_id, label, version_id, previous) do
    row = %PromptLabel{
      prompt_id: prompt_id,
      env_id: env_id,
      label: label,
      version_id: version_id,
      previous_version_id: previous,
      updated_at: DateTime.utc_now()
    }

    Repo.insert!(row,
      on_conflict: {:replace, [:version_id, :previous_version_id, :updated_at]},
      conflict_target: [:prompt_id, :env_id, :label]
    )

    changed(env_id)
    row
  end

  defp label_ok(l) when is_binary(l) do
    if Regex.match?(@label, l),
      do: :ok,
      else: {:error, Error.new(:invalid_input, "label is 1 to 64 of a-z 0-9 _ . -")}
  end

  defp label_ok(_), do: {:error, Error.new(:invalid_input, "label is required")}

  defp tx(fun), do: if(Repo.in_transaction?(), do: fun.(), else: Repo.transact_write(fun))
  defp changed(env_id), do: Repo.after_commit(fn -> Snapshot.flush(env_id, nil) end)

  @doc "The labelled versions of `env_id` for the snapshot: `%{{slug, label} => PromptVersion}`."
  @spec load(String.t()) :: %{{String.t(), String.t()} => PromptVersion.t()}
  def load(env_id) do
    from(l in PromptLabel,
      join: v in PromptVersion,
      on: v.id == l.version_id,
      join: p in Prompt,
      on: p.id == l.prompt_id,
      where: l.env_id == ^env_id and is_nil(p.deleted_at),
      select: {{p.slug, l.label}, v, p.type}
    )
    |> Repo.all()
    |> Map.new(fn {k, v, type} -> {k, %{v | prompt_type: type}} end)
  end

  @doc """
  Version `number` of the project's prompt `ref` (id or slug) with `prompt_type` set, for a `%{ket:prompts:<ref>@<n>}`
  placeholder: versions are immutable, so a hit is cached per node for 60 s (a deleted prompt may expand that long).
  """
  @spec pinned_version(String.t(), String.t(), pos_integer()) ::
          {:ok, PromptVersion.t()} | {:error, Error.t()}
  def pinned_version(project_id, ref, number) do
    key = {:pinned_prompt, project_id, ref, number}

    case Cachex.get(PromptCache.cache(), key) do
      {:ok, %PromptVersion{} = v} ->
        {:ok, v}

      {:ok, %Error{} = e} ->
        {:error, e}

      _ ->
        with {:ok, p} <- fetch(project_id, ref),
             {:ok, v} <- version(p, number) do
          v = %{v | prompt_type: p.type}
          Cachex.put(PromptCache.cache(), key, v, expire: 60_000)
          {:ok, v}
        else
          # misses are cached briefly too, so `@1..@n` probes are not a database read each
          {:error, e} ->
            Cachex.put(PromptCache.cache(), key, e, expire: 5_000)
            {:error, e}
        end
    end
  end

  # --- rendering --------------------------------------------------------------------------------------------------

  @doc """
  The version's messages with `variables` filled in (`[%{"role", "content"}]`), after validating them against
  `variables_schema` (defaults applied).
  """
  @spec messages(PromptVersion.t(), map()) :: {:ok, [map()]} | {:error, Error.t()}
  def messages(%PromptVersion{model: nil} = v, _variables), do: {:ok, v.template}

  def messages(v, variables) do
    with {:ok, vars} <- variables(v.variables_schema, variables || %{}),
         {:ok, ms} <- Enum.reduce_while(v.template, {:ok, []}, &fill_message(&1, &2, vars)),
         do: {:ok, Enum.reverse(ms)}
  end

  defp fill_message(m, {:ok, acc}, vars) do
    case fill(m["content"], vars) do
      {:ok, c} -> {:cont, {:ok, [%{"role" => m["role"], "content" => c} | acc]}}
      e -> {:halt, e}
    end
  end

  defp variables(schema, vars) when is_map(vars) do
    vars = nulls(vars)

    defaults =
      for {k, %{"default" => d}} <- schema["properties"] || %{},
          not Map.has_key?(vars, k),
          into: %{},
          do: {k, d}

    vars = Map.merge(defaults, vars)

    case Schema.validate(schema, vars) do
      :ok ->
        {:ok, vars}

      {:error, {path, msg}} ->
        {:error, Error.new(:invalid_input, "ket_prompt_variables#{path} #{msg}")}
    end
  end

  defp variables(_schema, _vars),
    do: {:error, Error.new(:invalid_input, "ket_prompt_variables is an object")}

  defp fill(content, vars) do
    missing = for name <- vars(content), value(vars, name) == :missing, do: name

    case missing do
      [] ->
        {:ok,
         Regex.replace(@var, content, fn _, name ->
           case value(vars, name) do
             s when is_binary(s) -> s
             other -> other |> to_json() |> :json.encode() |> IO.iodata_to_binary()
           end
         end)}

      names ->
        {:error,
         Error.new(:invalid_input, "missing prompt variables: #{Enum.join(names, ", ")}", %{
           missing: names
         })}
    end
  end

  defp value(vars, name) do
    Enum.reduce_while(String.split(name, "."), vars, fn k, acc ->
      case acc do
        %{^k => v} -> {:cont, v}
        _ -> {:halt, :missing}
      end
    end)
  end

  # request JSON decodes null as :null, Ket.Flags.Schema and Ops use nil
  defp nulls(:null), do: nil
  defp nulls(l) when is_list(l), do: Enum.map(l, &nulls/1)
  defp nulls(%{} = m), do: Map.new(m, fn {k, v} -> {k, nulls(v)} end)
  defp nulls(v), do: v

  defp to_json(nil), do: :null
  defp to_json(l) when is_list(l), do: Enum.map(l, &to_json/1)
  defp to_json(%{} = m), do: Map.new(m, fn {k, v} -> {k, to_json(v)} end)
  defp to_json(v), do: v

  @doc """
  The request body of `format` (`:oa_chat | :oa_resp | :an_msg | :gm_gen`) for a prompt version: the rendered
  template, then the client's extra turns (`messages` / `input` / `contents` of `request`), the version's `params`
  under the client's other fields, `model` set to the version's. `api_type` decides how breakpoints are marked.
  """
  @spec render(PromptVersion.t(), atom(), map(), atom() | nil) ::
          {:ok, map()} | {:error, Error.t()}
  def render(v, format, request, api_type) do
    with {:ok, msgs} <- messages(v, request["ket_prompt_variables"]),
         :ok <- extra_ok(format, request) do
      rest = Map.drop(request, ["ket_prompt_variables", "model"])
      body = build(format, msgs, MapSet.new(v.cache_breakpoints), v.params || %{}, rest, api_type)
      {:ok, Map.put(body, "model", v.model)}
    end
  end

  defp extra_ok(format, request) do
    key = %{oa_chat: "messages", an_msg: "messages", gm_gen: "contents", oa_resp: "input"}[format]

    case request[key] do
      nil -> :ok
      l when is_list(l) -> :ok
      s when is_binary(s) and format == :oa_resp -> :ok
      _ -> {:error, Error.new(:invalid_input, "#{key} (extra turns after the prompt) is a list")}
    end
  end

  @doc "Messages (`[%{role, content}]`, no breakpoints) as a request body of `format`, `params` merged under `rest`."
  @spec to_format(atom(), [map()], map(), map()) :: map()
  def to_format(format, msgs, params, rest),
    do: build(format, msgs, MapSet.new(), params, rest, nil)

  defp build(:oa_chat, msgs, bps, params, rest, api_type) do
    marked =
      msgs
      |> Enum.with_index()
      |> Enum.map(fn {m, i} ->
        if api_type == :openrouter and MapSet.member?(bps, i),
          do: %{m | "content" => [text_block(m["content"], true)]},
          else: m
      end)

    params
    |> Map.merge(rest)
    |> Map.put("messages", marked ++ (rest["messages"] || []))
  end

  defp build(:oa_resp, msgs, _bps, params, rest, _api_type) do
    extra =
      case rest["input"] do
        s when is_binary(s) -> [%{"role" => "user", "content" => s}]
        l when is_list(l) -> l
        nil -> []
      end

    params
    |> rename(%{"max_tokens" => "max_output_tokens"})
    |> Map.drop(["stop"])
    |> Map.merge(rest)
    |> Map.put("input", msgs ++ extra)
  end

  defp build(:an_msg, msgs, bps, params, rest, _api_type) do
    indexed = Enum.with_index(msgs)
    {sys, turns} = Enum.split_with(indexed, fn {m, _} -> m["role"] in ["system", "developer"] end)

    system =
      Enum.map(sys, fn {m, i} -> text_block(m["content"], MapSet.member?(bps, i)) end) ++
        case rest["system"] do
          s when is_binary(s) -> [text_block(s, false)]
          l when is_list(l) -> l
          _ -> []
        end

    messages =
      Enum.map(turns, fn {m, i} ->
        content =
          if MapSet.member?(bps, i), do: [text_block(m["content"], true)], else: m["content"]

        %{"role" => m["role"], "content" => content}
      end) ++ (rest["messages"] || [])

    body =
      params
      |> rename(%{"stop" => "stop_sequences"})
      |> Map.merge(rest)
      |> Map.put("messages", messages)
      |> Map.put_new("max_tokens", @an_default_max_tokens)

    if system == [], do: Map.delete(body, "system"), else: Map.put(body, "system", system)
  end

  defp build(:gm_gen, msgs, _bps, params, rest, _api_type) do
    {sys, turns} = Enum.split_with(msgs, &(&1["role"] in ["system", "developer"]))

    contents =
      Enum.map(turns, fn m ->
        %{
          "role" => if(m["role"] == "assistant", do: "model", else: "user"),
          "parts" => [%{"text" => m["content"]}]
        }
      end) ++ (rest["contents"] || [])

    gen =
      params
      |> rename(%{
        "max_tokens" => "maxOutputTokens",
        "top_p" => "topP",
        "top_k" => "topK",
        "stop" => "stopSequences"
      })
      |> Map.merge(if(is_map(rest["generationConfig"]), do: rest["generationConfig"], else: %{}))

    body =
      rest
      |> Map.put("contents", contents)
      |> then(&if(gen == %{}, do: &1, else: Map.put(&1, "generationConfig", gen)))

    case sys do
      [] ->
        body

      _ ->
        Map.put_new(body, "systemInstruction", %{
          "parts" => Enum.map(sys, &%{"text" => &1["content"]})
        })
    end
  end

  defp text_block(text, true),
    do: %{"type" => "text", "text" => text, "cache_control" => %{"type" => "ephemeral"}}

  defp text_block(text, false), do: %{"type" => "text", "text" => text}

  defp rename(params, names),
    do:
      Map.new(params, fn {k, v} ->
        stop = if k == "stop" and is_binary(v), do: [v], else: v
        {Map.get(names, k, k), if(k == "stop", do: stop, else: v)}
      end)
end
