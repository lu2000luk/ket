defmodule Ket.Legal.Provider do
  @moduledoc """
  Envelopes signed at an e-sign vendor (22 §15, #427): `provider` of the envelope is an integration with the capability
  `esign` (`Ket.Integrations.ESign`) instead of `ket`. Ket keeps the envelope, its signers and its trail; the vendor
  mails the signers, shows the document and makes the signed PDF.

  Every call to the vendor is a job (`Ket.Legal.Jobs.Provider`), never part of a database transaction:

    * `create/2` hands the PDF over. The envelope is claimed first (`external_id` = `creating`), so a call that may have
      reached the vendor is never repeated: the envelope ends as `failed` and says where to look;
    * `sync/2` reads the state after a callback (`receive/3`) and every hour, and moves signers and envelope forward,
      never back. Callbacks are only a reason to look: their content is not used;
    * a completed envelope's PDF is downloaded, hashed and stored like one of Ket's own, the vendor's certificate beside
      it (`Ket.Legal.Completion.provider/3`).

  Reminders and expiry follow the envelope's own options (`Ket.Legal.Envelopes.sweep/1`), so they do not depend on what
  a vendor or a plan offers.
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.{Error, Integrations, Repo, Tenancy}
  alias Ket.Integrations.ESign

  alias Ket.Legal.{
    Completion,
    Document,
    Documents,
    Envelope,
    Envelopes,
    Jobs,
    Render,
    Sealed,
    Signer,
    Trail
  }

  @creating "creating"
  @rank %{"waiting" => 0, "notified" => 1, "opened" => 2, "verified" => 2, "signed" => 3}

  # --- choosing -----------------------------------------------------------------------------------------------------

  @doc """
  The provider `ref` names for a document's environment: `{:ok, nil}` for `ket`, else `{:ok, %{id, kind, rules}}` of an
  enabled integration (id or name) that provides `esign`.
  """
  @spec choose(String.t(), String.t() | nil, String.t()) ::
          {:ok, map() | nil} | {:error, Error.t()}
  def choose(_project_id, _env_id, "ket"), do: {:ok, nil}

  def choose(project_id, env_id, ref) do
    with {:ok, i} <- install(project_id, env_id, ref) do
      cond do
        ESign.capability() not in (i.provides || []) ->
          invalid(
            "provider: #{i.name} is a #{i.kind} integration and does not sign documents (provides esign)"
          )

        not i.enabled ->
          invalid(
            "provider: the integration #{i.name} is turned off (integrations.update enabled)"
          )

        true ->
          {:ok, %{id: i.id, kind: i.kind, rules: ESign.rules(i.kind, i.config)}}
      end
    end
  end

  defp install(project_id, env_id, ref) do
    case Integrations.get(target(project_id, env_id), ref) do
      {:ok, i} ->
        {:ok, i}

      _ ->
        invalid(
          "provider: no integration #{inspect(ref)} in the project: use ket, or the id or name of an e-signature " <>
            "integration (integrations.list; default: legal_settings.update esign_provider)"
        )
    end
  end

  defp target(project_id, env_id) do
    project = Tenancy.get_project(project_id)
    %{org_id: project.org_id, project_id: project_id, env_id: env_id}
  end

  defp invalid(message), do: {:error, Error.new(:invalid_input, message)}

  @doc "What the vendor cannot do with this envelope, before anything is stored (`rules/1` of its kind)."
  @spec fits(map(), Envelope.t(), [Signer.t()]) :: :ok | {:error, Error.t()}
  def fits(%{kind: kind, rules: rules}, e, signers) do
    with :ok <- embeds(e, kind, rules.embedded) do
      emails = for s <- signers, s.role != "cc", do: String.downcase(s.data["email"])

      if rules[:unique_emails] == true and emails != Enum.uniq(emails),
        do:
          invalid(
            "signers: #{ESign.title(kind)} tells signers apart by email, give each their own address"
          ),
        else: :ok
    end
  end

  defp embeds(%{embedded: false}, _kind, _rule), do: :ok

  defp embeds(%{return_url: nil}, "docusign", true),
    do: invalid("embedded: DocuSign needs a return_url, where the signer goes afterwards")

  defp embeds(_e, _kind, true), do: :ok

  defp embeds(_e, kind, why),
    do: invalid("embedded: #{ESign.title(kind)} cannot do that yet: #{why}")

  @doc "Whether `code` can be a signer's access code at the vendor."
  @spec access_code(map(), String.t(), pos_integer()) :: :ok | {:error, Error.t()}
  def access_code(%{kind: kind, rules: rules}, code, given) do
    case rules.access_code do
      nil ->
        invalid(
          "signers #{given}: #{ESign.title(kind)} has no access codes, leave access_code out"
        )

      {format, what} ->
        if code =~ format,
          do: :ok,
          else: invalid("signers #{given}: access_code at #{ESign.title(kind)} needs #{what}")
    end
  end

  @doc "The vendor's id of an envelope, nil before it has one."
  def external_id(%Envelope{external_id: @creating}), do: nil
  def external_id(%Envelope{external_id: id}), do: id

  # --- create -------------------------------------------------------------------------------------------------------

  @doc "Sends envelope `id` to its vendor, once. `last?`: there is no further try, so any failure ends it."
  @spec create(String.t(), boolean()) :: :ok | {:error, String.t()}
  def create(id, last?) do
    case Repo.get(Envelope, id) do
      %Envelope{provider: p, status: "sent", external_id: nil} = e when p != "ket" ->
        create_now(e, last?)

      # the node stopped between the claim and the answer
      %Envelope{status: "sent", external_id: @creating} = e ->
        unsure(e, "Ket was stopped while it sent the document")

      _ ->
        :ok
    end
  end

  defp create_now(e, last?) do
    with {:ok, inst} <- inst(e),
         {:ok, request, signers} <- request(e, inst) do
      if claim(e, nil, @creating),
        do: inst |> ESign.create_envelope(request) |> created(e, inst, signers, last?),
        else: :ok
    else
      {:error, %Error{message: m}} -> again(e, m, last?)
    end
  end

  # compare-and-set of the vendor's id
  defp claim(e, from, to) do
    q = from(x in Envelope, where: x.id == ^e.id and x.status == "sent")

    q =
      if from,
        do: where(q, [x], x.external_id == ^from),
        else: where(q, [x], is_nil(x.external_id))

    match?({1, _}, Repo.update_all(q, set: [external_id: to, updated_at: DateTime.utc_now()]))
  end

  defp created({:ok, %{external_id: ext, signers: ids}}, e, inst, signers, _last?) do
    # the access codes were only kept for this call
    sealed = without_codes(signers)
    people = for s <- signers, do: {s.id, ids[s.id], sealed[s.id] || []}

    {:ok, _} =
      Repo.transact_write(fn ->
        if claim(e, @creating, ext),
          do: delivered(e, inst, ext, people),
          else: withdrawn(e, ext)

        {:ok, :done}
      end)

    e = Repo.get!(Envelope, e.id)
    if Envelope.open?(e), do: apply_state(e, inst.kind, %{status: "sent", signers: []})
    :ok
  end

  defp created({:error, message}, e, _inst, _signers, _last?), do: failed(e, message)
  defp created({:unsure, message}, e, _inst, _signers, _last?), do: unsure(e, message)

  defp created({:retry, message}, e, _inst, _signers, last?) do
    claim(e, @creating, nil)
    again(e, message, last?)
  end

  # what is stored of the signers with an access code once it has no use left, by id
  defp without_codes(signers) do
    for %{data: %{"access_code" => _} = data} = s <- signers,
        {:ok, sealed} <- [data |> Map.delete("access_code") |> Sealed.seal(s.id)],
        into: %{},
        do: {s.id, Map.to_list(sealed)}
  end

  defp forget_codes(e) do
    with {:ok, signers} <- Envelopes.signers_of(e) do
      for {id, sealed} <- without_codes(signers),
          do: Repo.update_all(from(x in Signer, where: x.id == ^id), set: sealed)
    end
  end

  defp delivered(e, inst, ext, signers) do
    Repo.update_all(from(x in Envelope, where: x.id == ^e.id), set: [error: nil])

    for {id, theirs, sealed} <- signers do
      set = [{:external_id, theirs} | sealed]
      Repo.update_all(from(x in Signer, where: x.id == ^id), set: set)
    end

    trail(e, "delivered", nil, %{"provider" => inst.kind, "external_id" => ext})
  end

  # voided while the vendor made it: nobody else knows that it exists
  defp withdrawn(e, ext) do
    Repo.update_all(from(x in Envelope, where: x.id == ^e.id), set: [external_id: ext])
    Jobs.provider(e.id, "void")
  end

  defp again(e, message, true), do: failed(e, message)

  defp again(e, message, false) do
    note(e.id, message)
    {:error, message}
  end

  defp unsure(e, message) do
    vendor =
      case Integrations.get(target(e.project_id, nil), e.provider) do
        {:ok, i} -> ESign.title(i.kind)
        _ -> "the provider"
      end

    failed(
      e,
      "it is not known whether #{vendor} has the document (#{message}): look for it there, void it, then send it again"
    )
  end

  defp failed(e, message) do
    {:ok, _} =
      Repo.transact_write(fn ->
        set = [error: String.slice(message, 0, 500), external_id: external_id(e)]

        with {:ok, _} <- Envelopes.close(e, ~w(sent in_progress), "failed", set) do
          Envelopes.reopen(e)
          trail(e, "failed", nil, %{})
          Envelopes.tell_sender(e, "failed")
          # the vendor may still let people sign it, and the access codes have no use left
          Jobs.provider(e.id, "void")
        end

        {:ok, :done}
      end)

    :ok
  end

  # shown on the envelope until a later call works
  defp note(id, message) do
    message = message && String.slice(message, 0, 500)
    Repo.update_all(from(e in Envelope, where: e.id == ^id), set: [error: message])
    message
  end

  # the install as the document's environment has it: an override there applies
  defp inst(e) do
    d = Repo.get!(Document, e.document_id)
    Integrations.resolve(target(e.project_id, Envelopes.mail_env(d)), e.provider)
  end

  defp request(e, inst) do
    {:ok, d, v} = Envelopes.subject(e)

    with {:ok, pdf} <- Documents.pdf(v),
         :ok <- Completion.same_file(pdf, v),
         {:ok, %{pages: pages}} <- Render.info(pdf, ""),
         {:ok, all} <- Envelopes.signers_of(e) do
      {copies, signers} = Enum.split_with(all, &(&1.role == "cc"))

      {:ok,
       %{
         ref: e.id,
         title: "#{d.title} (#{d.number})",
         filename: "#{d.number}.pdf",
         message: e.message,
         locale: e.locale,
         order: e.order,
         expiry_days: e.expiry_days,
         embedded: e.embedded,
         return_url: e.return_url,
         webhook_url: ESign.webhook_url(inst),
         pdf: pdf,
         pages: pages,
         signers: for({s, n} <- Enum.with_index(signers, 1), do: person(s, e, n)),
         copies: for(s <- copies, do: %{name: s.data["name"], email: s.data["email"]}),
         fields: Enum.map(e.fields, &field(&1, pages))
       }, signers}
    end
  end

  defp person(s, e, n) do
    %{
      ref: s.id,
      order: if(e.order == "parallel", do: 1, else: n),
      name: s.data["name"],
      email: s.data["email"],
      title: s.data["title"],
      access_code: s.data["access_code"]
    }
  end

  # from the bottom left corner to the top left one
  defp field(f, pages) do
    page = Enum.at(pages, f["page"] - 1)

    %{
      signer: f["signer"],
      kind: f["kind"],
      key: f["key"] || "#{f["kind"]}-#{f["page"]}-#{round(f["x"])}-#{round(f["y"])}",
      label: f["label"],
      required: f["required"] != false,
      page: f["page"],
      x: f["x"],
      y: max(page.h - f["y"] - f["h"], 0),
      w: f["w"],
      h: f["h"]
    }
  end

  # --- state --------------------------------------------------------------------------------------------------------

  @doc "The kinds' `receive/3`: a verified callback queues a `sync/2` of the envelopes it is about."
  @spec receive(map(), map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def receive(inst, request, _opts) do
    with {:ok, about} <- ESign.event(inst, request) do
      q =
        from(e in Envelope,
          where:
            e.provider == ^inst.id and e.status in ["sent", "in_progress"] and
              not is_nil(e.external_id) and e.external_id != @creating,
          select: e.id
        )

      ids = Repo.all(if about == :all, do: q, else: where(q, [e], e.external_id in ^about))
      Enum.each(ids, &Jobs.provider(&1, "sync"))
      {:ok, %{envelopes: length(ids)}}
    end
  end

  @doc "Queues the hourly look at every open envelope of a vendor, and what a lost job left."
  @spec sweep(DateTime.t()) :: :ok
  def sweep(now) do
    stale = DateTime.add(now, -1, :hour)

    from(e in Envelope, where: e.provider != "ket" and e.status in ["sent", "in_progress"])
    |> Repo.all()
    |> Enum.each(fn e ->
      cond do
        external_id(e) -> Jobs.provider(e.id, "sync")
        DateTime.compare(e.updated_at, stale) != :gt -> Jobs.provider(e.id, "create")
        true -> :ok
      end
    end)
  end

  @doc "Reads the vendor's state of envelope `id` and takes it over; `{:error, message}` to try again."
  @spec sync(String.t(), DateTime.t()) :: :ok | {:error, String.t()}
  def sync(id, now \\ DateTime.utc_now()) do
    with %Envelope{provider: p} = e when p != "ket" <- Repo.get(Envelope, id),
         true <- Envelope.open?(e),
         ext when is_binary(ext) <- external_id(e) do
      case read(e, ext) do
        {:ok, inst, state} ->
          follow(state, apply_state(e, inst.kind, state), inst, ext, now)

        {:error, message} ->
          note(e.id, message)
          # somebody may have signed in time: a vendor that does not answer gets a week
          overdue(e, DateTime.add(now, -7, :day), {:error, message})
      end
    else
      _ -> :ok
    end
  end

  defp follow(state, e, inst, ext, now),
    do: with(:open <- ended(state, e, inst, ext), do: overdue(e, now, :ok))

  defp read(e, ext) do
    with {:ok, inst} <- inst(e),
         {:ok, state} <- ESign.status(inst, ext) do
      {:ok, inst, state}
    else
      {:error, %Error{message: m}} -> {:error, m}
      error -> error
    end
  end

  # Ket ends it at its own time: not every vendor or plan has an expiry
  defp overdue(e, now, result) do
    if DateTime.after?(e.expires_at, now) do
      result
    else
      Envelopes.expire(e)
      :ok
    end
  end

  # how far each signer is, forward only
  defp apply_state(e, kind, state) do
    {:ok, all} = Envelopes.signers_of(e)
    signers = Enum.reject(all, &(&1.role == "cc"))
    theirs = Map.new(state.signers, &{&1.id, &1})
    completed? = state.status == "completed"

    next? = &(e.order == "parallel" or &1.status == "signed")

    {steps, _} =
      Enum.map_reduce(signers, true, fn s, turn? ->
        step = step(s, theirs[s.external_id], turn?, completed?)
        {{s, step}, turn? and next?.(step)}
      end)

    steps =
      steps
      |> Enum.filter(fn {s, step} -> forward?(s.status, step.status) end)
      |> Enum.map(fn {s, step} -> {s, step, reason(s, step)} end)

    signed? = Enum.any?(steps, fn {_, step, _} -> step.status == "signed" end)

    {:ok, _} =
      Repo.transact_write(fn ->
        for {s, step, sealed} <- steps, do: move(e, kind, s, step, sealed)
        if signed?, do: in_progress(e)
        if e.error, do: note(e.id, nil)
        {:ok, :done}
      end)

    Repo.get!(Envelope, e.id)
  end

  defp in_progress(e) do
    q = from(x in Envelope, where: x.id == ^e.id and x.status == "sent")
    Repo.update_all(q, set: [status: "in_progress", updated_at: DateTime.utc_now()])
  end

  # whose turn it is follows from the order: the vendors tell it differently or not at all
  defp step(s, theirs, turn?, completed?) do
    theirs = theirs || %{status: "notified"}

    status =
      cond do
        completed? -> "signed"
        theirs.status in ~w(opened signed declined) -> theirs.status
        turn? -> "notified"
        true -> s.status
      end

    Map.put(theirs, :status, status)
  end

  defp forward?(from, "declined"), do: from not in ~w(signed declined)
  defp forward?(from, to), do: from != "declined" and @rank[to] > @rank[from]

  defp reason(s, %{status: "declined", reason: reason}) when is_binary(reason) do
    {:ok, sealed} =
      s.data |> Map.put("reason", String.slice(reason, 0, 1000)) |> Sealed.seal(s.id)

    Map.to_list(sealed)
  end

  defp reason(_s, _step), do: []

  defp move(e, kind, s, %{status: status} = step, sealed) do
    now = DateTime.utc_now()
    set = sealed ++ [status: status, updated_at: now] ++ stamps(status, step, e, s, now)

    case Repo.update_all(from(x in Signer, where: x.id == ^s.id and x.status == ^s.status),
           set: set
         ) do
      {1, _} -> trail(e, status, s.id, %{"provider" => kind})
      _ -> :ok
    end
  end

  defp stamps("notified", _step, e, _s, now),
    do: [notified_at: now, next_reminder_at: Envelopes.first_reminder(e, now)]

  defp stamps("opened", step, _e, s, now),
    do: [opened_at: time(step[:opened_at], now), notified_at: s.notified_at || now]

  defp stamps("signed", step, _e, s, now) do
    at = time(step[:signed_at], now)
    [signed_at: at, notified_at: s.notified_at || at, next_reminder_at: nil]
  end

  defp stamps("declined", step, _e, _s, now),
    do: [declined_at: time(step[:declined_at], now), next_reminder_at: nil]

  # the vendor's clock, when it gave a time
  defp time(iso, now) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, %{microsecond: {us, _}} = at, _} -> %{at | microsecond: {us, 6}}
      _ -> now
    end
  end

  defp time(_, now), do: now

  defp trail(e, kind, signer_id, details) do
    Trail.append(e, %{
      kind: kind,
      actor: signer_id || "system",
      signer_id: signer_id,
      doc_sha256: Envelopes.sha256(e),
      details: details
    })
  end

  # --- the end ------------------------------------------------------------------------------------------------------

  defp ended(%{status: "completed"}, e, inst, ext) do
    with {:ok, files} <- ESign.download(inst, ext),
         :ok <- Completion.provider(e, files, inst.kind) do
      :ok
    else
      {:error, message} -> {:error, note(e.id, "the signed PDF is not here yet: " <> message)}
    end
  end

  defp ended(%{status: "declined"}, e, inst, _ext) do
    {:ok, _} =
      Repo.transact_write(fn ->
        with {:ok, closed} <- Envelopes.close(e, ~w(sent in_progress), "declined"),
             d = Repo.get!(Document, e.document_id),
             {:ok, _} <- Documents.move(d, ["out_for_signature"], "declined") do
          someone = from(s in Signer, where: s.envelope_id == ^e.id and s.status == "declined")
          # not every vendor says who
          Repo.exists?(someone) || trail(e, "declined", nil, %{"provider" => inst.kind})
          Envelopes.tell_sender(e, "declined")
          Envelopes.announce("legal_document.declined", closed)
        end

        {:ok, :done}
      end)

    :ok
  end

  defp ended(%{status: "expired"}, e, _inst, _ext) do
    Envelopes.expire(e)
    :ok
  end

  defp ended(%{status: "voided"} = state, e, inst, _ext) do
    reason = Enum.join(["Voided at #{ESign.title(inst.kind)}" | List.wrap(state.reason)], ": ")

    {:ok, _} =
      Repo.transact_write(fn ->
        with {:ok, _} <- Envelopes.close(e, ~w(sent in_progress), "voided", void_reason: reason) do
          Envelopes.reopen(e)
          trail(e, "voided", nil, %{"provider" => inst.kind})
          Envelopes.tell_sender(e, "voided")
        end

        {:ok, :done}
      end)

    :ok
  end

  defp ended(%{status: "failed"} = state, e, inst, _ext) do
    failed(
      e,
      "#{ESign.title(inst.kind)} could not send it: #{state.reason || "it gave no reason"}"
    )

    :ok
  end

  defp ended(_state, _e, _inst, _ext), do: :open

  # --- void, remind, sign ---------------------------------------------------------------------------------------------

  @doc "Withdraws a closed envelope at its vendor, when it has it, and forgets the access codes of its signers."
  @spec void(String.t()) :: :ok | {:error, String.t()}
  def void(id) do
    with %Envelope{} = e <- Repo.get(Envelope, id),
         false <- Envelope.open?(e),
         _ = forget_codes(e),
         ext when is_binary(ext) <- external_id(e),
         {:ok, inst} <- inst(e) do
      still = "#{ESign.title(inst.kind)} still has it open, void it there: "
      why = why_failed(e, still)

      case withdraw(inst, ext) do
        :ok ->
          note(e.id, why)
          :ok

        {:error, message} ->
          {:error, note(e.id, Enum.join(List.wrap(why) ++ [still <> message], " | "))}
      end
    else
      {:error, %Error{message: m}} -> {:error, note(id, m)}
      _ -> :ok
    end
  end

  # the reason of a failed envelope stays on it, whatever an earlier try to void it added
  defp why_failed(%{status: "failed", error: error}, still) when is_binary(error),
    do: error |> String.split(" | " <> still) |> hd() |> String.slice(0, 300)

  defp why_failed(_e, _still), do: nil

  # the signers read this reason; the member's own is for members
  defp withdraw(inst, ext) do
    with {:error, message} <- ESign.void(inst, ext, "Withdrawn by the sender") do
      case ESign.status(inst, ext) do
        {:ok, %{status: s}} when s in ~w(voided expired declined) -> :ok
        _ -> {:error, message}
      end
    end
  end

  @doc "Has the vendor mail signer `signer_id` again."
  @spec remind(String.t(), String.t()) :: :ok | {:error, String.t()}
  def remind(id, signer_id) do
    with %Envelope{} = e <- Repo.get(Envelope, id),
         true <- Envelope.open?(e),
         ext when is_binary(ext) <- external_id(e),
         %Signer{external_id: s_ext} = s when is_binary(s_ext) <- Repo.get(Signer, signer_id),
         true <- s.status in Signer.asked(),
         {:ok, inst} <- inst(e),
         {:ok, data} <- Sealed.open(s) do
      person = %{id: s_ext, name: data["name"], email: data["email"]}

      case ESign.remind(inst, ext, [person]) do
        :ok -> :ok
        {:error, message} -> {:error, note(e.id, "the reminder was not sent: " <> message)}
      end
    else
      {:error, %Error{message: m}} -> {:error, note(id, m)}
      _ -> :ok
    end
  end

  @doc """
  Where signer `signer_id` of an `embedded` envelope signs now: `{:ok, %{url, expires_at, client_id, kind}}`. Whoever
  has the URL can sign, so it goes to that signer only.
  """
  @spec signing_url(Envelope.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def signing_url(e, signer_id) do
    with :ok <- embedded(e),
         {:ok, s} <- signer(e, signer_id),
         {:ok, data} <- Sealed.open(s),
         {:ok, inst} <- inst(e) do
      person = %{
        id: s.external_id,
        ref: s.id,
        name: data["name"],
        email: data["email"],
        return_url: e.return_url
      }

      case ESign.signing_url(inst, external_id(e), person) do
        {:ok, link} ->
          {:ok,
           link |> Map.update!(:expires_at, &(&1 || e.expires_at)) |> Map.put(:kind, inst.kind)}

        {:error, message} ->
          {:error, Error.new(:connector_error, message)}
      end
    end
  end

  defp embedded(e) do
    cond do
      e.provider == "ket" or not e.embedded ->
        conflict(
          "the signers of this envelope get their link by email: create it with embedded: true and an e-signature " <>
            "integration as provider"
        )

      not Envelope.open?(e) ->
        conflict("the envelope is #{e.status}: nobody can sign it")

      external_id(e) == nil ->
        conflict("the provider does not have the envelope yet: try again in a few seconds")

      true ->
        :ok
    end
  end

  defp signer(e, id) do
    case Ket.ID.decode(id, "lgs") != :error && Repo.get_by(Signer, id: id, envelope_id: e.id) do
      none when none in [nil, false] ->
        {:error, Error.new(:not_found, "no signer #{inspect(id)} in the envelope")}

      %{external_id: nil} ->
        conflict("the provider did not name this signer: void the envelope and send it again")

      %{status: status} = s ->
        if status in Signer.asked(),
          do: {:ok, s},
          else: conflict("the signer is #{status}: only who is asked now can sign")
    end
  end

  defp conflict(message), do: {:error, Error.new(:conflict, message)}
end
