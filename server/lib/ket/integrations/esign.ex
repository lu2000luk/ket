defmodule Ket.Integrations.ESign do
  @moduledoc """
  The e-signature kinds (22 §15, #427), capability `esign`: `docusign`, `dropbox_sign`, `documenso`, `opensign`.
  `Ket.Legal.Provider` sends an envelope through the install a project picked instead of Ket's own signing pages, reads
  its state back and stores the signed PDF. Kinds implement this behaviour next to `Ket.Integrations.Kind`:

    * `account/2`: the account the credentials reach (a JSON map), also the kind's `test/2`;
    * `rules/1` (the install's config): what the vendor takes, checked before anything is sent: `access_code`
      `{regex, what it must be}` or nil (none), `embedded` true or why not, `unique_emails` when the vendor tells signers
      apart by email only;
    * `create_envelope/3`: sends a `t:request/0`; `{:ok, %{external_id, signers}}` with the vendor's id of each signer by
      Ket's (`lgs_`);
    * `status/3`: `{:ok, t:state/0}`;
    * `download/3`: the final PDF and, when the vendor has one, its certificate: `{:ok, %{pdf, certificate}}`;
    * `void/4` with a reason, `remind/4` with the signers to mail again (`%{id, name, email}`);
    * `signing_url/4`: where one signer of an `embedded` envelope signs: `{:ok, %{url, expires_at, client_id}}`;
    * `event/3`: the vendor ids a verified callback is about, `:all` when it does not say. The payload is never read for
      state: every callback leads to a `status/3`.

  Boxes arrive in points from the top left of the page as it is seen, the way all four vendors count. They take
  coordinates, so nothing (anchor text, text tags) has to be written into the PDF whose hash is on record.

  HTTP goes through `Ket.Integrations.AdSpend.request/4`. A create is never repeated blindly: `create_envelope/3` here
  answers `{:retry, message}` when the vendor certainly made nothing, `{:unsure, message}` when it may have.
  `config :ket, #{inspect(__MODULE__)}, base_urls: %{service => url}, allow_hosts: [...], tries: n` points the kinds at a
  fake (`Ket.Test.FakeESign`).
  """
  alias Ket.Integrations
  alias Ket.Integrations.AdSpend
  alias Ket.Integrations.Kinds.ESign.{Documenso, DocuSign, DropboxSign, OpenSign}

  @type install :: Ket.Integrations.Kind.install()
  @type signer :: %{
          ref: String.t(),
          order: pos_integer(),
          name: String.t(),
          email: String.t(),
          title: String.t() | nil,
          access_code: String.t() | nil
        }
  @type field :: %{
          signer: String.t(),
          kind: String.t(),
          key: String.t(),
          label: String.t() | nil,
          required: boolean(),
          page: pos_integer(),
          x: number(),
          y: number(),
          w: number(),
          h: number()
        }
  @type request :: %{
          ref: String.t(),
          title: String.t(),
          filename: String.t(),
          message: String.t() | nil,
          locale: String.t(),
          order: String.t(),
          expiry_days: pos_integer(),
          embedded: boolean(),
          return_url: String.t() | nil,
          webhook_url: String.t() | nil,
          pdf: binary(),
          pages: [%{w: number(), h: number()}],
          signers: [signer()],
          copies: [%{name: String.t(), email: String.t()}],
          fields: [field()]
        }
  @type state :: %{
          status: String.t(),
          reason: String.t() | nil,
          signers: [
            %{
              id: String.t(),
              status: String.t(),
              opened_at: String.t() | nil,
              signed_at: String.t() | nil,
              declined_at: String.t() | nil,
              reason: String.t() | nil
            }
          ]
        }

  @callback account(install(), keyword()) :: {:ok, map()} | {:error, String.t()}
  @callback rules(map()) :: map()
  @callback create_envelope(install(), request(), keyword()) ::
              {:ok, %{external_id: String.t(), signers: %{String.t() => String.t()}}}
              | {:error | :retry, String.t()}
  @callback status(install(), String.t(), keyword()) :: {:ok, state()} | {:error, String.t()}
  @callback download(install(), String.t(), keyword()) ::
              {:ok, %{pdf: binary(), certificate: binary() | nil}} | {:error, String.t()}
  @callback void(install(), String.t(), String.t(), keyword()) :: :ok | {:error, String.t()}
  @callback remind(install(), String.t(), [map()], keyword()) :: :ok | {:error, String.t()}
  @callback signing_url(install(), String.t(), map(), keyword()) ::
              {:ok, map()} | {:error, String.t()}
  @callback event(install(), map(), keyword()) ::
              {:ok, [String.t()] | :all} | {:error, String.t()}

  @kinds %{
    "docusign" => DocuSign,
    "dropbox_sign" => DropboxSign,
    "documenso" => Documenso,
    "opensign" => OpenSign
  }
  @capability "esign"

  @base %{
    "docusign_demo" => "https://account-d.docusign.com",
    "docusign_production" => "https://account.docusign.com",
    "dropbox_sign" => "https://api.hellosign.com/v3",
    "documenso" => "https://app.documenso.com",
    "opensign" => "https://app.opensignlabs.com/api/v1.2"
  }

  @doc "The e-sign kinds, key → module."
  @spec kinds() :: %{String.t() => module()}
  def kinds, do: @kinds

  @doc "The capability an install must provide to sign documents."
  def capability, do: @capability

  @doc "The name of a kind for people, e.g. `DocuSign`."
  @spec title(String.t()) :: String.t()
  def title(kind), do: if(mod = @kinds[kind], do: mod.meta().title, else: kind)

  # --- calls (errors masked, raises are the call's failure) ----------------------------------------------------------

  @doc "`rules/1` of `kind` for an install's config."
  @spec rules(String.t(), map()) :: map()
  def rules(kind, config), do: @kinds[kind].rules(config)

  @doc "`create_envelope/3` of `inst`'s kind, with what is known after a failure (see the moduledoc)."
  @spec create_envelope(install(), request(), keyword()) ::
          {:ok, %{external_id: String.t(), signers: map()}}
          | {:error | :retry | :unsure, String.t()}
  def create_envelope(inst, request, opts \\ []) do
    case call(inst, :create_envelope, [request, opts]) do
      {:ok, %{external_id: id}} = ok when is_binary(id) and id != "" -> ok
      {:ok, _} -> {:unsure, "#{title(inst.kind)} did not name the envelope it made"}
      {:error, message} -> {after_failure(message), message}
      {:retry, message} -> {:retry, Integrations.mask_credentials(message, inst.credentials)}
    end
  end

  @doc """
  For a step of `create_envelope/3` before the one that makes the envelope: its failure made nothing, so an unavailable
  vendor is only a reason to try again.
  """
  def before_create({:error, message}),
    do: {if(after_failure(message) == :error, do: :error, else: :retry), message}

  def before_create(ok), do: ok

  # the message formats of `Ket.Integrations.AdSpend.request/4`
  defp after_failure("HTTP 429" <> _), do: :retry
  defp after_failure("HTTP 5" <> _), do: :unsure
  defp after_failure("request failed: :timeout" <> _), do: :unsure
  defp after_failure("request failed: :closed" <> _), do: :unsure
  defp after_failure("request failed: " <> _), do: :retry
  defp after_failure("the integration " <> _), do: :unsure
  defp after_failure(_), do: :error

  def status(inst, id, opts \\ []), do: call(inst, :status, [id, opts])
  def void(inst, id, reason, opts \\ []), do: call(inst, :void, [id, reason, opts])
  def remind(inst, id, signers, opts \\ []), do: call(inst, :remind, [id, signers, opts])
  def signing_url(inst, id, signer, opts \\ []), do: call(inst, :signing_url, [id, signer, opts])
  def event(inst, request, opts \\ []), do: call(inst, :event, [request, opts])

  @doc "`download/3` of `inst`'s kind; anything but a PDF is an error."
  @spec download(install(), String.t(), keyword()) ::
          {:ok, %{pdf: binary(), certificate: binary() | nil}} | {:error, String.t()}
  def download(inst, id, opts \\ []) do
    with {:ok, %{pdf: pdf} = files} <- call(inst, :download, [id, opts]) do
      cond do
        not pdf?(pdf) -> {:error, "#{title(inst.kind)} returned no PDF for the signed document"}
        pdf?(files.certificate) -> {:ok, files}
        true -> {:ok, %{files | certificate: nil}}
      end
    end
  end

  defp pdf?(bin), do: is_binary(bin) and String.starts_with?(bin, "%PDF-")

  defp call(inst, fun, args) do
    case @kinds[inst.kind] do
      nil -> {:error, "#{inst.kind} is not an e-signature integration"}
      mod -> Integrations.guarded(inst, fn -> apply(mod, fun, [inst | args]) end)
    end
  end

  # --- the Kind callbacks the kinds share ------------------------------------------------------------

  # Ket.Legal depends on Ket.Integrations, so it is named at run time (no compile-time cycle)
  @doc "The kinds' `receive/3`: a verified callback (`Ket.Legal.Provider.receive/3`)."
  def receive(inst, request, opts),
    do: Module.concat(["Ket", "Legal", "Provider"]).receive(inst, request, opts)

  @doc """
  The kinds' `health/2`: the account answers, and the vendor's last callback was accepted. Refused callbacks only delay
  news (open envelopes are read every hour), so they make the install `degraded`, not `failing`.
  """
  def health(inst) do
    with {:ok, _} <- call(inst, :account, [[]]), do: callbacks(inst)
  end

  defp callbacks(inst) do
    target = Map.take(inst, [:org_id, :project_id, :env_id])

    with {:ok, i} <- Integrations.get(target, inst.id),
         [%{status: :rejected, reason: reason}] <- Integrations.inbound_deliveries(i, 1) do
      {:degraded,
       "the last webhook was refused (#{reason}): #{@kinds[inst.kind].webhook_help()}. Until then Ket reads open " <>
         "envelopes every hour"}
    else
      _ -> :ok
    end
  end

  @doc "How to put the webhook of this kind right, for a health message."
  @callback webhook_help() :: String.t()

  @doc "The public URL of `inst`'s inbound endpoint, nil without `KET_PUBLIC_URL` over https."
  @spec webhook_url(install()) :: String.t() | nil
  def webhook_url(inst) do
    with {:ok, i} <- Integrations.get(Map.take(inst, [:org_id, :project_id, :env_id]), inst.id),
         %{} = e <- Integrations.inbound(i),
         "https://" <> _ = url <- Ket.Webhooks.incoming_url(e) do
      url
    else
      _ -> nil
    end
  end

  # --- HTTP and values for the kinds ----------------------------------------------------------------------------------

  @doc "The base URL of `service`."
  @spec base(String.t()) :: String.t()
  def base(service), do: (config()[:base_urls] || %{})[service] || Map.fetch!(@base, service)

  @doc "An install's own API URL (self-hosted vendors), else the base of `service`; no trailing slash."
  def api_url(inst, service) do
    case inst.config["api_url"] do
      url when is_binary(url) and url != "" -> String.trim_trailing(url, "/")
      _ -> base(service)
    end
  end

  @doc "The hosts a fake may use although they are private (`allow_hosts`)."
  def allow_hosts, do: config()[:allow_hosts] || []

  @doc """
  One HTTP call: `{:ok, body}` (decoded when it is JSON) or `{:error, message}` starting with `HTTP <status>`. A GET is
  tried again on 429 and 5xx, anything else is sent once: these calls make envelopes and mail people. `install:` an
  install whose own `api_url` may be on a private network; a file URL the vendor names may be there on that host only.
  """
  @spec request(String.t(), String.t(), [{String.t(), String.t()}], keyword()) ::
          {:ok, term()} | {:error, String.t()}
  def request(method, url, headers, opts \\ []) do
    tries = if method == "GET", do: config()[:tries] || 3, else: 1
    {inst, opts} = Keyword.pop(opts, :install)
    defaults = [allow_hosts: allow_hosts(), tries: tries, allow_private: own_host?(inst, url)]

    case AdSpend.request(method, url, headers, Keyword.merge(defaults, opts)) do
      {:ok, %{body: body}} -> {:ok, body}
      {:error, "request failed: {:blocked" <> _} -> {:error, blocked(url)}
      error -> error
    end
  end

  defp own_host?(%{config: %{"api_url" => own}}, url) when is_binary(own) and is_binary(url) do
    host = host(own)
    host != "" and host == host(url)
  end

  defp own_host?(_inst, _url), do: false

  defp host(url) do
    case URI.new(url) do
      {:ok, %{host: host}} when is_binary(host) -> String.downcase(host)
      _ -> ""
    end
  end

  # keeps the prefix `after_failure/1` knows
  defp blocked(url),
    do:
      "request failed: the address of #{host(url)} is private or reserved. Ket opens private addresses only on the " <>
        "host of api_url, and never localhost: set api_url to an address Ket can reach, and let the service give out " <>
        "its files on that host"

  defp config, do: Application.get_env(:ket, __MODULE__, [])

  @doc "`{content_type, iodata}` of a multipart form: `{name, value}` and `{name, filename, type, data}` parts."
  @spec multipart([tuple()]) :: {String.t(), iodata()}
  def multipart(parts) do
    boundary = "ket-" <> Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    body =
      for part <- parts do
        ["--", boundary, "\r\ncontent-disposition: form-data; ", part(part), "\r\n"]
      end

    {"multipart/form-data; boundary=" <> boundary, [body, "--", boundary, "--\r\n"]}
  end

  defp part({name, value}), do: [~s(name="#{name}"\r\n\r\n), to_string(value)]

  defp part({name, filename, type, data}),
    do: [~s(name="#{name}"; filename="#{plain(filename)}"\r\ncontent-type: #{type}\r\n\r\n), data]

  defp plain(s), do: String.replace(s, ~r/[^A-Za-z0-9._-]/, "_")

  @doc """
  The vendor's id of each signer by Ket's: `entries` are the vendor's, in its order; signers who share an address get
  theirs in the order they were sent.
  """
  @spec by_email([signer()], [map()], (map() -> term()), (map() -> term())) :: map()
  def by_email(signers, entries, email, id) do
    {found, _} =
      Enum.reduce(signers, {%{}, entries}, fn s, {acc, left} ->
        case Enum.find_index(left, &same?(email.(&1), s.email)) do
          nil ->
            {acc, left}

          i ->
            {entry, left} = List.pop_at(left, i)
            {Map.put(acc, s.ref, to_string(id.(entry))), left}
        end
      end)

    found
  end

  defp same?(a, b) when is_binary(a) and is_binary(b),
    do: String.downcase(a) == String.downcase(b)

  defp same?(_, _), do: false

  @doc "A timestamp of a vendor (ISO 8601 or unix seconds) as ISO 8601 UTC, or nil."
  defdelegate iso(value), to: Ket.Integrations.Forms

  @doc "At most `n` characters on one line."
  def line(text, n), do: text |> String.replace(~r/\s+/u, " ") |> String.slice(0, n)

  @doc "The JSON body of a callback, nil when it is something else (also the empty body of one that was too large)."
  def json(%{body: body}) do
    case Jason.decode(body) do
      {:ok, %{} = m} -> m
      _ -> nil
    end
  end

  @doc "The schema of an install's own API address."
  def api_url_schema(description),
    do: %{
      "type" => "string",
      "format" => "uri",
      "maxLength" => 2048,
      "title" => "API URL",
      "description" => description
    }

  @doc "The schema of a credential."
  def secret_schema(title, description \\ nil, extra \\ %{}) do
    %{"type" => "string", "maxLength" => 512, "writeOnly" => true, "title" => title}
    |> then(&if description, do: Map.put(&1, "description", description), else: &1)
    |> Map.merge(extra)
  end
end
