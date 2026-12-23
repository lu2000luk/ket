defmodule Ket.Legal.Signing do
  @moduledoc """
  The signer's side of an envelope (22 §14.1-§14.4). `open/1` finds a signer by their link token; `gate/2` says what
  the visitor may see now: the link proves the mailbox, a member's access code and the emailed code come before the
  document shows, and wrong codes are counted before they are compared, so parallel tries cannot pass the limit.

  `sign/4` and `decline/4` take the signature or the refusal, once, whatever arrives twice. Every step is a row of the
  signing trail. A member signs with `countersign/4` (the Op asks for their password again); `auto/2` signs with a
  stored signature in the completion job.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Error, Repo}

  alias Ket.Legal.{
    Authorities,
    Documents,
    Envelope,
    Envelopes,
    Event,
    Jobs,
    Render,
    Sealed,
    Settings,
    Signature,
    Signer,
    SignText,
    SignTokens,
    Trail
  }

  @resend_s 30
  @seen_s 3_600

  @type view :: %{
          signer: Signer.t(),
          envelope: Envelope.t(),
          document: Ket.Legal.Document.t(),
          version: Ket.Legal.DocumentVersion.t(),
          settings: Settings.t(),
          options: map(),
          company: String.t()
        }
  @type client :: %{
          optional(:ip) => String.t() | nil,
          optional(:user_agent) => String.t() | nil,
          optional(:browser) => String.t() | nil,
          optional(:country) => String.t() | nil
        }

  # --- who and what -------------------------------------------------------------------------------------------------

  @doc "The signer of a link token with everything their page shows."
  @spec open(String.t()) :: {:ok, view()} | :error | {:error, Error.t()}
  def open(token) do
    with {:ok, id, hash} <- SignTokens.open(token),
         %Signer{} = s <- Repo.get(Signer, id),
         true <- SignTokens.same?(hash, s.token_hash) do
      view(s)
    else
      _ -> :error
    end
  end

  defp view(s) do
    e = Repo.get!(Envelope, s.envelope_id)

    with {:ok, data} <- Sealed.open(s),
         {:ok, d, v} <- Envelopes.subject(e) do
      settings = Documents.settings(e.project_id)

      {:ok,
       %{
         signer: %{s | data: data},
         envelope: e,
         document: d,
         version: v,
         settings: settings,
         options: Settings.signing(settings),
         company: Envelopes.company(settings)
       }}
    end
  end

  @doc """
  What a visitor who `passed` some checks gets: `:access` or `:code` (a check comes first), `:sign`, `:signed`,
  `:complete`, `:declined`, `:waiting` or `{:closed, status}`. Whether something is finished shows only after the
  checks: it is the document's state, not the link holder's.
  """
  @spec gate(view(), [String.t()]) :: atom() | {:closed, String.t()}
  def gate(%{signer: s, envelope: e}, passed) do
    cond do
      s.access_hash && "access" not in passed -> :access
      s.verification == "link_and_code" and "code" not in passed and e.status != "voided" -> :code
      true -> state(s, e)
    end
  end

  defp state(s, e) do
    cond do
      e.status == "completed" -> :complete
      s.status == "declined" -> :declined
      not Envelope.open?(e) -> {:closed, e.status}
      overdue?(e) and s.status != "signed" -> {:closed, "expired"}
      s.status == "signed" -> :signed
      s.status in Signer.asked() -> :sign
      true -> :waiting
    end
  end

  # the hourly sweep closes it; until then it is only closed to signers
  defp overdue?(e), do: e.expires_at && DateTime.before?(e.expires_at, DateTime.utc_now())

  # --- checks -------------------------------------------------------------------------------------------------------

  @doc "Records that the link was opened, once."
  @spec opened(view(), client()) :: :ok
  def opened(%{signer: %{status: "notified"} = s} = v, client) do
    with {:ok, facts} <- Trail.client(v.envelope.id, client) do
      q = from(x in Signer, where: x.id == ^s.id and x.status == "notified")
      set = [status: "opened", opened_at: DateTime.utc_now()]

      Repo.transact_write(fn -> {:ok, first_open(v, Repo.update_all(q, set: set), facts)} end)
    end

    :ok
  end

  def opened(_v, _client), do: :ok

  defp first_open(v, {1, _}, facts), do: event(v, "opened", facts)
  defp first_open(_v, _, _facts), do: nil

  @doc "Tries the access code: `:ok` or the text key of what is wrong."
  @spec access(view(), term(), client()) :: :ok | {:error, String.t()}
  def access(%{signer: s} = v, code, client) do
    max = v.options["access_attempts"]
    q = from(x in Signer, where: x.id == ^s.id and x.access_attempts < ^max)

    case Repo.update_all(q, inc: [access_attempts: 1]) do
      {1, _} ->
        ok? = SignTokens.same?(SignTokens.hash(:access, s.id, text(code)), s.access_hash)
        # tries are counted, not visits
        if ok?,
          do: Repo.update_all(from(x in Signer, where: x.id == ^s.id), set: [access_attempts: 0])

        checked(v, ok?, "access", client)

      _ ->
        {:error, "err_access_locked"}
    end
  end

  @doc "Has a new code mailed: `:ok` or the text key of why not."
  @spec send_code(view()) :: :ok | {:error, String.t()}
  def send_code(%{signer: s} = v) do
    now = DateTime.utc_now()
    before = DateTime.add(now, -@resend_s)
    max = v.options["codes_max"]

    q =
      from(x in Signer,
        where:
          x.id == ^s.id and x.codes_sent < ^max and
            (is_nil(x.code_sent_at) or x.code_sent_at <= ^before)
      )

    {:ok, result} =
      Repo.transact_write(fn ->
        case Repo.update_all(q, set: [code_sent_at: now], inc: [codes_sent: 1]) do
          {1, _} ->
            event(v, "code_sent", %{})
            Jobs.mail(s.id, "code")
            {:ok, :ok}

          _ ->
            sent = Repo.one(from(x in Signer, where: x.id == ^s.id, select: x.codes_sent))
            {:ok, {:error, if(sent >= max, do: "err_codes_max", else: "err_code_wait")}}
        end
      end)

    result
  end

  @doc "Tries the emailed code: `:ok` or the text key of what is wrong."
  @spec code(view(), term(), client()) :: :ok | {:error, String.t()}
  def code(%{signer: s} = v, code, client) do
    max = v.options["code_attempts"]
    now = DateTime.utc_now()

    live =
      from(x in Signer,
        where: x.id == ^s.id and x.code_attempts < ^max and x.code_expires_at > ^now
      )

    case Repo.update_all(live, inc: [code_attempts: 1]) do
      {1, _} ->
        hash = SignTokens.hash(:code, s.id, text(code))
        stored = Repo.one(from(x in Signer, where: x.id == ^s.id, select: x.code_hash))
        # a code works once: of two requests with the right one, one gets in
        right = from(x in Signer, where: x.id == ^s.id and x.code_hash == ^stored)

        ok? =
          SignTokens.same?(hash, stored) and
            match?(
              {1, _},
              # codes are counted until one arrives, not over the life of the link
              Repo.update_all(right, set: [code_hash: nil, code_expires_at: nil, codes_sent: 0])
            )

        checked(v, ok?, "code", client)

      _ ->
        tries = Repo.one(from(x in Signer, where: x.id == ^s.id, select: x.code_attempts))
        {:error, if(tries >= max, do: "err_code_locked", else: "err_code")}
    end
  end

  # no way in without its row in the trail
  defp checked(v, ok?, method, client) do
    case Trail.client(v.envelope.id, client) do
      {:ok, facts} ->
        {:ok, _} = Repo.transact_write(fn -> {:ok, tried(v, ok?, method, facts)} end)
        if ok?, do: :ok, else: {:error, "err_#{method}"}

      {:error, _} ->
        {:error, "err_unavailable"}
    end
  end

  defp tried(v, true, method, facts) do
    id = v.signer.id
    q = from(x in Signer, where: x.id == ^id and x.status in ["notified", "opened"])
    Repo.update_all(q, set: [status: "verified", verified_at: DateTime.utc_now()])
    event(v, "#{method}_verified", facts)
  end

  defp tried(v, false, method, facts), do: event(v, "#{method}_failed", facts)

  defp text(s) when is_binary(s), do: String.slice(s, 0, 100)
  defp text(_), do: ""

  # one row of the trail about this signer, in the caller's transaction
  defp event(v, kind, facts, details \\ %{}) do
    Trail.append(v.envelope, %{
      kind: kind,
      actor: v.signer.member_id || v.signer.id,
      signer_id: v.signer.id,
      doc_sha256: v.version.sha256,
      client: facts,
      details: details
    })
  end

  @doc """
  Records that the signer saw the document (`html`, `pdf`) or fetched the signed one (`signed`): once an hour per
  browser and country, so a page that reloads itself does not fill the trail.
  """
  @spec seen(view(), String.t(), client()) :: :ok
  def seen(v, what, client) do
    kind = if what == "signed", do: "downloaded", else: "viewed_page"

    details =
      if what == "signed",
        do: %{},
        else: %{"format" => what, "pages" => v.version.pages || "all"}

    with false <- seen?(v, kind, details, client),
         {:ok, facts} <- Trail.client(v.envelope.id, client) do
      Repo.transact_write(fn -> {:ok, event(v, kind, facts, details)} end)
    end

    :ok
  end

  defp seen?(v, kind, details, client) do
    since = DateTime.add(DateTime.utc_now(), -@seen_s)

    from(x in Event,
      where: x.envelope_id == ^v.envelope.id and x.signer_id == ^v.signer.id,
      where: x.kind == ^kind and x.inserted_at > ^since,
      select: x.details
    )
    |> same(:browser, client[:browser])
    |> same(:country, client[:country])
    |> Repo.all()
    |> Enum.member?(details)
  end

  defp same(q, field, nil), do: where(q, [x], is_nil(field(x, ^field)))
  defp same(q, field, value), do: where(q, [x], field(x, ^field) == ^value)

  # --- sign and decline --------------------------------------------------------------------------------------------

  @doc "The fields of this signer in reading order."
  def fields(%{envelope: e, signer: s}), do: Enum.filter(e.fields, &(&1["signer"] == s.id))

  def initials?(v), do: Enum.any?(fields(v), &(&1["kind"] == "initials"))
  def texts(v), do: Enum.filter(fields(v), &(&1["kind"] == "text"))

  @doc "The consent text a signer agrees to, as Markdown (22 §14.3)."
  @spec disclosure(view()) :: String.t()
  def disclosure(v) do
    locale = v.envelope.locale
    own = v.options["disclosure"]

    SignText.fill(own[locale] || own["en"] || SignText.t(locale, "disclosure"), %{
      "contact" => contact(v)
    })
  end

  defp contact(v),
    do:
      v.options["contact"] || v.settings.company["privacy_email"] || v.settings.company["email"] ||
        v.company

  @doc """
  Takes a signature: `params` as `Ket.Legal.Signature.build/2` with `consent` (`true` or `"1"`), `sha256` (the document
  the signer read, when a page sent it) and `fields` (texts by field key). `{:ok, envelope}`, `{:invalid, errors}` (text
  keys by field) or an error; a second signature is a `conflict`.
  """
  @spec sign(view(), map(), client(), map()) ::
          {:ok, Envelope.t()} | {:invalid, map()} | {:error, Error.t()}
  def sign(v, params, client, details \\ %{}) do
    signature = Signature.build(params, initials?(v))
    {values, missing} = values(v, params["fields"])

    errors =
      missing
      |> put_error(params["consent"] not in [true, "1", "on"], "consent", "err_consent")
      |> put_error(params["sha256"] not in [nil, v.version.sha256], "form", "err_changed")
      |> then(fn errors ->
        case signature do
          {:error, {field, key}} -> Map.put(errors, field, key)
          _ -> errors
        end
      end)

    if errors == %{} do
      {:ok, sig} = signature
      record(v, sig, values, client, details)
    else
      {:invalid, errors}
    end
  end

  defp put_error(errors, true, field, key), do: Map.put(errors, field, key)
  defp put_error(errors, _, _field, _key), do: errors

  defp values(v, given) do
    given = if is_map(given), do: given, else: %{}

    Enum.reduce(texts(v), {%{}, %{}}, fn f, {values, errors} ->
      key = f["key"]
      text = given[key] |> text300() |> String.trim()

      cond do
        text != "" -> {Map.put(values, key, text), errors}
        f["required"] -> {values, Map.put(errors, key, "err_required")}
        true -> {values, errors}
      end
    end)
  end

  defp text300(s) when is_binary(s),
    do: s |> String.replace(~r/[\p{C}\s]+/u, " ") |> String.slice(0, 300)

  defp text300(_), do: ""

  defp record(%{signer: s, envelope: e} = v, sig, values, client, details) do
    now = DateTime.utc_now()

    data =
      Map.merge(s.data, %{
        "signature" => sig,
        "values" => values,
        "ip" => client[:ip],
        "user_agent" => Trail.agent(client[:user_agent])
      })

    with {:ok, sealed} <- Sealed.seal(data, s.id),
         {:ok, facts} <- Trail.client(e.id, client) do
      set = [
        status: "signed",
        sealed: sealed.sealed,
        kid: sealed.kid,
        signature_kind: sig["kind"],
        browser: client[:browser],
        country: client[:country],
        consented_at: now,
        signed_at: now,
        next_reminder_at: nil,
        updated_at: now
      ]

      consent = %{"locale" => e.locale, "text_sha256" => Render.sha256(disclosure(v))}

      rows = [
        {"consented", Map.merge(details, consent)},
        {"signed", Map.put(details, "signature", sig["kind"])}
        | if(s.auto, do: [{"countersigned_auto", by_setting(s)}], else: [])
      ]

      Repo.transact_write(fn -> signed(v, set, rows, facts) end)
    end
  end

  # who allowed the machine to sign, and where (22 §16.4)
  defp by_setting(s),
    do: %{"member" => s.member_id, "setting" => "legal_settings.set_signature auto_countersign"}

  # the envelope row first: of two last signers the second one sees the first one's signature
  defp signed(%{signer: s, envelope: e} = v, set, rows, facts) do
    from = if s.auto, do: ["waiting"], else: Signer.asked()

    with :ok <- progress(e, s, set[:signed_at]), :ok <- change(s, from, set) do
      for {kind, details} <- rows, do: event(v, kind, facts, details)
      s.auto || Envelopes.advance(e, v.version.sha256)
      {:ok, Repo.get!(Envelope, e.id)}
    end
  end

  # what arrives twice counts once
  defp change(s, from, set) do
    case Repo.update_all(from(x in Signer, where: x.id == ^s.id and x.status in ^from), set: set) do
      {1, _} -> :ok
      _ -> {:error, already(s)}
    end
  end

  # an `auto` signer signs after everybody else, whatever the time then is
  defp progress(e, s, now) do
    q = from(x in Envelope, where: x.id == ^e.id and x.status in ["sent", "in_progress"])
    q = if s.auto, do: q, else: from(x in q, where: x.expires_at > ^now)

    case Repo.update_all(q, set: [status: "in_progress", updated_at: now]) do
      {1, _} -> :ok
      _ -> {:error, Error.new(:conflict, "the envelope is closed: nobody can sign it any more")}
    end
  end

  defp already(s) do
    case Repo.get(Signer, s.id) do
      %{status: "waiting"} -> Error.new(:conflict, "it is not this signer's turn yet")
      now -> Error.new(:conflict, "this signer has #{(now && now.status) || "gone"} already")
    end
  end

  @doc "Takes a refusal: it ends the envelope for everybody."
  @spec decline(view(), term(), client()) :: {:ok, Envelope.t()} | {:error, Error.t()}
  def decline(%{signer: s, envelope: e} = v, reason, client) do
    now = DateTime.utc_now()

    data =
      Map.put(
        s.data,
        "reason",
        if(is_binary(reason), do: reason |> String.trim() |> String.slice(0, 1000))
      )

    with {:ok, sealed} <- Sealed.seal(data, s.id),
         {:ok, facts} <- Trail.client(e.id, client) do
      set = [
        status: "declined",
        sealed: sealed.sealed,
        kid: sealed.kid,
        declined_at: now,
        updated_at: now
      ]

      Repo.transact_write(fn -> declined(v, set, facts) end)
    end
  end

  defp declined(%{signer: s, envelope: e} = v, set, facts) do
    with {:ok, closed} <- Envelopes.close(e, ~w(sent in_progress), "declined"),
         :ok <- change(s, Signer.asked(), set),
         {:ok, _} <- Documents.move(v.document, ["out_for_signature"], "declined") do
      event(v, "declined", facts)
      Envelopes.mail_asked(e, "declined", s.id)
      Envelopes.tell_sender(e, "declined")
      Envelopes.announce("legal_document.declined", closed)
      {:ok, closed}
    end
  end

  # --- members ------------------------------------------------------------------------------------------------------

  @doc """
  A member's own signature on an envelope that waits for it. `params` as `sign/4`; `kind` `stored` uses the one they
  stored.
  """
  @spec countersign(Envelope.t(), String.t(), map(), client()) ::
          {:ok, Envelope.t()} | {:invalid, map()} | {:error, Error.t()}
  def countersign(e, member_id, params, client) do
    settings = Documents.settings(e.project_id)

    mine =
      Repo.one(
        from(s in Signer,
          where: s.envelope_id == ^e.id and s.member_id == ^member_id,
          limit: 1,
          order_by: fragment("CASE WHEN status = 'signed' THEN 1 ELSE 0 END")
        )
      )

    with :ok <- authority(settings, member_id),
         %Signer{} <-
           mine || {:error, Error.new(:forbidden, "you are not a signer of this envelope")},
         {:ok, v} <- view(mine),
         {:ok, params} <- stored(params, settings, member_id),
         do: sign(v, params, client, %{"step_up" => true})
  end

  defp authority(settings, id) do
    if Authorities.member?(settings, id),
      do: :ok,
      else:
        {:error,
         Error.new(
           :forbidden,
           "you are not a signing authority of this project with access to it: a member with legal:admin adds you with " <>
             "legal_settings.update signing_authorities"
         )}
  end

  defp stored(%{"kind" => "stored"} = params, settings, id) do
    case Authorities.signature(settings, id) do
      {:ok, %{} = sig} ->
        {:ok,
         params |> Map.merge(sig) |> Map.put("initials", params["initials"] || sig["initials"])}

      {:ok, nil} ->
        {:error,
         Error.new(
           :conflict,
           "you have no stored signature: draw or type one, or store it with legal_settings.set_signature"
         )}

      error ->
        error
    end
  end

  defp stored(params, _settings, _id), do: {:ok, params}

  @doc """
  Signs for an `auto` signer with their stored signature. `:asked` when they withdrew it: they are asked like anybody
  else. `{:blocked, why}` when they may no longer sign at all (they left, were disabled or are no longer an authority):
  nothing is signed in their name, and there is nobody to ask.
  """
  @spec auto(Envelope.t(), Signer.t()) ::
          {:ok, Envelope.t()}
          | :asked
          | {:blocked, String.t()}
          | {:invalid, map()}
          | {:error, Error.t()}
  def auto(e, s) do
    settings = Documents.settings(e.project_id)

    with true <- Authorities.member?(settings, s.member_id),
         {:ok, sig} <- Authorities.signature(settings, s.member_id),
         {:ok, v} <- view(s) do
      if sig["auto"] == true, do: sign_stored(v, sig), else: ask(v)
    else
      false ->
        {:blocked,
         "#{s.member_id} may no longer sign: they are disabled, have no access to the project or are not in " <>
           "signing_authorities. Give that back (members, legal_settings.update) and Ket signs within the hour, or void " <>
           "the envelope (legal_envelopes.void) and send the document with another signer"}

      error ->
        error
    end
  end

  # nobody types here: initials come from the name, and no text field is theirs
  defp sign_stored(v, sig) do
    initials = sig["initials"] || Signature.initials(sig["name"])
    sign(v, Map.merge(sig, %{"consent" => true, "initials" => initials}), %{}, %{"auto" => true})
  end

  defp ask(v) do
    Repo.transact_write(fn ->
      {:ok, Envelopes.ask(v.envelope, v.signer, v.version.sha256)}
    end)

    :asked
  end
end
