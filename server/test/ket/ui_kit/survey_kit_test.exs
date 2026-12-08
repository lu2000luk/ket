defmodule Ket.UiKit.SurveyKitTest do
  # Survey templates and the input kit (roadmap #376, 19 §9): surveys.update `ui` (template and kit by path,
  # kinds checked, null clears), custom kit types (the kit's value schema copied in, settings checked against its
  # settings schema), an answer outside the value schema refused (`answer_invalid`), the served survey's own
  # template and kit descriptors (a `survey:<id>` binding still wins), the kit's custom types in the version
  # output, and the member-only preview files path of ui_kit.preview_files. Items and versions are inserted
  # directly: nothing is compiled. Not async: the Storage root is node-global.
  use Ket.RepoCase, async: false

  import Plug.Test

  alias Ket.{Error, Ops}
  alias Ket.Feedback.Surveys
  alias Ket.Test.ConnectorsFixture
  alias Ket.UiKit.{Delivery, EnvVersion, Item, Manifest, Version}

  @color %{
    "label" => "Color pick",
    "settings_schema" => %{
      "type" => "object",
      "properties" => %{"palette" => %{"type" => "array", "items" => %{"type" => "string"}}},
      "additionalProperties" => false
    },
    "value_schema" => %{"type" => "string", "pattern" => "^#[0-9a-f]{6}$"}
  }

  setup do
    c = ConnectorsFixture.tenancy()
    root = Path.join(System.tmp_dir!(), "ket-skit-#{System.unique_integer([:positive])}")
    Application.put_env(:ket, Ket.Storage, root: Path.join(root, "objects"))

    on_exit(fn ->
      Application.delete_env(:ket, Ket.Storage)
      File.rm_rf(root)
    end)

    {t, tv} = item!(c, "survey", "ui/survey/calm", %{})

    {k, kv} =
      item!(c, "survey_kit", "ui/survey_kit/rounded", %{"kit_custom" => %{"color-pick" => @color}})

    Map.merge(c, %{template: t, tv: tv, kit: k, kv: kv})
  end

  defp item!(c, kind, path, out) do
    i = Repo.insert!(%Item{project_id: c.project, kind: kind, path: path, title: path})
    sha = Base.encode16(:crypto.hash(:sha, path), case: :lower)
    entry = Base.encode16(:crypto.hash(:sha256, path), case: :lower) <> ".js"

    v =
      Repo.insert!(%Version{
        item_id: i.id,
        tree_sha: sha,
        commit_sha: sha,
        status: "ready",
        runtime: "preact@11.2.0",
        output:
          Map.merge(
            %{"manifest" => %{}, "build" => %{"entry" => entry, "integrity" => %{}}},
            out
          ),
        inserted_at: DateTime.utc_now()
      })

    {i, v}
  end

  defp deploy!(c, {i, v}) do
    Repo.insert!(%EnvVersion{
      env_id: c.env,
      item_id: i.id,
      version_id: v.id,
      commit_sha: v.commit_sha,
      updated_at: DateTime.utc_now()
    })
  end

  defp survey!(c, questions \\ [%{"id" => "nps", "type" => "nps", "prompt" => "Recommend?"}]) do
    {:ok, s} =
      Ops.run("surveys.create", c.admin, %{
        "project_id" => c.project,
        "key" => "s#{System.unique_integer([:positive])}",
        "name" => "S",
        "questions" => questions
      })

    s
  end

  defp color(extra \\ %{}),
    do: Map.merge(%{"id" => "c", "type" => "custom:color-pick", "prompt" => "Pick"}, extra)

  test "surveys.update takes the template and kit by path, checks their kinds and clears them",
       c do
    s = survey!(c)

    assert {:ok, %{ui: ui}} =
             Ops.run("surveys.update", c.admin, %{
               "project_id" => c.project,
               "id" => s.id,
               "ui" => %{"template" => "ui/survey/calm", "kit" => c.kit.id}
             })

    assert ui == %{"template" => c.template.id, "kit" => c.kit.id}

    assert {:error, %Error{code: :invalid_input, details: %{reason: "ui"}}} =
             Ops.run("surveys.update", c.admin, %{
               "project_id" => c.project,
               "id" => s.id,
               "ui" => %{"template" => "ui/survey_kit/rounded"}
             })

    assert {:error, %Error{details: %{reason: "ui"}}} =
             Ops.run("surveys.update", c.admin, %{
               "project_id" => c.project,
               "id" => s.id,
               "ui" => %{"kit" => "ui/survey_kit/missing"}
             })

    assert {:ok, %{ui: nil}} =
             Ops.run("surveys.update", c.admin, %{
               "project_id" => c.project,
               "id" => s.id,
               "ui" => nil
             })
  end

  test "a custom type takes its kit's value schema; settings are checked against the kit's", c do
    s = survey!(c)

    assert {:ok, %{questions: [q]}} =
             Ops.run("surveys.update", c.admin, %{
               "project_id" => c.project,
               "id" => s.id,
               "ui" => %{"kit" => "ui/survey_kit/rounded"},
               "questions" => [color(%{"settings" => %{"palette" => ["#ff0000"]}})]
             })

    assert q["value_schema"] == @color["value_schema"]
    assert q["settings"] == %{"palette" => ["#ff0000"]}

    assert {:error, %Error{details: %{reason: "questions"}} = e} =
             Ops.run("surveys.update", c.admin, %{
               "project_id" => c.project,
               "id" => s.id,
               "questions" => [color(%{"settings" => %{"palette" => 5}})]
             })

    assert e.message =~ "settings"

    # without ui.kit, any kit of the project defining the type is used; an unknown type is refused
    assert {:error, %Error{details: %{reason: "questions"}}} =
             Ops.run("surveys.update", c.admin, %{
               "project_id" => c.project,
               "id" => s.id,
               "questions" => [color(%{"type" => "custom:nope"})]
             })

    # the context refuses a custom question without a schema, and a schema outside the subset
    assert {:error, %Error{details: %{reason: "questions"}}} =
             Surveys.validate_questions([color()])

    assert {:error, %Error{details: %{reason: "questions"}}} =
             Surveys.validate_questions([
               color(%{"value_schema" => %{"format" => "x", "$ref" => "#"}})
             ])

    # custom questions take answered / skipped logic only
    assert {:error, _} =
             Surveys.validate_questions([
               color(%{
                 "value_schema" => true,
                 "logic" => [%{"if" => "eq", "value" => 1, "goto" => "end"}]
               })
             ])
  end

  test "an answer outside the custom type's value schema is refused on submit", c do
    s = survey!(c, [color(%{"required" => true})])
    respond = &Surveys.response(feedback(s.id, &1), "survey", %{"project" => %{id: c.project}})

    assert {:error, %Error{code: :invalid_input, details: %{reason: "answer_invalid"}}} =
             respond.(%{"c" => "red"})

    assert {:error, %Error{details: %{reason: "answer_invalid"}}} = respond.(%{"c" => 7})
    assert {:ok, f, _cfg} = respond.(%{"c" => "#00ff00"})
    assert f.metadata["answers"] == %{"c" => "#00ff00"}
  end

  defp feedback(id, answers),
    do: %{
      test: true,
      message: nil,
      rating: nil,
      rating_scale: nil,
      metadata: %{"survey_id" => id, "answers" => answers}
    }

  test "a served survey renders with its own template and kit; a survey:<id> binding wins", c do
    deploy!(c, {c.template, c.tv})
    deploy!(c, {c.kit, c.kv})
    own = %{"template" => c.template.id, "kit" => c.kit.id}

    assert %{"template" => %{"id" => tid, "kind" => "survey"}, "kit" => %{"id" => kid}} =
             Delivery.survey_ui(%{}, "srv_x", own, c.env, nil)

    assert {tid, kid} == {c.template.id, c.kit.id}

    bound = %{"survey:srv_x" => %{"id" => "bound"}, "survey" => %{"id" => "env"}}

    assert %{"template" => %{"id" => "bound"}} =
             Delivery.survey_ui(bound, "srv_x", own, c.env, nil)

    # not deployed in this env: the env default
    assert %{"template" => %{"id" => "env"}} =
             Delivery.survey_ui(%{"survey" => %{"id" => "env"}}, "srv_x", own, c.staging, nil)

    assert Delivery.survey_ui(%{}, "srv_x", nil, c.env, nil) == nil
  end

  test "a kit's custom types and their schemas are in the version output" do
    files = %{
      "kit.json" =>
        Jason.encode!(%{
          "inputs" => %{"nps" => "inputs/nps.tsx"},
          "custom" => %{"color-pick" => Map.put(@color, "component", "inputs/color.tsx")}
        }),
      "inputs/nps.tsx" => "export default function N() { return null; }",
      "inputs/color.tsx" => "export default function C() { return null; }"
    }

    ctx = %{components: MapSet.new(), kits: MapSet.new()}
    assert {:ok, out, _} = Manifest.check("survey_kit", "ui/survey_kit/x", files, ctx)

    assert out["kit_custom"] == %{
             "color-pick" => Map.take(@color, ~w(label settings_schema value_schema))
           }

    bad =
      put_in(@color, ["value_schema", "$ref"], "#") |> Map.put("component", "inputs/color.tsx")

    files = Map.put(files, "kit.json", Jason.encode!(%{"custom" => %{"color-pick" => bad}}))

    assert {:error, [%{"code" => "ui_manifest_invalid"} | _]} =
             Manifest.check("survey_kit", "ui/survey_kit/x", files, ctx)
  end

  test "ui_kit.preview_files serves the project's compiled files under a signed path", c do
    entry = c.tv.output["build"]["entry"]
    Ket.Storage.put("ui/#{c.project}/#{entry}", "export default 1;")

    assert {:ok, %{base: base, items: [%{id: id, kind: "survey", descriptor: d}]}} =
             Ops.run("ui_kit.preview_files", c.admin, %{
               "project_id" => c.project,
               "items" => ["ui/survey/calm"]
             })

    assert id == c.template.id and d["js"] == entry
    assert "/api/v1/ui-preview/" <> _ = base

    res = conn(:get, base <> entry) |> dispatch()
    assert res.status == 200 and res.resp_body == "export default 1;"
    assert Plug.Conn.get_resp_header(res, "content-type") == ["text/javascript; charset=utf-8"]

    assert dispatch(conn(:get, base <> String.duplicate("b", 64) <> ".js")).status == 404
    assert dispatch(conn(:get, "/api/v1/ui-preview/forged.sig/" <> entry)).status == 404
  end

  defp dispatch(conn), do: KetWeb.PathDispatch.call(conn, KetWeb.PathDispatch.init([]))
end
