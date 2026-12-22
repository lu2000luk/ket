defmodule Ket.DataRequests.PageTest do
  # The HTML of data request forms without a database (14 §16, roadmap #275): the theme's colors against @ket/ui's own,
  # markdown, and what the page shows for which choice.
  use ExUnit.Case, async: true

  alias Ket.DataRequests.{Definition, Form, Markdown, Page, Theme}

  defp form(parts \\ %{}) do
    parts = parts |> Jason.encode!() |> Jason.decode!() |> Definition.new()
    struct(Form, for({k, v} <- parts, do: {String.to_existing_atom(k), v}))
  end

  defp html(f, view, opts \\ []),
    do: f |> Page.document(hd(f.locales), view, opts) |> IO.iodata_to_binary()

  test "derives the same colors as the widgets" do
    vectors = "../packages/ui/test/look-vectors.json" |> File.read!() |> Jason.decode!()
    assert length(vectors) > 5

    for %{"look" => look, "light" => light, "dark" => dark} <- vectors do
      assert {look, Map.new(Theme.derive(look, false))} == {look, light}
      assert {look, Map.new(Theme.derive(look, true))} == {look, dark}
    end
  end

  test "a theme is checked, and one scheme can be fixed" do
    assert Theme.problems(%{
             "accent" => "#1d4ed8",
             "font" => "Inter, sans-serif",
             "logo" => "/api/v1/icons/ab12.svg"
           }) == []

    for bad <- [
          %{"accent" => "red"},
          %{"background" => "#fff"},
          %{"font" => "x;} body{display:none"},
          %{"logo" => "https://evil.example/x.png"}
        ],
        do: assert([_] = Theme.problems(bad))

    assert Theme.css(%{"radius" => 4}, ":root") =~ "prefers-color-scheme:dark"
    css = Theme.css(%{"scheme" => "dark", "radius" => 4}, ":root")
    refute css =~ "@media"
    assert css =~ "color-scheme:dark" and css =~ "--ket-dsr-radius:4px"
    assert Theme.css(%{"scheme" => "dark"}, ":root", "light") =~ "color-scheme:light"
  end

  test "markdown: the parts it knows, everything else as typed" do
    for {md, html} <- [
          {"One\ntwo\n\nThree", "<p>One<br>two</p><p>Three</p>"},
          {"# Title\nText", "<h2>Title</h2><p>Text</p>"},
          {"- a\n- **b**", "<ul><li>a</li><li><strong>b</strong></li></ul>"},
          {"1. a\n2. b", "<ol><li>a</li><li>b</li></ol>"},
          {"_a_ *b* `*c*` d_e_f", "<p><em>a</em> <em>b</em> <code>*c*</code> d_e_f</p>"},
          {"<script>x</script> & \0", "<p>&lt;script&gt;x&lt;/script&gt; &amp; </p>"},
          {"[x](javascript:alert(1))", "<p>[x](javascript:alert(1))</p>"},
          {"[a \"b\"](https://x.example/?a=1&b=_2_)",
           ~s(<p><a href="https://x.example/?a=1&amp;b=_2_" target="_blank" rel="noopener noreferrer">a &quot;b&quot;</a></p>)},
          {"See https://x.example/a.",
           ~s(<p>See <a href="https://x.example/a" target="_blank" rel="noopener noreferrer">https://x.example/a</a>.</p>)},
          {nil, ""}
        ],
        do: assert(Markdown.html(md) == html)
  end

  test "shows a field with its types and a type where it is offered, by CSS alone" do
    page = html(form(), {:form, %{token: "t", suggest: "gdpr"}})
    assert page =~ "form:not(:has(#t-rectify :checked)) #f-correction{display:none}"

    assert page =~
             ~s|form:not(:has(#i-jurisdiction option[value=""]:checked,#i-jurisdiction option[value="ccpa"]:checked,#i-jurisdiction option[value="us_state"]:checked,#t-opt_out_sale :checked)) #t-opt_out_sale{display:none}|

    assert page =~ ~s(<option value="gdpr" selected>)
    refute page =~ "<script" or page =~ "style=" or page =~ "onclick"

    # one type and one place: nothing to ask
    one =
      form(%{
        request_types: [%{type: "erase"}],
        jurisdictions: %{enabled: ["gdpr"], notes: %{gdpr: %{en: "One **month**."}}}
      })

    page = html(one, {:form, %{}})
    assert page =~ ~s(<input type="hidden" name="type" value="erase">)
    assert page =~ ~s(<input type="hidden" name="jurisdiction" value="gdpr">)
    assert page =~ "<strong>month</strong>"
    refute page =~ "@supports selector" or page =~ "f-correction" or page =~ ~s(type="radio")
  end

  test "comes back with what was typed, escaped, and every error at its field" do
    f =
      form(%{
        fields: [
          %{key: "email", kind: "email", required: true},
          %{key: "why", kind: "select", options: [%{value: "a"}, %{value: "b\""}]},
          %{key: "many", kind: "multi_select", options: [%{value: "x"}, %{value: "y"}]},
          %{key: "sure", kind: "checkbox", required: true, help: %{en: "Really."}},
          %{key: "note", kind: "textarea", help: %{en: "Anything."}},
          %{key: "proof", kind: "file"}
        ]
      })

    values = %{
      "type" => "access",
      "identity" => %{"email" => ~s("><script>)},
      "answers" => %{"why" => "b\"", "many" => ["y"], "note" => "a\n<b>", "sure" => %{}}
    }

    page =
      html(
        f,
        {:form,
         %{
           values: values,
           errors: %{"email" => "invalid_email", "sure" => "required", "form" => "rate_limited"}
         }}
      )

    assert page =~ "<title>Check your answers: Privacy request</title>"
    assert page =~ ~s(<a href="#f-email">Email address: Enter a valid email address.</a>)
    assert page =~ ~s(<li>Too many requests. Try again later.</li>)
    assert page =~ ~s(aria-invalid="true" aria-describedby="e-email")
    assert page =~ ~s(value="&quot;&gt;&lt;script&gt;")
    assert page =~ ~s(<option value="b&quot;" selected>)
    assert page =~ ~s(value="y" checked)
    assert page =~ "\na\n&lt;b&gt;</textarea>"
    assert page =~ ~s(aria-describedby="h-note")
    assert page =~ ~s(enctype="multipart/form-data")
    refute page =~ "<script" or page =~ "<li data-files>"

    # files came with the answers: they must be chosen again; a question mark takes no colon
    page = html(f, {:form, %{values: %{}, files?: true, errors: %{"type" => "invalid_option"}}})
    assert page =~ ~s(<a href="#f-type">What would you like to do? Choose one of the options.</a>)
    assert page =~ ~s(<li data-files>Choose your files again.</li>)
  end

  test "a user token leaves out the id and does not need the address; other languages and directions" do
    f =
      form(%{
        locales: ["ar", "en"],
        fields: [
          %{key: "email", kind: "email", required: true},
          %{key: "app_user_id", kind: "app_user_id", required: true}
        ]
      })

    page = html(f, {:form, %{widget: true, user?: true}})
    refute page =~ "f-app_user_id"
    assert page =~ ~s(id="f-email" data-need="")
    assert page =~ ~s(<html lang="ar" dir="rtl">)
    assert page =~ ~s(<a href="?lang=en" lang="en" hreflang="en">English</a>)
    assert page =~ ~s(<h2 class="title" id="title">)
  end
end
