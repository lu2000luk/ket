defmodule Ket.Ops.Annotations.Item do
  @moduledoc false
  # the annotations.* output shape (22 §19)
  require OpenApiSpex
  alias Ket.Annotations
  alias Ket.Annotations.Annotation
  alias OpenApiSpex.Schema

  OpenApiSpex.schema(%{
    title: "Annotation",
    type: :object,
    properties: %{
      id: %Schema{type: :string, description: "`ann_` id"},
      project_id: %Schema{type: :string, description: "`prj_` id"},
      env_id: %Schema{
        type: :string,
        nullable: true,
        description: "null: every env of the project"
      },
      scope: %Schema{
        type: :string,
        enum: Annotation.scopes(),
        description: "where it shows: every time chart, one dashboard's tiles or one insight"
      },
      scope_id: %Schema{type: :string, nullable: true, description: "`dsh_` or `ins_` id"},
      starts_at: %Schema{
        type: :string,
        format: :"date-time",
        description: "the moment, or the start of the range"
      },
      ends_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "null: a moment; now for an open range"
      },
      open: %Schema{
        type: :boolean,
        description: "an automatic range still running (a firing incident)"
      },
      text: %Schema{type: :string, description: "inline Markdown (bold, italics, links, code)"},
      kind: %Schema{
        type: :string,
        enum: Annotation.kinds(),
        description: "what it marks: manual (a member's note), api, grafana or an automatic kind"
      },
      source: %Schema{type: :string, enum: Annotation.sources(), description: "what wrote it"},
      source_ref: %Schema{
        type: :string,
        nullable: true,
        description: "the entity an automatic annotation describes"
      },
      tags: %Schema{
        type: :array,
        items: %Schema{type: :string},
        description: "labels to filter by, here and in Grafana"
      },
      color: %Schema{type: :string, description: "chart-1..chart-8"},
      url: %Schema{type: :string, nullable: true, description: "a link to what it marks"},
      created_by: %Schema{
        type: :string,
        nullable: true,
        description: "the member, key or script id, or the Grafana login; null: automatic"
      },
      hidden: %Schema{type: :boolean, description: "hidden by a member (annotations.hide)"},
      hidden_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "when it was hidden"
      },
      visible: %Schema{
        type: :boolean,
        description:
          "shown on charts: not hidden and its kind on for its env (annotations.settings_get)"
      },
      grafana: %Schema{
        type: :array,
        description: "its copies in Grafana, one per `grafana` integration that syncs it",
        items: %Schema{
          type: :object,
          properties: %{
            integration_id: %Schema{type: :string, description: "`int_` id"},
            url: %Schema{type: :string, nullable: true, description: "where it shows in Grafana"},
            deleted: %Schema{
              type: :boolean,
              description:
                "deleted in Grafana, so hidden here (annotations.unhide creates it again)"
            }
          }
        }
      },
      created_at: %Schema{
        type: :string,
        format: :"date-time",
        description: "when the row was written"
      },
      updated_at: %Schema{
        type: :string,
        format: :"date-time",
        description: "when the row last changed"
      }
    }
  })

  @doc false
  def view(%Annotation{} = a, rules, now \\ DateTime.utc_now()) do
    %{
      id: a.id,
      project_id: a.project_id,
      env_id: a.env_id,
      scope: a.scope,
      scope_id: a.scope_id,
      starts_at: a.starts_at,
      ends_at: if(a.open, do: now, else: a.ends_at),
      open: a.open,
      text: a.text,
      kind: a.kind,
      source: a.source,
      source_ref: a.source_ref,
      tags: a.tags,
      color: a.color || Annotation.default_color(a.kind),
      url: a.url,
      created_by: a.created_by,
      hidden: a.hidden_at != nil,
      hidden_at: a.hidden_at,
      visible: Annotations.visible?(a, rules),
      grafana:
        for {int, %{"grafana_id" => _} = st} <- Enum.sort(a.grafana || %{}) do
          %{integration_id: int, url: st["url"], deleted: st["deleted"] == true}
        end,
      created_at: a.inserted_at,
      updated_at: a.updated_at
    }
  end

  @doc false
  def example(over \\ %{}),
    do:
      Map.merge(
        %{
          id: "ann_01h455vb4pex5vsknk084sn02q",
          project_id: "prj_01h455vb4pex5vsknk084sn02q",
          env_id: "env_01h455vb4pex5vsknk084sn02q",
          scope: "project",
          scope_id: nil,
          starts_at: "2026-12-10T09:00:00.000000Z",
          ends_at: nil,
          open: false,
          text: "Launched the new checkout",
          kind: "api",
          source: "cli",
          source_ref: nil,
          tags: ["launch"],
          color: "chart-1",
          url: nil,
          created_by: "key_01h455vb4pex5vsknk084sn02q",
          hidden: false,
          hidden_at: nil,
          visible: true,
          grafana: [],
          created_at: "2026-12-10T09:00:01.000000Z",
          updated_at: "2026-12-10T09:00:01.000000Z"
        },
        over
      )
