defmodule Ket.Legal.Completion do
  @moduledoc """
  What happens after the last signature (22 §14.1 step 4, §14.5): members who allowed it sign with their stored
  signature, the signatures are stamped into the PDF with the certificate of completion, the project's seal signs the
  file, it is stored encrypted beside the original, and one transaction completes the envelope: the document is
  `signed`, the trail gets its last row, the audit log the file's hash and the trail's, and everybody their mail.

  An envelope signed at an e-sign vendor (#427) comes with its final PDF: `provider/3` stores it and ends the envelope the
  same way.

  Runs in a job that may run again at any point: nothing is visible before that transaction, and a second run of a
  completed envelope does nothing.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Audit, Error, Repo, Storage, Tenancy}
  alias Ket.DataRequests.Mail

  alias Ket.Legal.{
    Authorities,
    Documents,
    Envelope,
    Envelopes,
    Jobs,
    Render,
    Seal,
    Sealed,
    Signature,
    Signer,
    Signing,
    SignText,
    Trail
  }

  @doc "Completes envelope `id` when everybody has signed. `:ok`, or `{:error, message}` to try again."
  @spec run(String.t()) :: :ok | {:error, String.t()}
  def run(id) do
    with %Envelope{provider: "ket"} = e <- Repo.get(Envelope, id),
         true <- Envelope.open?(e),
         :ok <- autos(e),
         {:ok, signers} <- Envelopes.signers_of(e),
         true <- Enum.all?(signers, &(&1.role == "cc" or &1.status == "signed")),
         {:ok, built} <- build(Repo.get!(Envelope, id), signers) do
      finish(built)
    else
      {:error, %Error{message: m}} -> failed(id, m)
      {:blocked, why} -> blocked(id, why)
      _ -> :ok
    end
  end

  # shown on the envelope until a later try works
  defp failed(id, message) do
    message = String.slice(message, 0, 500)
    Repo.update_all(from(e in Envelope, where: e.id == ^id), set: [error: message])
    {:error, message}
  end

  # a person has to act, so no retries: the hourly sweep looks again. One mail per reason, whoever runs this.
  defp blocked(id, why) do
    q = from(e in Envelope, where: e.id == ^id and (is_nil(e.error) or e.error != ^why))

    {:ok, _} =
      Repo.transact_write(fn ->
        with {1, _} <- Repo.update_all(q, set: [error: why]),
             do: Envelopes.tell_blocked(Repo.get!(Envelope, id))

        {:ok, :done}
      end)

    :ok
  end

  defp autos(e) do
    from(s in Signer,
      where: s.envelope_id == ^e.id and s.auto and s.status == "waiting",
      order_by: s.position
    )
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn s, :ok ->
      case Signing.auto(e, s) do
        {:ok, _} ->
          {:cont, :ok}

        stop when stop == :asked or elem(stop, 0) == :blocked ->
          {:halt, stop}

        {:invalid, _} ->
          {:halt,
           {:error,
            Error.new(
              :conflict,
              "the stored signature of #{s.member_id} cannot be used: store it again"
            )}}

        error ->
          {:halt, error}
      end
    end)
  end

  # --- the file -----------------------------------------------------------------------------------------------------

  defp build(e, signers) do
    {:ok, d, v} = Envelopes.subject(e)
    settings = Documents.settings(e.project_id)
    now = DateTime.utc_now()

    id =
      :sha256
      |> :crypto.hash("#{e.id}:#{e.trail_hash}")
      |> Base.encode16(case: :lower)
      |> binary_part(0, 32)

    with {:ok, pdf} <- Documents.pdf(v),
         :ok <- same_file(pdf, v),
         {:ok, seal} <- Authorities.seal(settings),
         # an expired certificate would make readers warn about a good document
         seal = if(Seal.valid?(settings.seal), do: seal),
         input = %{
           id: id,
           stamps: stamps(e, signers),
           marks:
             for(
               s <- signers,
               sig = s.data["signature"],
               into: %{},
               do: {s.id, Signature.mark(sig, "signature")}
             ),
           certificate: certificate(e, d, v, signers, settings, id, now)
         },
         input =
           if(seal, do: Map.put(input, :seal, placeholder(seal, settings, now)), else: input),
         {:ok, out} <- Render.stamp(pdf, input) do
      final = seal(pdf <> out.update, out.contents, seal)
      details = %{"seal" => seal != nil}
      stored(%{envelope: e, document: d, version: v, signers: signers, at: now}, final, details)
    end
  end

  defp stored(%{envelope: e} = b, final, details) do
    org_id = Tenancy.get_project(e.project_id).org_id

    with {:ok, key} <- put(b, org_id, "signed", final) do
      {:ok,
       Map.merge(b, %{
         org_id: org_id,
         key: key,
         certificate_key: nil,
         sha256: Render.sha256(final),
         bytes: byte_size(final),
         details: details
       })}
    end
  end

  # a name of its own: of two runs at once the slower one must not replace the file the other one recorded
  defp put(%{envelope: e, document: d, version: v}, org_id, what, file) do
    name = "#{what}-#{e.id}-#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}.pdf"
    key = Enum.join([org_id, e.project_id, "legal", d.id, v.id, name], "/")

    case Storage.put(key, Sealed.seal_file(file, v.body["file_key"], key)) do
      {:ok, _} ->
        {:ok, key}

      {:error, why} ->
        {:error,
         Error.new(
           :unavailable,
           "the signed PDF could not be stored (#{inspect(why)}): check the object storage"
         )}
    end
  end

  @doc """
  Completes an envelope with the files its e-sign vendor returned (`Ket.Integrations.ESign.download/3`): the PDF is hashed
  and stored as it came, the vendor's certificate beside it. The vendor has mailed the signers, so only the sender hears
  of it from Ket.
  """
  @spec provider(Envelope.t(), %{pdf: binary(), certificate: binary() | nil}, String.t()) ::
          :ok | {:error, String.t()}
  def provider(e, files, kind) do
    with {:ok, d, v} <- Envelopes.subject(e),
         b = %{envelope: e, document: d, version: v, signers: [], at: DateTime.utc_now()},
         {:ok, b} <- stored(b, files.pdf, %{"provider" => kind}),
         {:ok, b} <- certificate_file(b, files.certificate) do
      finish(b)
    else
      {:error, %Error{message: m}} -> {:error, m}
    end
  end

  defp certificate_file(b, nil), do: {:ok, b}

  defp certificate_file(b, pdf) do
    case put(b, b.org_id, "certificate", pdf) do
      {:ok, key} ->
        details = Map.put(b.details, "certificate_sha256", Render.sha256(pdf))
        {:ok, %{b | certificate_key: key, details: details}}

      error ->
        Storage.delete(b.key)
        error
    end
  end

  @doc false
  # what people signed is what gets stamped, whatever happened to the storage since
  def same_file(pdf, v) do
    if Render.sha256(pdf) == v.sha256,
      do: :ok,
      else:
        {:error,
         Error.new(
           :conflict,
           "the stored PDF is not the one that was signed (its SHA-256 differs)"
         )}
  end

  defp stamps(e, signers) do
    by_id = Map.new(signers, &{&1.id, &1})

    for f <- e.fields, s = by_id[f["signer"]], sig = s.data["signature"] do
      box = %{page: f["page"], x: f["x"], y: f["y"], w: f["w"], h: f["h"], kind: f["kind"]}

      case f["kind"] do
        "date_signed" ->
          Map.put(box, :text, s.signed_at |> DateTime.to_date() |> Date.to_iso8601())

        "text" ->
          Map.put(box, :text, (s.data["values"] || %{})[f["key"]] || "")

        "signature" ->
          note = "#{sig["name"]} · #{SignText.at(s.signed_at)} · #{s.id}"
          box |> Map.merge(Signature.mark(sig, "signature")) |> Map.put(:note, note)

        "initials" ->
          Map.merge(box, Signature.mark(sig, "initials"))
      end
    end
  end

  defp placeholder(seal, settings, now),
    do: %{
      name: Envelopes.company(settings),
      reason: SignText.t("en", "cert_title"),
      at: Calendar.strftime(now, "D:%Y%m%d%H%M%SZ"),
      size: Seal.size(seal)
    }

  defp seal(pdf, _none, nil), do: pdf

  defp seal(pdf, %{at: at, length: n}, seal) do
    # everything but the digits and their angle brackets
    before = binary_part(pdf, 0, at - 1)
    rest = binary_part(pdf, at + n + 1, byte_size(pdf) - at - n - 1)
    hex = [before, rest] |> Seal.sign(seal) |> Base.encode16(case: :lower)
    true = byte_size(hex) <= n
    IO.iodata_to_binary([before, "<", String.pad_trailing(hex, n, "0"), ">", rest])
  end

  # --- the certificate of completion ---------------------------------------------------------------------------------

  @doc false
  # public for the render tests; `LegalInput` of runtime/render
  def certificate(e, d, v, signers, settings, id, now) do
    t = &SignText.t(e.locale, &1, &2)
    t1 = &SignText.t(e.locale, &1)

    facts = [
      {t1.("cert_document"), "#{d.title} (#{d.number})"},
      {t1.("cert_version"), to_string(v.version)},
      {t1.("cert_envelope"), e.id},
      {t1.("cert_original"), v.sha256},
      {t1.("cert_sent"), SignText.at(e.sent_at)},
      {t1.("cert_completed"), SignText.at(now)},
      {t1.("cert_trail"),
       t.("cert_trail_value", %{"count" => e.trail_seq, "hash" => e.trail_hash})}
    ]

    people = Enum.filter(signers, & &1.data["signature"])

    %{
      title: t1.("cert_title"),
      lang: e.locale,
      paper: settings.paper,
      footer: "#{d.number} · #{e.id}",
      id: id,
      blocks:
        [
          %{t: "h", l: 1, r: [%{s: t1.("cert_title")}]},
          table(facts),
          %{t: "h", l: 2, r: [%{s: t1.("cert_signers")}]}
        ] ++
          Enum.flat_map(people, &person(&1, t1)) ++
          [
            %{
              t: "p",
              r: [%{s: t.("cert_verify", %{"url" => Mail.base() <> "/p/v1/legal/verify"})}]
            }
          ]
    }
  end

  defp person(s, t1) do
    sig = s.data["signature"]
    kind = t1.("cert_kind_" <> sig["kind"])
    check = t1.("check_" <> s.verification)
    check = if s.access_hash, do: "#{check}, #{t1.("check_access")}", else: check

    [
      %{t: "h", l: 3, r: [%{s: sig["name"]}]},
      table([
        {t1.("cert_email"), s.data["email"]},
        {t1.("cert_role"),
         Enum.join(Enum.reject([t1.("role_" <> s.role), s.data["title"]], &is_nil/1), ", ")},
        {t1.("cert_check"), check},
        {t1.("cert_consent"), SignText.at(s.consented_at)},
        {t1.("cert_signed"), SignText.at(s.signed_at)},
        {t1.("cert_kind"), if(s.auto, do: "#{kind}, #{t1.("cert_auto")}", else: kind)},
        {t1.("cert_ip"), s.data["ip"]},
        {t1.("cert_browser"), s.browser}
      ]),
      %{t: "p", r: [%{f: "signature", w: s.id, l: s.id}]}
    ]
  end

  # the first pair is the head row: a table needs one
  defp table(pairs) do
    [{k, v} | rest] = Enum.reject(pairs, fn {_, v} -> v in [nil, ""] end)
    row = fn {k, v} -> [[%{s: k}], [%{s: v}]] end
    %{t: "tb", a: ["l", "l"], h: row.({k, v}), rows: Enum.map(rest, row)}
  end

  # --- the end ------------------------------------------------------------------------------------------------------

  defp finish(b) do
    e = b.envelope

    set = [
      completed_at: b.at,
      final_key: b.key,
      final_sha256: b.sha256,
      final_bytes: b.bytes,
      certificate_key: b.certificate_key,
      error: nil
    ]

    Repo.transact_write(fn ->
      with {:ok, done} <- Envelopes.close(e, ~w(sent in_progress), "completed", set),
           {:ok, _} <-
             Documents.move(b.document, ["out_for_signature"], "signed", b.version.version) do
        last =
          Trail.append(done, %{
            kind: "completed",
            actor: "system",
            doc_sha256: b.version.sha256,
            details: Map.put(b.details, "final_sha256", b.sha256)
          })

        audit(b, last)
        Enum.each(b.signers, &Jobs.mail(&1.id, "completed"))
        Envelopes.tell_sender(e, "completed")
        Envelopes.announce("legal_document.signed", done)
        {:ok, done}
      end
    end)
    |> case do
      {:ok, _} ->
        :ok

      {:error, %Error{} = why} ->
        # voided meanwhile, or another run was faster: no row names this file
        for key <- [b.key, b.certificate_key], key, do: Storage.delete(key)
        if why.code == :conflict, do: :ok, else: {:error, why.message}
    end
  end

  # the chain ends in the instance's own tamper-evident log (22 §14.4)
  defp audit(b, last) do
    {:ok, _} =
      Audit.record(%{
        org_id: b.org_id,
        project_id: b.envelope.project_id,
        actor_kind: "system",
        actor_id: "legal",
        op: "legal_envelopes.completed",
        resource_type: "legal_envelopes",
        resource_id: b.envelope.id,
        changes: %{
          "document_id" => [nil, b.document.id],
          "final_sha256" => [nil, b.sha256],
          "trail_seq" => [nil, last.seq],
          "trail_hash" => [nil, last.hash]
        }
      })
  end
end
