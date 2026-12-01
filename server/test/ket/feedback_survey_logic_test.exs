defmodule Ket.FeedbackSurveyLogicTest do
  # Owner item 3h (06 §3.5 as built): survey question options (other / none / stars / placeholder) and logic
  # (branching) validation, and the path a respondent takes. Pure: no database.
  use ExUnit.Case, async: true

  alias Ket.Error
  alias Ket.Feedback.Surveys

  defp q(id, type, extra \\ %{}),
    do: Map.merge(%{"id" => id, "type" => type, "prompt" => "#{id}?"}, extra)

  defp choices(vs), do: Enum.map(vs, &%{"value" => &1, "label" => String.upcase(&1)})

  defp invalid(qs) do
    assert {:error, %Error{code: :invalid_input, details: %{reason: "questions"}} = e} =
             Surveys.validate_questions(qs)

    e.message
  end

  test "per-type options are kept where they apply and refused elsewhere" do
    {:ok, [pick, many, stars, text]} =
      Surveys.validate_questions([
        q("pick", "single_choice", %{"choices" => choices(~w(a b)), "other" => true}),
        q("many", "multi_choice", %{
          "choices" => choices(~w(a b)),
          "other" => true,
          "none" => true
        }),
        q("stars", "rating", %{"display" => "stars", "scale" => 5}),
        q("text", "open_text", %{"placeholder" => "Tell us more", "other" => false})
      ])

    assert pick["other"] == true and not Map.has_key?(pick, "none")
    assert many["other"] == true and many["none"] == true
    assert stars["display"] == "stars"

    assert text == %{
             "id" => "text",
             "type" => "open_text",
             "prompt" => "text?",
             "required" => false,
             "placeholder" => "Tell us more"
           }

    # "numbers" is the default and not stored
    {:ok, [plain]} = Surveys.validate_questions([q("r", "rating", %{"display" => "numbers"})])
    refute Map.has_key?(plain, "display")

    assert invalid([q("n", "nps", %{"other" => true})]) =~ "other is not valid on a nps"

    assert invalid([q("s", "single_choice", %{"choices" => choices(~w(a b)), "none" => true})]) =~
             "none"

    assert invalid([q("r", "rating", %{"display" => "emoji"})]) =~ "display"

    assert invalid([q("t", "open_text", %{"placeholder" => String.duplicate("x", 101)})]) =~
             "placeholder"

    # a declared choice may not take a reserved value
    assert invalid([
             q("s", "single_choice", %{"choices" => choices(~w(a other)), "other" => true})
           ]) =~
             "reserved"
  end

  test "logic rules are checked per type and only jump forward" do
    nps = q("nps", "nps", %{"logic" => [%{"if" => "lte", "value" => 6, "goto" => "why_low"}]})
    ok = [nps, q("why_high", "open_text"), q("why_low", "open_text")]

    assert {:ok, [%{"logic" => [%{"if" => "lte", "value" => 6, "goto" => "why_low"}]} | _]} =
             Surveys.validate_questions(ok)

    # backwards, to itself and to an unknown id
    assert invalid([
             q("a", "open_text"),
             q("b", "nps", %{"logic" => [%{"if" => "answered", "goto" => "a"}]})
           ]) =~
             "later question"

    assert invalid([q("a", "nps", %{"logic" => [%{"if" => "answered", "goto" => "a"}]})]) =~
             "later question"

    assert invalid([q("a", "nps", %{"logic" => [%{"if" => "answered", "goto" => "zz"}]})]) =~
             "later question"

    # operators by type, values on the scale or among the choices
    assert invalid([
             q("a", "nps", %{"logic" => [%{"if" => "gt", "value" => 11, "goto" => "end"}]})
           ]) =~
             "score from 0 to 10"

    assert invalid([
             q("a", "open_text", %{"logic" => [%{"if" => "eq", "value" => 1, "goto" => "end"}]})
           ]) =~
             "does not apply"

    pick = %{"choices" => choices(~w(a b))}

    assert invalid([
             q(
               "a",
               "single_choice",
               Map.put(pick, "logic", [%{"if" => "is", "value" => "c", "goto" => "end"}])
             )
           ]) =~
             "choice values"

    # other / none count as choice values once offered
    assert {:ok, _} =
             Surveys.validate_questions([
               q(
                 "a",
                 "multi_choice",
                 Map.merge(pick, %{
                   "none" => true,
                   "logic" => [%{"if" => "is", "value" => "none", "goto" => "end"}]
                 })
               )
             ])

    assert invalid([
             q("a", "nps", %{
               "logic" => List.duplicate(%{"if" => "answered", "goto" => "end"}, 11)
             })
           ]) =~
             "at most 10"

    assert invalid([q("a", "nps", %{"logic" => [%{"goto" => "end"}]})]) =~ "logic rule"
  end

  test "path follows the first rule that holds" do
    {:ok, qs} =
      Surveys.validate_questions([
        q("nps", "nps", %{
          "logic" => [
            %{"if" => "lte", "value" => 6, "goto" => "why_low"},
            %{"if" => "skipped", "goto" => "end"}
          ]
        }),
        q("why_high", "open_text", %{"logic" => [%{"if" => "answered", "goto" => "end"}]}),
        q("why_low", "open_text"),
        q("use", "multi_choice", %{
          "choices" => choices(~w(web ios)),
          "logic" => [%{"if" => "is_not", "value" => "ios", "goto" => "end"}]
        }),
        q("ios", "rating")
      ])

    # an unanswered question matches no value rule
    assert Surveys.path(qs, %{"nps" => 3}) == ~w(nps why_low use ios)
    assert Surveys.path(qs, %{"nps" => 3, "use" => ["web"]}) == ~w(nps why_low use)
    assert Surveys.path(qs, %{"nps" => 3, "use" => ["web", "ios"]}) == ~w(nps why_low use ios)
    assert Surveys.path(qs, %{"nps" => 9, "why_high" => "fast"}) == ~w(nps why_high)
    assert Surveys.path(qs, %{"nps" => 9}) == ~w(nps why_high why_low use ios)
    assert Surveys.path(qs, %{}) == ~w(nps)
  end
end