end

defmodule Ket.Ops.Annotations.Common do
  @moduledoc false
  # shared inputs and checks of annotations.* (22 §20)
  alias Ket.{Actor, Annotations, Error, Tenancy}
  alias Ket.Annotations.Annotation
  alias Ket.Insights.{Dashboards, Saved}
  alias Ket.Ops.Annotations.Item
  alias OpenApiSpex.Schema

  @ids %{
    project: "prj_01h455vb4pex5vsknk084sn02q",
    env: "env_01h455vb4pex5vsknk084sn02q",
    ann: "ann_01h455vb4pex5vsknk084sn02q"
  }

  def ids, do: @ids

  def project, do: %Schema{type: :string, description: "Project id (`prj_...`)"}
  def id, do: %Schema{type: :string, description: "`ann_` id"}

  def env,
    do: %Schema{
      type: :string,
      nullable: true,
      description: "an environment of the project (`env_...` or its slug); null: every env"
    }

  def time(what), do: %Schema{type: :string, format: :"date-time", description: what}

  def writable,
    do: %{
      text: %Schema{
        type: :string,
        minLength: 1,
        maxLength: Annotation.max_text(),
        description: "≤ 1000 characters of inline Markdown (bold, italics, links, code)"
      },
      starts_at: time("the moment, or the start of a range"),
      ends_at: %Schema{
        type: :string,
        format: :"date-time",
        nullable: true,
        description: "the end of a range; null or omitted: a moment"
      },
      scope: %Schema{
        type: :string,
        enum: Annotation.scopes(),
        description:
          "project (every time chart), dashboard (its tiles) or insight (wherever it shows)"
      },
      scope_id: %Schema{
        type: :string,
        description: "`dsh_` (scope dashboard) or `ins_` (scope insight)"
      },
      env_id: env(),
      tags: %Schema{
        type: :array,
        maxItems: 20,
        items: %Schema{type: :string, maxLength: 64},
        description: "labels to filter by"
      },
      color: %Schema{
        type: :string,
        enum: Annotation.colors(),
        description: "default: the kind's color"
      },
      url: %Schema{
        type: :string,
        maxLength: 2000,
        nullable: true,
        description: "an http(s) link to what it marks; null: none"
      }
    }

  @doc false
  # the row of `id` in the target project
  def fetch(target, id), do: Annotations.get(target.project_id, id)

  @doc false
  def render(a, project_id), do: Item.view(a, Annotations.rules(project_id))

  @doc false
  # `kind` and `source` of a new annotation: a dashboard member writes `manual`, everything else `api`
  def origin(%Actor{kind: :member, key_id: nil}, _source), do: {"manual", "member"}
  def origin(%Actor{kind: :script}, _source), do: {"api", "script"}
  def origin(%Actor{key_kind: :sk}, source), do: {"api", source || "sdk"}
  def origin(_actor, source), do: {"api", source || "api"}

  @doc false
  # an env id or slug of the project (nil stays nil)
  def env_ref(_project_id, nil), do: {:ok, nil}

  def env_ref(project_id, "env_" <> _ = id) do
    case Tenancy.get_environment(id) do
      %{project_id: ^project_id} -> {:ok, id}
      _ -> bad_env(id)
    end
  end

  def env_ref(project_id, slug) do
    case Enum.find(Tenancy.list_environments(project_id), &(&1.slug == slug)) do
      %{id: id} -> {:ok, id}
      nil -> bad_env(slug)
    end
  end

  defp bad_env(ref),
    do:
      {:error, Error.new(:invalid_input, "#{inspect(ref)} is not an environment of the project")}

  @doc false
  # the dashboard or insight a scope names exists in the project
  def scope_ok(_project_id, scope, nil) when scope in [nil, "project"], do: :ok

  def scope_ok(project_id, "dashboard", "dsh_" <> _ = id) do
    case Dashboards.get(project_id, id) do
      {:ok, _} -> :ok
      _ -> {:error, Error.new(:invalid_input, "dashboard #{id} not found in the project")}
    end
  end

  def scope_ok(project_id, "insight", "ins_" <> _ = id) do
    case Saved.get(project_id, id) do
      {:ok, _} -> :ok
      _ -> {:error, Error.new(:invalid_input, "insight #{id} not found in the project")}
    end
  end

  # the changeset names what is wrong with any other combination
  def scope_ok(_project_id, _scope, _id), do: :ok

  @doc false
  def url_ok(nil), do: :ok

  def url_ok(u) do
    case URI.new(u) do
      {:ok, %URI{scheme: s, host: h}} when s in ["http", "https"] and is_binary(h) and h != "" ->
        :ok

      _ ->
        {:error, Error.new(:invalid_input, "url must be an http(s) URL")}
    end
  end

  @doc false
  # webhook events of manual and API annotations only (22 §20): automatic ones never echo the events they came from
  def event(type, target, actor, %{kind: kind} = view) when kind in ["manual", "api"],
    do: :ok = Ket.Webhooks.enqueue_org(type, target.org_id, actor, view)

  def event(_type, _target, _actor, _view), do: :ok
