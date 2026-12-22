defmodule Ket.DataRequests.Assets do
  @moduledoc """
  The scripts of data request forms, built from `@ket/ui` into `priv/static/dsr` (`packages/ui/scripts/dsr.mjs`) and
  served under `/p/v1/dsr/`: `widget.js`, what the script snippet loads (14 §16.2), and `page.js`, which checks a hosted
  form before it is sent. They are part of the release, so an update of Ket changes them and their hashes.
  """
  alias Ket.DataRequests.Mail

  @dir Path.expand("../../../priv/static/dsr", __DIR__)
  @files for name <- ~w(widget.js page.js),
             path = Path.join(@dir, name),
             body = File.read!(path),
             into: %{},
             do:
               {name,
                %{
                  body: body,
                  hash:
                    :sha256
                    |> :crypto.hash(body)
                    |> Base.encode16(case: :lower)
                    |> binary_part(0, 16),
                  integrity: "sha384-" <> Base.encode64(:crypto.hash(:sha384, body))
                }}

  for name <- ~w(widget.js page.js), do: @external_resource(Path.join(@dir, name))

  @doc "The script `name`: its `body`, short `hash` and Subresource Integrity value."
  @spec get(String.t()) :: map() | nil
  def get(name), do: @files[name]

  @doc "The address of script `name`; `pinned` to these exact bytes it may be cached forever."
  @spec url(String.t(), boolean()) :: String.t()
  def url(name, pinned?) do
    query = if pinned?, do: "?v=" <> @files[name].hash, else: ""
    "#{Mail.base()}/p/v1/dsr/#{name}#{query}"
  end

  @doc """
  The ways to put the form at `url` on a site, as `[%{kind, title, language, content}]`: `script` (inline where the tag
  is), `dialog` (from your own link or button), `pinned` (the script with its integrity hash: an update of Ket serves
  other bytes and the browser then refuses it until the snippet is replaced), `react`, `js`, `iframe`, `link`.
  """
  @spec snippets(String.t()) :: [map()]
  def snippets(form) do
    [
      {"script", "Script", "html",
       ~s(<script src="#{url("widget.js", false)}" data-form="#{form}" async></script>)},
      {
        "dialog",
        "Link that opens a dialog",
        "html",
        # without JavaScript the link is the hosted page
        ~s(<a id="privacy-request" href="#{form}">Privacy request</a>\n) <>
          ~s(<script src="#{url("widget.js", false)}" data-form="#{form}" data-trigger="#privacy-request" async></script>)
      },
      {"pinned", "Script with integrity hash", "html",
       ~s(<script src="#{url("widget.js", true)}" data-form="#{form}"\n) <>
         ~s(  integrity="#{@files["widget.js"].integrity}" crossorigin="anonymous" async></script>)},
      {"react", "React", "tsx",
       """
       import { DataRequestForm } from "@ket/ui/dsr/react";

       export function PrivacyRequest({ userToken }: { userToken?: string }) {
         return <DataRequestForm url="#{form}" userToken={userToken} />;
       }
       """},
      {"js", "JavaScript", "ts",
       """
       import { createDataRequestForm } from "@ket/ui/dsr";

       createDataRequestForm({ url: "#{form}", container: "#privacy-request" });
       """},
      {"iframe", "Frame", "html",
       ~s(<iframe src="#{form}" title="Privacy request" style="width:100%;height:900px;border:0"></iframe>)},
      {"link", "Link", "html", ~s(<a href="#{form}">Privacy request</a>)}
    ]
    |> Enum.map(fn {kind, title, language, content} ->
      %{kind: kind, title: title, language: language, content: content}
    end)
  end
end
