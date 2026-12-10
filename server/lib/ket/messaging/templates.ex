defmodule Ket.Messaging.Templates do
  @moduledoc """
  Message templates (05 §11.5, R-28, roadmap #211): `message_templates` (`tpl_`, project level) with immutable
  versions, two sources and one renderer.

    * `stored`: each save with `content` is a new `Ket.Messaging.TemplateVersion` (checked by
      `Ket.Messaging.Templates.Compile`; MJML compiled once here) and becomes `current_version`.
    * `repo`: `repo_paths` name files in the project's git repository; each env sends what its deployed commit
      (`refs/ket/deployed/<env>`) holds, one version per distinct blob set (`Ket.Messaging.Templates.RepoSource`),
      so a deploy pins the content per env and a push with an invalid template is refused.

  `render/3` builds the §11.5.2 namespace (`Ket.Messaging.Templates.Context`), picks the locale (`locale`, the
  user's `$locale`, else the default; a language tag also matches its base language), renders every part with its
  escaping (`Ket.Messaging.Templates.Liquid`), sanitizes and rewrites links (`Ket.Messaging.Links`) and adds the
  RFC 8058 `List-Unsubscribe` headers to marketing email. Parsed templates are cached per node by
  `(template, version, locale, part)` (`child_specs/0`). Unknown variables are errors in previews and test sends
  (`strict: true`) and render empty in production (`:telemetry` `[:ket, :messaging, :template, :unknown_vars]`).
  """
  import Ecto.Query, only: [from: 2, lock: 2]

  alias Ket.{Error, Repo}
  alias Ket.Feedback.Imports
  alias Ket.Flags.Schema, as: FlagSchema

  alias Ket.Messaging.{
    Channels,
    Connections,
    Links,
    Subscriptions,
    Template,
    TemplateVersion,
    Topic
  }

  alias Ket.Messaging.Templates.{Compile, Context, Liquid, MJML, ReactEmail, RepoSource}

  @cache :ket_message_templates
  @cache_entries 10_000
  @max_versions_page 100

  @doc "Per-node children: the parsed-template cache."
  def child_specs do
    import Cachex.Spec, only: [hook: 1]

    [
      Supervisor.child_spec(
        {Cachex,
         [@cache, [hooks: [hook(module: Cachex.Limit.Scheduled, args: {@cache_entries, [], []})]]]},
        id: @cache
      )
    ]
  end

  # --- CRUD ----------------------------------------------------------------------------------------------------------

  @doc """
  Creates a template of the target's project. `attrs`: `key`, `name`, `channel`, `category`, `topic` (a topic key,
  marketing), `source` (`stored` default, `repo`), `repo_paths` (repo), `vars_schema`, `content` (stored: the
  first version). `by`: the actor id recorded on the version.
  """
  @spec create(map(), String.t(), map()) ::
          {:ok, Template.t()} | {:error, Error.t() | Ecto.Changeset.t()}
  def create(target, by, attrs) do
    pid = target.project_id
    source = attrs[:source] || "stored"

    with {:ok, attrs} <- topic_attr(pid, attrs),
         :ok <- Compile.check_schema(attrs[:vars_schema] || %{}),
         :ok <- source_attrs(source, attrs),
         {:ok, t} <-
           %Template{project_id: pid}
           |> Template.changeset(Map.put(attrs, :source, source))
           |> Repo.insert() do
      case {source, attrs[:content]} do
        {"stored", %{} = content} -> save_version(t, content, by)
        _ -> {:ok, t}
      end
    end
  end

  @doc """
  Changes a template: `name`, `category`, `topic`, `vars_schema`, `repo_paths` (repo); `content` (stored) saves a
  new version. The key, channel and source are fixed.
  """
  @spec update(map(), String.t(), String.t(), map()) :: {:ok, Template.t()} | {:error, term()}
  def update(target, by, key, attrs) do
    with {:ok, t} <- get(target.project_id, key),
         {:ok, attrs} <- topic_attr(t.project_id, attrs),
         :ok <-
           if(Map.has_key?(attrs, :vars_schema),
             do: Compile.check_schema(attrs.vars_schema),
             else: :ok
           ),
         :ok <- update_source(t, attrs),
         {:ok, t} <- t |> Template.changeset(Map.drop(attrs, [:content])) |> Repo.update() do
      case attrs[:content] do
        %{} = content -> save_version(t, content, by)
        nil -> revalidate(t)
      end
    end
  end

  # a metadata change (category, vars_schema) must still hold for the current stored content
  defp revalidate(%Template{source: "stored", current_version: v} = t) when v > 0 do
    with {:ok, tv} <- version(t, v),
         {:ok, _} <- Compile.compile(t, tv.content),
         do: {:ok, t}
  end

  defp revalidate(t), do: {:ok, t}

  defp update_source(%Template{source: "stored"}, %{repo_paths: p}) when p != nil,
    do: invalid("repo_paths", "a stored template has no repo_paths")

  defp update_source(%Template{source: "repo"}, %{content: c}) when c != nil,
    do:
      invalid(
        "content",
        "a repo template's content lives in the repository; push the files instead"
      )

  defp update_source(%Template{source: "repo"}, %{repo_paths: p}) when p != nil,
    do: RepoSource.check_paths(p)

  defp update_source(_t, _attrs), do: :ok

  defp source_attrs("stored", %{repo_paths: p}) when p != nil,
    do: invalid("repo_paths", "only repo templates have repo_paths")

  defp source_attrs("repo", %{content: c}) when c != nil,
    do: invalid("content", "a repo template's content lives in the repository")

  defp source_attrs("repo", attrs), do: RepoSource.check_paths(attrs[:repo_paths])
  defp source_attrs("stored", _attrs), do: :ok
  defp source_attrs(_s, _attrs), do: invalid("source", "stored or repo")

  defp topic_attr(pid, %{topic: key} = attrs) when is_binary(key) do
    with {:ok, topic} <- Subscriptions.get_topic(pid, key),
         do: {:ok, attrs |> Map.delete(:topic) |> Map.put(:topic_id, topic.id)}
  end

  defp topic_attr(_pid, %{topic: nil} = attrs) when is_map_key(attrs, :topic),
    do: {:ok, attrs |> Map.delete(:topic) |> Map.put(:topic_id, nil)}

  defp topic_attr(_pid, attrs), do: {:ok, attrs}

  @doc "Saves `content` as the template's next stored version (compiled first) and makes it current."
  @spec save_version(Template.t(), map(), String.t()) :: {:ok, Template.t()} | {:error, Error.t()}
  def save_version(%Template{} = t, content, by) do
    with {:ok, compiled} <- Compile.compile(t, content) do
      Repo.transact_write(fn ->
        t = lock_template(t)
        n = next_version(t.id)

        content =
          content |> Map.take(~w(default_locale locales)) |> Map.put("vars_schema", t.vars_schema)

        insert_version!(t.id, n, content, compiled, nil, by)
        t |> Ecto.Changeset.change(current_version: n) |> Repo.update()
      end)
    end
  end

  @doc false
  # the template row, locked on Postgres (SQLite's write transaction is already exclusive)
  def lock_template(%Template{id: id}) do
    q = from(x in Template, where: x.id == ^id)
    Repo.one!(if Repo.dialect() == :postgres, do: lock(q, "FOR UPDATE"), else: q)
  end

  @doc false
  def next_version(template_id),
    do:
      (Repo.one(
         from(v in TemplateVersion, where: v.template_id == ^template_id, select: max(v.version))
       ) || 0) + 1

  @doc false
  def insert_version!(template_id, n, content, compiled, digest, by) do
    Repo.insert!(%TemplateVersion{
      template_id: template_id,
      version: n,
      content: content,
      compiled: compiled,
      digest: digest,
      created_by: by,
      inserted_at: DateTime.utc_now()
    })
  end

  @doc "A live template of the project by key or `tpl_` id."
  @spec get(String.t(), String.t()) :: {:ok, Template.t()} | {:error, Error.t()}
  def get(project_id, "tpl_" <> _ = id) do
    with {:ok, uuid} <- Ecto.Type.cast(Template.__schema__(:type, :id), id),
         %Template{deleted_at: nil} = t <-
           Repo.one(from(t in Template, where: t.project_id == ^project_id and t.id == ^uuid)) do
      {:ok, t}
    else
      _ -> not_found(id)
    end
  rescue
    _ -> not_found(id)
  end

  def get(project_id, key) when is_binary(key) do
    case Repo.one(
           from(t in Template,
             where: t.project_id == ^project_id and t.key == ^key and is_nil(t.deleted_at)
           )
         ) do
      nil -> not_found(key)
      t -> {:ok, t}
    end
  end

  defp not_found(k), do: {:error, Error.new(:not_found, "template #{inspect(k)} not found")}

  @doc "A page of the project's live templates by key; filters `channel`, `category`, `source`."
  @spec page(String.t(), map(), keyword()) :: {:ok, Repo.Page.page()} | {:error, Error.t()}
  def page(project_id, filters, opts) do
    q =
      Enum.reduce(
        filters,
        from(t in Template, where: t.project_id == ^project_id and is_nil(t.deleted_at)),
        fn
          {_, nil}, q -> q
          {:channel, v}, q -> from(t in q, where: t.channel == ^v)
          {:category, v}, q -> from(t in q, where: t.category == ^v)
          {:source, v}, q -> from(t in q, where: t.source == ^v)
          _, q -> q
        end
      )

    Repo.Page.query(q, [asc: :key, asc: :id], opts[:limit], opts[:after])
  end

  @doc "A page of a template's versions, newest first (`after`: the last version number seen)."
  @spec versions(Template.t(), keyword()) :: {[TemplateVersion.t()], String.t() | nil}
  def versions(t, opts) do
    limit = min(opts[:limit] || 50, @max_versions_page)
    after_v = parse_after(opts[:after])

    rows =
      Repo.all(
        from(v in TemplateVersion,
          where: v.template_id == ^t.id and v.version < ^after_v,
          order_by: [desc: v.version],
          limit: ^(limit + 1)
        )
      )

    {page, rest} = Enum.split(rows, limit)
    {page, if(rest != [], do: page |> List.last() |> Map.fetch!(:version) |> Integer.to_string())}
  end

  defp parse_after(nil), do: 1_000_000_000

  defp parse_after(s) do
    case Integer.parse(to_string(s)) do
      {n, ""} -> n
      _ -> 1_000_000_000
    end
  end

  @doc "Version `n` of a template."
  @spec version(Template.t(), integer()) :: {:ok, TemplateVersion.t()} | {:error, Error.t()}
  def version(t, n) do
    case Repo.get_by(TemplateVersion, template_id: t.id, version: n) do
      nil -> {:error, Error.new(:not_found, "template #{t.key} has no version #{n}")}
      v -> {:ok, v}
    end
  end

  @doc "Archives a template (it stops sending; versions stay for the delivery log). The key is freed."
  @spec archive(map(), String.t()) :: {:ok, Template.t()} | {:error, Error.t()}
  def archive(target, key) do
    with {:ok, t} <- get(target.project_id, key) do
      now = DateTime.utc_now()
      freed = "#{t.key}~archived-#{DateTime.to_unix(now, :millisecond)}"

      t
      |> Ecto.Changeset.change(deleted_at: now, key: String.slice(freed, 0, 200))
      |> Repo.update()
    end
  end

  @doc "The topic key of a template, or nil."
  @spec topic_key(Template.t()) :: String.t() | nil
  def topic_key(%Template{topic_id: nil}), do: nil

  def topic_key(%Template{topic_id: id}),
    do: Repo.one(from(t in Topic, where: t.id == ^id, select: t.key))

  # --- capabilities --------------------------------------------------------------------------------------------------

  @doc "What the editor needs (05 §11.5, 08): MJML availability, the filters, the namespace for completion."
  @spec capabilities() :: map()
  def capabilities do
    %{
      mjml: MJML.available?(),
      filters: ~w(date money number json utm track_link notrack raw) ++ standard_filters(),
      namespace: %{
        "user" =>
          ~w(id appId anonymousId verified createdAt lastSeenAt props counts devices cohorts kv),
        "traits" => ~w(locale timezone country lifecycle initialUtm latestUtm),
        "event" => ~w(name ts props),
        "vars" => [],
        "nodes" => [],
        "journey" => ~w(key version node enrollmentId),
        "flags" => [],
        "offers" => [],
        "offer" => ~w(value kind expiresAt),
        "list" => [],
        "project" => ~w(id slug name timezone),
        "env" => ~w(id slug kind),
        "config" => [],
        "message" => ~w(channel category topic templateKey templateVersion deliveryId),
        "ket" => Context.ket_keys(),
        "locale" => [],
        "now" => [],
        "tz" => []
      },
      channels: Template.channels(),
      parts: %{
        "email" => ~w(subject preheader mjml html tsx text),
        "slack" => ~w(subject text),
        "discord" => ~w(subject text),
        "webhook" => ~w(subject json),
        "in_app" => ~w(json)
      }
    }
  end

  defp standard_filters do
    Solid.StandardFilter.__info__(:functions)
    |> Enum.map(fn {name, _} -> Atom.to_string(name) end)
    |> Enum.reject(&(&1 in ~w(apply)))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # --- resolve -------------------------------------------------------------------------------------------------------

  @doc """
  The version a send in `env` uses: a stored template's current version (or `version`), a repo template's version
  of the files at the env's deployed commit (or at `commit`, a raw sha, for previews of a branch or commit).
  """
  @spec resolve(Template.t(), map(), keyword()) ::
          {:ok, TemplateVersion.t()} | {:error, Error.t()}
  def resolve(t, env, opts \\ [])

  def resolve(%Template{source: "stored"} = t, _env, opts) do
    case opts[:version] || t.current_version do
      0 ->
        {:error,
         Error.new(:invalid_input, "template #{t.key} has no content yet", %{field: "template"})}

      n ->
        version(t, n)
    end
  end

  def resolve(%Template{source: "repo"} = t, env, opts) do
    case opts[:version] do
      n when is_integer(n) -> version(t, n)
      nil -> RepoSource.version(t, opts[:commit] || RepoSource.deployed(env))
    end
  end

  @doc """
  The live template `key_or_id` of `env`'s project and the version its sends use. `version` pins a stored
  template's version (a published journey's `send` node, 05 §11.1); repo templates always follow the env's deployed
  commit.
  """
  @spec for_send(map(), String.t(), integer() | nil) ::
          {:ok, Template.t(), TemplateVersion.t()} | {:error, Error.t()}
  def for_send(env, key_or_id, version \\ nil) do
    with {:ok, t} <- get(env.project_id, key_or_id),
         {:ok, v} <- resolve(t, env, pinned(t, version)),
         do: {:ok, t, v}
  end

  defp pinned(%Template{source: "stored"}, n) when is_integer(n), do: [version: n]
  defp pinned(_t, _n), do: []

  @doc "Checks `vars` against the template's `vars_schema` (05 §11.5: journeys, `messages.send` and scripts)."
  @spec check_vars(Template.t(), map()) :: :ok | {:error, Error.t()}
  def check_vars(%Template{vars_schema: s}, vars) do
    schema = Map.drop(s || %{}, ~w(kv event_counts))

    with false <- schema == %{},
         {:error, {path, msg}} <- FlagSchema.validate(schema, vars) do
      {:error, Error.new(:invalid_input, "vars#{path} #{msg}", %{field: "vars"})}
    else
      _ -> :ok
    end
  end

  # --- render --------------------------------------------------------------------------------------------------------

  @doc """
  Renders version `v` of template `t` for one recipient. `input`: `env_id`, `user_id`, and optionally `profile`,
  `event`, `vars`, `nodes`, `journey`, `offer`, `locale`, `delivery_id`, `topic`, `now`. `opts`: `strict` (unknown
  variables are errors), `rewrite` (default true: click URLs when `delivery_id` is set), `hook_user` (false: skip
  the shard profile read). `{:ok, message}` (`subject`, `preheader`, `html`, `text`, `data`, `headers`, `locale`,
  `unknown_vars`) or `{:error, %Ket.Error{code: :template_invalid}}`.
  """
  @spec render(Template.t(), TemplateVersion.t(), map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def render(t, v, input, opts \\ []) do
    profile_props = props(input[:profile])

    loc =
      pick_locale(
        v.compiled,
        input[:locale] || profile_props["$locale"] || profile_props["locale"]
      )

    now = input[:now] || DateTime.utc_now()
    data = context(t, v, input, loc, now, opts)
    compiled = v.compiled["locales"][loc]
    parts = Map.drop(compiled, Compile.meta_parts())

    render_opts = [
      strict: opts[:strict] == true,
      locale: loc,
      tz: data["tz"],
      now: now,
      channel: t.channel
    ]

    with {:ok, parts, data, fresh} <- per_message(t, compiled, parts, data, loc) do
      results =
        for {part, src} <- parts,
            do:
              {part,
               render_part(
                 cache_key(v, loc, part, fresh),
                 src,
                 t.channel,
                 part,
                 data,
                 render_opts
               )}

      case part_errors(results, loc) do
        [] -> {:ok, rendered(t, data, results, input, opts) |> Map.put("locale", loc)}
        errors -> {:error, Compile.invalid(errors)}
      end
    end
  end

  defp part_errors(results, loc),
    do: for({part, {:error, es}} <- results, e <- es, do: %{locale: loc, part: part, message: e})

  # per-recipient sources (a per-message React render) are not cached
  defp cache_key(v, loc, part, fresh) do
    if part in fresh, do: {nil, nil, nil, nil}, else: {v.template_id, v.version, loc, part}
  end

  # a `per_message` React email (19 §10): the component runs for this recipient; its HTML (and text, when the
  # template has no own text part) replace the static parts
  defp per_message(
         t,
         %{"render" => "per_message", "bundle" => %{"file" => f} = b},
         parts,
         data,
         loc
       ) do
    case ReactEmail.render_message(t.project_id, f, data) do
      {:ok, out, segments} ->
        fresh = if b["text"], do: ["html", "text"], else: ["html"]

        {:ok, Map.merge(parts, Map.take(out, fresh)),
         Map.put(data, ReactEmail.segment_root(), segments), fresh}

      {:error, %Error{code: :unavailable}} = e ->
        e

      {:error, e} ->
        {:error,
         Compile.invalid([
           %{locale: loc, part: "tsx", message: "the React render failed: " <> e.message}
         ])}
    end
  end

  defp per_message(_t, _compiled, parts, data, _loc), do: {:ok, parts, data, []}

  defp context(t, v, input, loc, now, opts) do
    input
    |> Map.merge(%{
      now: now,
      locale: loc,
      flags: v.compiled["flags"] || [],
      vars_schema: t.vars_schema,
      message: %{
        "channel" => t.channel,
        "category" => t.category,
        "topic" => input[:topic],
        "templateKey" => t.key,
        "templateVersion" => v.version,
        "deliveryId" => input[:delivery_id]
      }
    })
    |> Context.build(hook_user: Keyword.get(opts, :hook_user, true))
    |> survey_links(t, v, input)
  end

  # `{{ survey_link.<survey key> }}` (14 §10.4): the recipient's links to the project's form-linked surveys, built
  # only for templates that use them
  defp survey_links(data, t, v, input) do
    who = respondent(data["user"] || %{})
    used? = String.contains?(Jason.encode!(v.compiled["locales"] || %{}), "survey_link")

    if who && input[:env_id] && used?,
      do: Map.put(data, "survey_link", Imports.links(input[:env_id], t.project_id, who)),
      else: data
  end

  defp respondent(%{"appId" => a}) when is_binary(a) and a != "", do: {"u", a}
  defp respondent(%{"anonymousId" => a}) when is_binary(a) and a != "", do: {"a", a}
  defp respondent(_user), do: nil

  defp rendered(t, data, results, input, opts) do
    out = for {part, {:ok, s, _}} <- results, into: %{}, do: {part, s}
    unknown = results |> Enum.map(fn {_, {:ok, _, n}} -> n end) |> Enum.sum()

    if unknown > 0 do
      :telemetry.execute([:ket, :messaging, :template, :unknown_vars], %{count: unknown}, %{
        template_id: t.id
      })
    end

    t |> message(data, out, input, opts) |> Map.put("unknown_vars", unknown)
  end

  defp props(%{} = p), do: p[:props] || p["props"] || p[:properties] || p["properties"] || %{}
  defp props(_), do: %{}

  defp render_part(key, src, channel, part, data, opts) do
    mode = Compile.mode(channel, part)

    with {:ok, tpl} <- parsed(key, src, mode),
         do: Liquid.render(tpl, data, [mode: mode] ++ opts)
  end

  # parsed templates are cached by (template, version, locale, part); drafts (nil template) are not
  defp parsed({nil, _, _, _}, src, mode), do: parse(src, mode)

  defp parsed(key, src, mode) do
    case Cachex.get(@cache, key) do
      {:ok, %Solid.Template{} = tpl} ->
        {:ok, tpl}

      _ ->
        with {:ok, tpl} <- parse(src, mode) do
          Cachex.put(@cache, key, tpl)
          {:ok, tpl}
        end
    end
  catch
    :exit, _ -> parse(src, mode)
  end

  defp parse(src, mode) do
    case Liquid.parse(src, mode) do
      {:ok, tpl, _info} -> {:ok, tpl}
      {:error, msgs} -> {:error, msgs}
    end
  end

  @doc "Save-time checks of `content` for `t` without saving (`templates.validate`): the report map, or a non-template error."
  @spec validate(Template.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def validate(t, content) do
    mjml = MJML.available?()

    case Compile.compile(t, content) do
      {:ok, c} ->
        {:ok,
         %{
           valid: true,
           errors: [],
           warnings: c["warnings"],
           flags: c["flags"],
           mjml: mjml,
           compiled: public(c)
         }}

      {:error, %Error{code: :template_invalid, details: %{errors: errors}}} ->
        {:ok, %{valid: false, errors: errors, warnings: [], flags: [], mjml: mjml, compiled: nil}}

      {:error, _} = e ->
        e
    end
  end

  # the compiled parts per locale as the editor shows them (the HTML output tab), without the render bundle
  defp public(c) do
    %{
      "default_locale" => c["default_locale"],
      "locales" =>
        Map.new(c["locales"], fn {loc, parts} -> {loc, Map.delete(parts, "bundle")} end)
    }
  end

  @doc "The locale of `compiled` for a wanted tag: exact, then its base language, then the default."
  @spec pick_locale(map(), String.t() | nil) :: String.t()
  def pick_locale(compiled, wanted) do
    locales = Map.keys(compiled["locales"] || %{})
    found = if is_binary(wanted) and wanted != "", do: match_locale(locales, wanted)
    found || compiled["default_locale"] || hd(locales)
  end

  # exact, then the base language, then a regional variant of it
  defp match_locale(locales, wanted) do
    base = wanted |> String.split(["-", "_"]) |> hd() |> String.downcase()

    Enum.find([wanted, base], &(&1 in locales)) ||
      Enum.find(locales, &String.starts_with?(&1, base <> "-"))
  end

  # the channel's message shape (what `Ket.Messaging.Channels.send/3` takes)
  defp message(%Template{channel: "email"} = t, data, out, input, opts) do
    html = out["html"] |> Links.sanitize() |> preheader(out["preheader"])
    dlv = input[:delivery_id]

    html =
      if dlv && Keyword.get(opts, :rewrite, true),
        do: Links.rewrite(html, dlv),
        else: Links.strip(html)

    text = if out["text"], do: Links.strip(out["text"]), else: to_text(html)

    %{
      "subject" => Links.strip(out["subject"] || ""),
      "preheader" => out["preheader"] && Links.strip(out["preheader"]),
      "html" => html,
      "text" => text,
      "headers" => headers(t, data)
    }
  end

  defp message(%Template{channel: ch}, _data, out, _input, _opts) when ch in ~w(slack discord) do
    %{
      "subject" => out["subject"] && Links.strip(out["subject"]),
      "text" => Links.strip(out["text"] || "")
    }
  end

  defp message(%Template{}, _data, out, _input, _opts) do
    json = Links.strip(out["json"] || "null")

    data =
      case Jason.decode(json) do
        {:ok, d} -> d
        {:error, _} -> %{"$invalid_json" => String.slice(json, 0, 2000)}
      end

    %{"subject" => out["subject"] && Links.strip(out["subject"]), "data" => data}
  end

  defp preheader(html, p) when is_binary(p) and p != "" do
    div =
      ~s(<div style="display:none;max-height:0;overflow:hidden;mso-hide:all">) <>
        Plug.HTML.html_escape(Links.strip(p)) <> "</div>"

    case Regex.run(~r/<body[^>]*>/i, html, return: :index) do
      [{at, len}] ->
        binary_part(html, 0, at + len) <>
          div <> binary_part(html, at + len, byte_size(html) - at - len)

      nil ->
        div <> html
    end
  end

  defp preheader(html, _p), do: html

  # RFC 8058 one-click unsubscribe for marketing email (05 §11.4)
  defp headers(%Template{category: "marketing"}, data) do
    case data["ket"]["unsubscribe_url"] do
      "http" <> _ = url ->
        %{
          "List-Unsubscribe" => "<#{url}>",
          "List-Unsubscribe-Post" => "List-Unsubscribe=One-Click"
        }

      _ ->
        %{}
    end
  end

  defp headers(_t, _data), do: %{}

  # a plain-text part from HTML when the template has none
  defp to_text(html) do
    html
    |> String.replace(~r/<(head|style|script)\b.*?<\/\1>/is, "")
    |> String.replace(~r/<br\s*\/?>|<\/(p|div|tr|h[1-6]|li)>/i, "\n")
    |> String.replace(~r/<a\b[^>]*href="([^"]*)"[^>]*>(.*?)<\/a>/is, "\\2 (\\1)")
    |> String.replace(~r/<[^>]+>/, "")
    |> String.replace(~w(&nbsp; &#160;), " ")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&amp;", "&")
    |> String.replace(~r/[ \t]+/, " ")
    |> String.replace(~r/\n\s*\n+/, "\n\n")
    |> String.trim()
  end

  # --- preview and test send -----------------------------------------------------------------------------------------

  @doc """
  Renders a preview (05 §11.5): the template's version for `env` (or `version`, or `commit` for a repo template, or
  unsaved `content` for the editor's live preview) for `input.user_id` (or a sample user), strict about unknown
  variables. `{:ok, %{message, errors, version, locale}}`: with errors, `message` is the lenient render.
  """
  @spec preview(Template.t(), map(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def preview(t, env, input, opts \\ []) do
    with {:ok, v} <- preview_version(t, env, opts) do
      input = Map.merge(%{env_id: env.id, user_id: input[:user_id] || sample_user(env)}, input)

      t |> render(v, input, strict: true, rewrite: false) |> lenient(t, v, input)
    end
  end

  # with errors the preview shows the lenient render and lists them
  defp lenient({:ok, m}, _t, v, _input), do: {:ok, %{message: m, errors: [], version: v.version}}

  defp lenient({:error, %Error{details: %{errors: errors}}}, t, v, input) do
    with {:ok, m} <- render(t, v, input, strict: false, rewrite: false),
         do: {:ok, %{message: m, errors: errors, version: v.version}}
  end

  defp preview_version(t, env, opts) do
    case opts[:content] do
      %{} = content ->
        with {:ok, compiled} <- Compile.compile(t, content),
             do:
               {:ok,
                %TemplateVersion{
                  template_id: nil,
                  version: 0,
                  content: content,
                  compiled: compiled
                }}

      nil ->
        resolve(t, env, Keyword.take(opts, [:version, :commit]))
    end
  end

  defp sample_user(env), do: Ket.ID.derive_user(env.id, :app_user, "ket-preview")

  @doc """
  Sends one rendered test message of template `t` (`templates.send_test`): email only to `to` (the member's own
  address, the caller checks it), other channels to the env's connection target. Outside the pipeline and the
  delivery log. `{:ok, %{ok, provider_message_id, error}}`.
  """
  @spec send_test(Template.t(), map(), String.t() | nil, map(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def send_test(t, env, to, input, opts \\ []) do
    with {:ok, conn} <- test_connection(env.id, t.channel, opts[:connection_id]),
         {:ok, %{message: m, errors: []}} <- preview(t, env, input, opts) |> strict_preview(),
         {:ok, secrets} <- Connections.secrets(conn) do
      id = Ket.ID.generate("dlv")

      msg =
        m
        |> Map.merge(%{
          "delivery_id" => id,
          "channel" => t.channel,
          "category" => "operational",
          "subject" => "[Test] " <> (m["subject"] || t.name)
        })
        |> then(&if(to, do: Map.put(&1, "to", %{"email" => to}), else: &1))

      case Channels.send(conn, secrets, msg) do
        {:ok, pid} -> {:ok, %{ok: true, provider_message_id: pid, error: nil}}
        {_, reason} -> {:ok, %{ok: false, provider_message_id: nil, error: reason}}
      end
    end
  end

  defp strict_preview({:ok, %{errors: [_ | _] = errors}}), do: {:error, Compile.invalid(errors)}
  defp strict_preview(other), do: other

  defp test_connection(env_id, "in_app", _id),
    do:
      {:error,
       Error.new(:invalid_input, "in-app templates have no test send; use render_preview", %{
         env_id: env_id
       })}

  defp test_connection(env_id, channel, nil) do
    case Connections.default_of(env_id, channel) do
      nil ->
        {:error,
         Error.new(:invalid_input, "no #{channel} connection in this environment", %{
           field: "connection_id"
         })}

      c ->
        {:ok, c}
    end
  end

  defp test_connection(env_id, channel, id) do
    case Connections.get(%{env_id: env_id}, id) do
      {:ok, %{channel: ^channel} = c} -> {:ok, c}
      _ -> {:error, Error.new(:invalid_input, "connection not found", %{field: "connection_id"})}
    end
  end

  defp invalid(field, msg), do: {:error, Error.new(:invalid_input, msg, %{field: field})}
end