end

defmodule Ket.Ops.Annotations.Include do
  @moduledoc false
  # `include: ["annotations"]` of insights.run, insights.query and dashboards.get (22 §20)
  alias Ket.Annotations
  alias Ket.Ops.Annotations.Item
  alias Ket.Query.Range
  alias OpenApiSpex.Schema

  @day 86_400

  def schema,
    do: %Schema{
      type: :array,
      maxItems: 1,
      items: %Schema{type: :string, enum: ["annotations"]},
      description:
        "extra data in the result: annotations = the chart annotations overlapping its date range (22 §20)"
    }

  def output,
    do: %Schema{
      type: :array,
      items: Item,
      description:
        "with include [\"annotations\"]: the visible annotations overlapping the range (≤ 200, oldest first)"
    }

  @doc false
  # adds `annotations` to an `{:ok, result}` when asked (a still-running async query has none yet)
  def attach({:ok, %{} = r}, include, project_id, o) do
    if "annotations" in List.wrap(include) and r[:status] != "running" do
      rules = Annotations.rules(project_id)
      rows = Annotations.overlapping(project_id, o)
      {:ok, Map.put(r, :annotations, Enum.map(rows, &Item.view(&1, rules)))}
    else
      {:ok, r}
    end
  end

  def attach(other, _include, _project_id, _o), do: other

  @doc false
  # `{from, to}` of date range sides (`-30d`, dates, datetimes; nil `to` = now), a day wider on each side (the
  # spec's calendar runs in the analytics database; this estimate is within a day); default the last 30 days
  def range(from, to, now \\ DateTime.utc_now()) do
    with {:ok, f} <- Range.parse(from || "-30d"),
         {:ok, t} <- Range.parse(to) do
      {DateTime.add(Range.approx(f, :from, now), -@day),
       DateTime.add(Range.approx(t, :to, now), @day)}
    else
      _ -> {DateTime.add(now, -31 * @day), DateTime.add(now, @day)}
    end
  end

  @doc false
  # the range of dashboard-style `variables` (`range` "7d", `date_from`/`date_to`), else of `date_range`
  def range_of(variables, date_range) do
    v = variables || %{}
    dr = date_range || %{}

    cond do
      v["date_from"] || v["date_to"] -> range(v["date_from"], v["date_to"])
      is_binary(v["range"]) -> range("-" <> String.trim_leading(v["range"], "-"), nil)
      true -> range(side(dr, :from), side(dr, :to))
    end
  end

  defp side(dr, k), do: Map.get(dr, k) || Map.get(dr, Atom.to_string(k))
end
