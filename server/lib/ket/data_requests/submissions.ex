defmodule Ket.DataRequests.Submissions do
  @moduledoc """
  The life of a data request form submission (14 §16-§20).

  `submit/3` checks the input against the published form, the limits and the captcha, then stores the row and answers
  the same whatever Ket knows about the person: no profile is read, a subject over its limit or a client caught by the
  honeypot is stored as `spam` with the usual answer. `verify/1` (link) and `verify_code/2` prove the address; the
  page behind the emailed link must ask before it calls them, since mail scanners open links.

  `process/1` (a job) matches a verified submission to a person (`Ket.Compliance.Subject`): one person → the request
  is filed when its type is filed automatically; identifiers naming different people, an uploaded file,
  `verification.manual` or an unproven requester → `needs_review`; nobody → it stays `verified` for a member, and the
  requester is told nothing until one accepts. `accept/4` files the data subject request with the jurisdiction's
  deadline counted from the submission. `progress/2` follows that request to its end and writes to the requester.

  Statuses shown to the requester (`public_state/1`) never say more than `received` to somebody who proved nothing.
  """
  import Ecto.Query, only: [from: 2]

  alias Ket.{Actor, Audit, Error, Repo, Users}
  alias Ket.Compliance.{DSR, Jurisdictions, Retention, Subject}
  alias Ket.Ingest.{RateLimit, UA}

  alias Ket.DataRequests.{
    Captcha,
    Definition,
    Files,
    Form,
    Forms,
    Input,
    Jobs,
    Limits,
    Mail,
    Match,
    Submission,
    Tokens
  }

  @system %Actor{kind: :system, id: "data_requests"}
  @open ~w(verified needs_review)
  # what a requester must prove before Ket acts on its own; an opt-out of sale needs no proof
  @unproven_ok ~w(opt_out_sale appeal manual)

  # -- submit

  @doc """
  Submits `input` to the published form `f` (`Definition.published/1`): `type`, `jurisdiction`, `identity`
  (`%{kind => value}`), `answers` (`%{key => value}`), `files` (`[%{field, data}]`), `locale`, `user_token`,
  `captcha_token`, `form_token`, `honeypot`. `client`: `source` (`page`, `widget`, `api`), `ip`, `user_agent`,
  `region`, `country`, and for the api source `verified_by` (the key that vouches for the requester).
  `{:ok, submission, next}`: `next` is `link` or `code` (the requester must confirm by email) or nil.
  """
  @spec submit(Form.t(), map(), map()) ::
          {:ok, Submission.t(), String.t() | nil} | {:error, Error.t()}
  def submit(f, input, client) do
    public? = client.source != "api"
    ip_hash = if public?, do: ip_hash(f, client.ip)

    with :ok <- open?(f),
         {:ok, given} <- Input.check(f, input, client),
         {:ok, trap} <- trap(f, input, public?),
         {:ok, recent} <- Limits.admit(f, ip_hash),
         {:ok, captcha} <- captcha(f, input, client, recent, public?) do
      hash = subject_hash(f.env_id, given.identity)
      held = trap || if(Limits.subject_full?(f, hash), do: "subject limit")
      proof = proof(given.token_user, client[:verified_by])
      mode = email_step(f, given, client[:verified_by])

      s = %Submission{
        id: Ket.ID.generate("dss"),
        form_id: f.id,
        form_version: f.version,
        env_id: f.env_id,
        status: status(held, mode),
        request_type: given.type,
        jurisdiction: given.jurisdiction,
        subject_hash: hash,
        ip_hash: ip_hash,
        contact_ok: client[:verified_by] != nil and given.identity["email"] != nil,
        verified_via: proof,
        source: client.source,
        client: %{
          "country" => client[:country],
          "browser" => browser(client[:user_agent]),
          "captcha" => captcha
        },
        locale: Definition.locale(f, List.wrap(input[:locale])),
        reason: held
      }

      stored(insert(f, s, given), mode)
    end
  end

  # one client per IPv6 /64, as in the burst limit
  defp ip_hash(f, ip), do: Subject.hash(f.env_id, "dss-ip:", inspect(RateLimit.ip_bucket(ip)))

  defp stored({:ok, s}, mode), do: {:ok, s, if(mode != "off", do: mode)}
  defp stored(error, _mode), do: error

  defp proof(token_user, vouched),
    do:
      if(token_user, do: ["user_token"], else: []) ++
        if(vouched, do: ["app:" <> vouched], else: [])

  # a signed-in person without a typed address: the profile's is used once they are matched
  defp email_step(_f, _given, vouched) when is_binary(vouched), do: "off"

  defp email_step(_f, %{token_user: user, identity: i}, _)
       when is_binary(user) and not is_map_key(i, "email"),
       do: "off"

  defp email_step(f, given, _vouched), do: Definition.email_mode(f, given.type)

  defp status(held, _mode) when is_binary(held), do: "spam"
  defp status(_held, "off"), do: "verified"
  defp status(_held, _mode), do: "unverified"

  defp open?(%Form{status: "published"}), do: :ok
  defp open?(_), do: {:error, Error.new(:gone, "this form takes no new requests")}

  # the honeypot and the fill time catch scripts; they are answered like everybody else
  defp trap(_f, _input, false), do: {:ok, nil}

  defp trap(f, input, true) do
    case Tokens.form_age(f, input[:form_token]) do
      :error ->
        {:error, stale(Tokens.form(f))}

      # the person filled the form in once: sent again at once, it is not "too fast"
      {:stale, age} ->
        {:error, stale(Tokens.form(f, min(age, f.protection["min_fill_s"])))}

      {:ok, age} ->
        {:ok,
         cond do
           input[:honeypot] not in [nil, ""] -> "honeypot"
           age < f.protection["min_fill_s"] -> "filled too fast"
           true -> nil
         end}
    end
  end

  defp stale(token),
    do:
      Error.new(
        :invalid_input,
        "the form_token is missing, older than the form's form_ttl_s or of an earlier version of the form: send again with details.form_token",
        %{reason: "form_token", form_token: token}
      )

  defp captcha(_f, _input, _client, _recent, false), do: {:ok, "skipped"}

  defp captcha(f, input, client, recent, true),
    do:
      Captcha.check(f, input[:captcha_token], %{
        ip: client.ip,
        user_agent: client[:user_agent],
        recent: recent
      })

  defp subject_hash(env_id, %{"email" => e}),
    do: Subject.hash(env_id, "email:", String.downcase(e))

  defp subject_hash(env_id, identity) do
    {k, v} = Enum.min(identity)
    Subject.hash(env_id, k <> ":", v)
  end

  defp insert(f, s, given) do
    now = DateTime.utc_now()
    {_token, status_hash} = Tokens.status(s.env_id, s.id)

    with {:ok, identity} <- seal(s.id, "identity", given.identity),
         {:ok, answers} <- seal(s.id, "answers", if(given.answers != %{}, do: given.answers)),
         {:ok, contact} <- seal(s.id, "contact", given.identity["email"]),
         {:ok, refs} <- Files.store(f, if(s.status == "spam", do: [], else: given.files)) do
      deadlines = f.jurisdictions["deadlines"]

      s = %{
        s
        | identity_enc: identity,
          answers_enc: answers,
          contact_email_enc: contact,
          files: refs,
          status_token_hash: status_hash,
          deadline_at: Jurisdictions.deadline(s.request_type, s.jurisdiction, now, deadlines),
          verified_at: if(s.status == "verified" and s.verified_via != [], do: now),
          expires_at:
            if(s.status == "unverified", do: DateTime.add(now, f.verification["expires_s"])),
          inserted_at: now,
          updated_at: now
      }

      try do
        Repo.transact_write(fn ->
          s = Repo.insert!(s)
          next_step(s)
          {:ok, s}
        end)
      rescue
        e ->
          Files.delete(refs)
          reraise e, __STACKTRACE__
      end
    end
  end

  defp next_step(%{status: "spam"}), do: :ok

  defp next_step(%{status: "unverified"} = s) do
    event("dsr_submission.received", s)
    mail(s, "verify")
  end

  defp next_step(s) do
    event("dsr_submission.received", s)
    if s.verified_at, do: event("dsr_submission.verified", s)
    job(Jobs.Process, s)
  end

  defp browser(nil), do: nil
  defp browser(ua), do: UA.parse(ua).browser

  # -- sealed values

  defp seal(_id, _what, nil), do: {:ok, nil}

  defp seal(id, what, value) do
    case Ket.Vault.encrypt(Jason.encode!(value), aad(id, what)) do
      {:ok, ct, _kid} -> {:ok, ct}
      _ -> {:error, Error.new(:unavailable, "encryption keys unavailable (KET_ENCRYPTION_KEYS)")}
    end
  end

  defp open(_id, _what, nil), do: nil

  defp open(id, what, ct) do
    with {:ok, json} <- Ket.Vault.decrypt(ct, aad(id, what)),
         {:ok, v} <- Jason.decode(json) do
      v
    else
      _ -> nil
    end
  end

  defp aad(id, what), do: "dss:#{what}:#{id}"

  @doc "The identity as typed (and `matched_user_id` once matched); `%{}` when redacted."
  @spec identity(Submission.t()) :: map()
  def identity(s), do: open(s.id, "identity", s.identity_enc) || %{}

  @doc "The answers."
  @spec answers(Submission.t()) :: map()
  def answers(s), do: open(s.id, "answers", s.answers_enc) || %{}

  @doc "The request-info thread: maps of `from` (`member`, `requester`), `text` and `at`."
  @spec messages(Submission.t()) :: [map()]
  def messages(s), do: open(s.id, "messages", s.messages_enc) || []

  @doc "The contact address."
  @spec contact(Submission.t()) :: {:ok, String.t()} | :error
  def contact(s) do
    case open(s.id, "contact", s.contact_email_enc) do
      e when is_binary(e) -> {:ok, e}
      _ -> :error
    end
  end

  # -- reads

  @doc "The submission `id` of the environment."
  @spec get(String.t(), String.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def get(env_id, id) do
    with {:ok, _} <- Ket.ID.decode(id, "dss"),
         %Submission{} = s <- Repo.get_by(Submission, id: id, env_id: env_id) do
      {:ok, s}
    else
      _ -> {:error, Error.new(:not_found, "submission not found")}
    end
  end

  @doc "A page of submissions, newest first. Filters: `form_id`, `status`, `type`, `dsr_id`, `needs_info`."
  @spec list(String.t(), map()) ::
          {:ok, {[Submission.t()], String.t() | nil}} | {:error, Error.t()}
  def list(env_id, filters) do
    q = from(s in Submission, where: s.env_id == ^env_id)

    q =
      Enum.reduce(filters, q, fn
        {_, nil}, q -> q
        {:form_id, v}, q -> from(s in q, where: s.form_id == ^v)
        {:status, v}, q -> from(s in q, where: s.status == ^v)
        {:undecided, true}, q -> from(s in q, where: s.status in ["verified", "needs_review"])
        {:type, v}, q -> from(s in q, where: s.request_type == ^v)
        {:dsr_id, v}, q -> from(s in q, where: s.dsr_id == ^v)
        _, q -> q
      end)

    Repo.Page.query(q, [desc: :id], filters[:limit], filters[:after])
  end

  # -- verification

  @doc """
  Confirms the address through the emailed link's token. The page behind a link must call it from a POST. A second
  call with the same token answers the same submission and changes nothing.
  """
  @spec verify(String.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def verify(token), do: with({:ok, s} <- by_verify(token), do: confirm(s))

  @doc "The submission behind the emailed confirmation link, for the page that asks before `verify/1`."
  @spec by_verify(String.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def by_verify(token) do
    with {:ok, id, hash} <- Tokens.open(token),
         %Submission{} = s <- Repo.get(Submission, id),
         true <- Tokens.same?(s.verify_hash, hash) and later?(s.verify_expires_at) do
      {:ok, s}
    else
      _ -> {:error, Error.new(:not_found, "this link is invalid or has expired")}
    end
  end

  @doc "Confirms the address with the emailed code; every failure answers the same, and counts as an attempt."
  @spec verify_code(String.t(), String.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def verify_code(id, code) do
    with {:ok, _} <- Ket.ID.decode(id, "dss"),
         true <- is_binary(code),
         %Submission{status: "unverified"} = s <- Repo.get(Submission, id),
         true <- later?(s.code_expires_at),
         true <- attempt?(s, :code_attempts),
         true <- Tokens.same?(s.code_hash, Tokens.code_hash(s, String.trim(code))) do
      confirm(s)
    else
      _ -> {:error, wrong_code()}
    end
  end

  defp wrong_code,
    do:
      Error.new(:invalid_input, "the code is wrong or has expired", %{fields: %{"code" => "code"}})

  # counts the attempt first, so parallel guesses cannot pass the limit
  defp attempt?(s, counter) do
    max = Forms.of(s).verification["code_attempts"]

    {n, _} =
      Repo.update_all(
        from(x in Submission, where: x.id == ^s.id and field(x, ^counter) < ^max),
        inc: [{counter, 1}]
      )

    n == 1
  end

  defp later?(%DateTime{} = t), do: DateTime.compare(t, DateTime.utc_now()) == :gt
  defp later?(_), do: false

  defp confirm(s) do
    now = DateTime.utc_now()

    Repo.transact_write(fn ->
      {n, _} =
        Repo.update_all(from(x in Submission, where: x.id == ^s.id and x.status == "unverified"),
          set: [
            status: "verified",
            verified_via: Enum.uniq(s.verified_via ++ ["email"]),
            contact_ok: true,
            verified_at: now,
            code_hash: nil,
            expires_at: nil,
            updated_at: now
          ]
        )

      s = Repo.get!(Submission, s.id)

      if n == 1 do
        audit(s, "dsr_submissions.verified", %{verified_via: [[], s.verified_via]})
        event("dsr_submission.verified", s)
        job(Jobs.Process, s)
      end

      {:ok, s}
    end)
  end

  @doc "Mails the confirmation again within the limits; the public answer never says whether it did."
  @spec resend(String.t()) :: :ok
  def resend(id) do
    with {:ok, _} <- Ket.ID.decode(id, "dss"),
         %Submission{status: "unverified"} = s <- Repo.get(Submission, id),
         do: mail(s, "verify")

    :ok
  end

  # -- matching (Jobs.Process)

  @doc "Matches a verified submission to a person and files its request, or leaves it to a member."
  @spec process(String.t()) :: :ok | {:error, Error.t()}
  def process(id) do
    case Repo.get(Submission, id) do
      %Submission{status: "verified", dsr_id: nil} = s -> s |> process(Forms.of(s))
      _ -> :ok
    end
  end

  defp process(s, f) do
    with {:ok, match} <- match(s),
         {:ok, s} <- known(s, match) do
      cond do
        why = review(s, f, match) -> needs_review(s, f, why)
        auto?(s, f, match) -> file(s, f, match)
        true -> undecided(s, f)
      end
    end
  end

  defp undecided(s, f) do
    {:ok, _} =
      Repo.transact_write(fn ->
        received(s)
        {waiting(s, f, "verified"), nil}
      end)

    :ok
  end

  # queued with the outcome, in its transaction: a retry of the job does not repeat it
  defp received(s), do: if(s.contact_ok, do: mail(s, "received"), else: :ok)

  # nobody found: a member answers, so the outcome says nothing about who is a user
  defp auto?(s, f, match),
    do:
      Definition.type(f, s.request_type)["auto_create"] == true and f.routing["auto_create"] and
        (match.set != nil or s.request_type in ~w(appeal manual))

  defp needs_review(s, f, why) do
    done =
      Repo.transact_write(fn ->
        with {:ok, s} <- update(s, status: "needs_review", reason: why) do
          event("dsr_submission.needs_review", s)
          received(s)
          waiting(s, f, "needs_review")
          {:ok, s}
        end
      end)

    with {:ok, _} <- done, do: :ok
  end

  defp file(s, f, match) do
    case accept(s, f, %{match: match}, @system) do
      {:ok, _} ->
        :ok

      {:error, %Error{code: :unavailable}} = e ->
        e

      {:error, e} ->
        needs_review(s, f, "not filed automatically: " <> e.message)
    end
  end

  # a member must act before the deadline
  defp waiting(s, f, status) do
    for {stage, at} <- Jurisdictions.notices(s.deadline_at, DateTime.utc_now()),
        do: insert_job(Jobs.Notify.new(%{"id" => s.id, "stage" => stage}, scheduled_at: at))

    for n <- f.routing["notify"],
        status in n["on"],
        do: insert_job(Jobs.Notify.new(%{"id" => s.id, "integration" => n["integration"]}))

    :ok
  end

  defp review(s, f, match) do
    cond do
      match.conflict ->
        "the identifiers do not all name the same person"

      s.files != [] ->
        "a document was uploaded"

      f.verification["manual"] ->
        "the form asks for manual review"

      s.verified_via == [] and s.request_type not in @unproven_ok ->
        "the requester proved nothing"

      match.unsupported and s.request_type not in ~w(appeal manual) ->
        "the analytics database cannot look people up"

      true ->
        nil
    end
  end

  defp match(s), do: Match.find(s.env_id, identity(s), s.verified_via)

  defp known(s, %{set: nil}), do: {:ok, s}

  defp known(s, %{set: set}) do
    user = List.first(set.user_ids)
    identity = Map.put(identity(s), "matched_user_id", user)
    {:ok, ct} = seal(s.id, "identity", identity)
    fields = [identity_enc: ct, person_hash: user && person_hash(s.env_id, user)]
    update(s, fields ++ profile_contact(s, set))
  end

  # signed in, no address proven: messages go to the profile's address, never to a typed one (14 §17.2)
  defp profile_contact(%{contact_ok: false, verified_via: ["user_token"]} = s, set) do
    uuids =
      for u <- set.user_ids, {:ok, bin} <- [Ket.ID.decode(u, "usr")], do: Ecto.UUID.cast!(bin)

    # `config :ket, Ket.DataRequests, read:` names a test's database
    read = Application.get_env(:ket, Ket.DataRequests, [])[:read] || []

    with {:ok, props} <- Users.Read.props(s.env_id, uuids, read),
         email when is_binary(email) <-
           Enum.find_value(props, fn {_, p} -> p["$email"] || p["email"] end),
         true <- Input.email?(email),
         {:ok, ct} <- seal(s.id, "contact", email) do
      [contact_email_enc: ct, contact_ok: true]
    else
      _ -> []
    end
  end

  defp profile_contact(_s, _set), do: []

  @doc "The hash a submission carries of the `usr_` id it was matched to."
  @spec person_hash(String.t(), String.t()) :: binary()
  def person_hash(env_id, user_id), do: Subject.hash(env_id, "usr:", user_id)

  # -- members

  @doc """
  Files the data subject request of a submission a member looked at (`verified`, `needs_review`, or `spam` held by
  mistake). `opts`: `subject` (names the person instead of the submission's identifiers), `deadline_at`.
  """
  @spec accept(String.t(), String.t(), map(), Actor.t()) ::
          {:ok, Submission.t()} | {:error, Error.t()}
  def accept(env_id, id, opts, %Actor{} = actor) when is_binary(id) do
    with {:ok, s} <- get(env_id, id),
         :ok <- status(s, ["spam" | @open], "accepted"),
         do: accept(s, Forms.of(s), opts, actor)
  end

  def accept(%Submission{} = s, %Form{} = f, opts, actor) do
    with {:ok, env} <- environment(s.env_id),
         {:ok, match} <- if(opts[:match], do: {:ok, opts.match}, else: match(s)),
         {:ok, subject} <- subject(s, opts, match),
         {:ok, plan} <- rectification(s, f, match, opts[:subject] && subject) do
      request = request(s, f, opts, plan[:who] || subject, plan)

      Repo.transact_write(fn -> file_request(s, env, request, plan, actor) end)
    end
  end

  defp file_request(s, env, request, plan, actor) do
    # `rectify` last: once the event is in the WAL only the commit can still fail, and a retry sets the same values
    with {:ok, s} <- claim(s, actor),
         {:ok, r, _how} <- DSR.create(env, request, requester(s)),
         {:ok, s} <- update(s, dsr_id: r.id),
         :ok <- rectify(s, plan) do
      accepted(s, actor)
      {:ok, s}
    end
  end

  # one of two callers at the same moment files the request
  defp claim(s, actor),
    do:
      update(s,
        status: "accepted",
        reason: nil,
        info_requested_at: nil,
        # set when it was held as spam
        closed_at: nil,
        verified_via:
          s.verified_via ++ if(actor.id == @system.id, do: [], else: ["manual:#{actor.id}"])
      )

  # filed on its own: the requester gets `received`, and no Op call writes the audit entry
  defp accepted(s, @system) do
    received(s)
    audit(s, "dsr_submissions.accepted", %{dsr_id: [nil, s.dsr_id]})
  end

  defp accepted(%{contact_ok: true} = s, _actor), do: mail(s, "accepted")
  defp accepted(_s, _actor), do: :ok

  defp requester(s), do: %Actor{kind: :system, id: s.id}

  defp request(s, f, opts, subject, plan) do
    %{
      type: s.request_type,
      subject: Map.new([subject]),
      reference: reference(s, f),
      jurisdiction: s.jurisdiction,
      deadline_at: opts[:deadline_at] || s.deadline_at,
      submission_id: s.id,
      contact: if(s.contact_ok, do: "email", else: "none"),
      manual: plan[:manual] == true
    }
  end

  # a field mapped to `reference` (e.g. the ticket an appeal is about), else the submission
  defp reference(s, f) do
    answers = answers(s)

    f.fields
    |> Enum.find_value(&(&1["maps_to"] == "reference" && answers[&1["key"]]))
    |> then(&if(is_binary(&1), do: String.slice(&1, 0, 200), else: s.id))
  end

  defp environment(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      nil -> {:error, Error.new(:not_found, "environment not found")}
      env -> {:ok, env}
    end
  end

  defp subject(_s, %{subject: %{} = given}, _match) do
    case for({k, v} <- given, is_binary(v) and v != "", do: {to_string(k), v}) do
      [{k, v}] when k in ~w(app_user_id anonymous_id user_id email) ->
        {:ok, {k, v}}

      _ ->
        {:error,
         Error.new(
           :invalid_input,
           "give exactly one of subject.app_user_id, anonymous_id, user_id, email"
         )}
    end
  end

  defp subject(_s, _opts, %{conflict: true}),
    do:
      {:error,
       Error.new(
         :conflict,
         "the identifiers do not all name the same person: say who the request is about with subject"
       )}

  defp subject(_s, _opts, %{subject: {k, v}}), do: {:ok, {to_string(k), v}}

  defp subject(s, _opts, _match) do
    identity = identity(s)

    case Enum.find(~w(app_user_id email), &(identity[&1] && Match.proven?(s.verified_via, &1))) ||
           Enum.find(~w(email app_user_id), &identity[&1]) do
      nil ->
        {:error,
         Error.new(:invalid_input, "nothing in the submission names a person: give subject")}

      k ->
        {:ok, {k, identity[k]}}
    end
  end

  # a correction Ket can apply sets the mapped profile properties; anything else is a member's work
  defp rectification(%{request_type: "rectify"} = s, f, match, named) do
    answers = answers(s)

    fields =
      for x <- f.fields, v = answers[x["key"]], v not in [nil, false], do: {x["maps_to"], v}

    set = for {to, v} <- fields, is_binary(to) and to != "reference", into: %{}, do: {to, v}
    free? = Enum.any?(fields, fn {to, _} -> is_nil(to) end)

    who = profile(named, match.set)
    apply? = who != nil and set != %{}
    {:ok, %{manual: free? or not apply?, who: who, set: if(apply?, do: {who, set})}}
  end

  defp rectification(_s, _f, _match, _named), do: {:ok, %{}}

  # the id a `$set` is written for: the one a member named, else the matched person's
  defp profile({k, _} = named, _set) when k in ~w(app_user_id anonymous_id), do: named
  defp profile(nil, %{app_user_ids: [id | _]}), do: {"app_user_id", id}
  defp profile(nil, %{anonymous_ids: [id | _]}), do: {"anonymous_id", id}
  defp profile(_named, _set), do: nil

  defp rectify(s, %{set: {{key, id}, set}}) do
    case DSR.append(s.env_id, [%{"event" => "$set", key => id, "set" => set}]) do
      {:ok, _} -> :ok
      _ -> {:error, Error.new(:unavailable, "the profile could not be changed; try again")}
    end
  end

  defp rectify(_s, _plan), do: :ok

  @doc "Declines a submission; `reason` is shown to the requester."
  @spec reject(String.t(), String.t(), String.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def reject(env_id, id, reason) do
    with {:ok, s} <- get(env_id, id),
         :ok <- status(s, ["unverified" | @open], "rejected"),
         {:ok, s} <- close(s, status: "rejected", reason: reason) do
      mail(s, "rejected", %{"reason" => reason})
      {:ok, s}
    end
  end

  @doc "Moves a submission to spam: kept a week, answered never."
  @spec mark_spam(String.t(), String.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def mark_spam(env_id, id) do
    with {:ok, s} <- get(env_id, id),
         :ok <- status(s, ["unverified" | @open], "marked as spam"),
         do: close(s, status: "spam", reason: "marked by a member")
  end

  defp close(s, fields) do
    set = [files: [], closed_at: DateTime.utc_now(), info_requested_at: nil] ++ fields

    with {:ok, closed} <- update(s, set) do
      Files.delete(s)
      {:ok, closed}
    end
  end

  @doc "Asks the requester for more: an email with `message` and the status link, where they reply (`reply/3`)."
  @spec request_info(String.t(), String.t(), String.t()) ::
          {:ok, Submission.t()} | {:error, Error.t()}
  def request_info(env_id, id, message) do
    with {:ok, s} <- get(env_id, id),
         :ok <- status(s, @open, "asked for more"),
         {:ok, _} <- contactable(s),
         {:ok, ct} <- thread(s, "member", message),
         {:ok, s} <- update(s, messages_enc: ct, info_requested_at: DateTime.utc_now()) do
      mail(s, "needs_info")
      {:ok, s}
    end
  end

  defp contactable(s) do
    with :error <- contact(s),
         do: {:error, Error.new(:conflict, "the submission has no email address to write to")}
  end

  defp thread(s, from, text) do
    at = DateTime.to_iso8601(DateTime.utc_now())
    seal(s.id, "messages", messages(s) ++ [%{"from" => from, "text" => text, "at" => at}])
  end

  @doc "Sends the confirmation again, or for a finished access request the download link and a new code."
  @spec resend_verification(String.t(), String.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def resend_verification(env_id, id) do
    with {:ok, s} <- get(env_id, id) do
      cond do
        s.status == "unverified" and Limits.mail?(Forms.of(s), s) ->
          mail(s, "verify")
          {:ok, s}

        s.status == "unverified" ->
          {:error, Error.new(:rate_limited, "this address got its confirmation emails for today")}

        s.status == "accepted" and s.contact_ok and exported?(s) ->
          export_mails(s)
          {:ok, s}

        true ->
          {:error,
           Error.new(:conflict, "a submission that is #{s.status} has nothing to confirm", %{
             status: s.status
           })}
      end
    end
  end

  defp exported?(s), do: match?({:ok, _}, DSR.download(s.env_id, s.dsr_id))

  defp status(%{status: st}, allowed, _to) when is_binary(st) do
    if st in allowed,
      do: :ok,
      else: {:error, Error.new(:conflict, "the submission is already #{st}", %{status: st})}
  end

  # -- after the request (Jobs.Progress)

  @doc """
  The request `dsr_id` ended (`completed`, or `rejected` by a member): every submission waiting on it is closed, its
  files deleted and the requester written to. An export goes out as two messages: the link, then the code.
  """
  @spec progress(String.t(), String.t()) :: :ok
  def progress(dsr_id, event) do
    q = from(s in Submission, where: s.dsr_id == ^dsr_id and is_nil(s.closed_at))

    for s <- Repo.all(q),
        {:ok, r} <- [DSR.get(s.env_id, dsr_id)],
        do: Repo.transact_write(fn -> finish(s, r, event) end)

    :ok
  end

  defp finish(s, r, event) do
    with {:ok, s} <- close(s, []) do
      if s.contact_ok, do: tell(s, r, event)
      if r.type == "erase", do: redact_older(s)
      {:ok, s}
    end
  end

  defp tell(s, r, "rejected"), do: mail(s, "rejected", %{"reason" => r.options["note"]})

  defp tell(s, %{export_key: key} = r, _) when is_binary(key),
    do: export_mails(s, r.export_expires_at)

  defp tell(s, r, _), do: mail(s, "completed", Map.take(r.options, ~w(note no_data)))

  defp export_mails(s) do
    {:ok, r} = DSR.get(s.env_id, s.dsr_id)
    export_mails(s, r.export_expires_at)
  end

  defp export_mails(s, expires) do
    {:ok, s} = update(s, download_expires_at: expires)
    mail(s, "export_ready", %{"deadline" => expires |> DateTime.to_date() |> Date.to_iso8601()})
    mail(s, "export_code")
  end

  # the same address asked before without ever being matched (the DSR store finds the matched ones)
  defp redact_older(%{subject_hash: nil}), do: :ok

  defp redact_older(s) do
    for x <-
          Repo.all(
            from(x in finished(),
              where: x.env_id == ^s.env_id and x.subject_hash == ^s.subject_hash and x.id != ^s.id
            )
          ),
        do: redact(x)
  end

  @doc "Submissions an erasure may redact: nothing is still owed on them."
  @spec finished() :: Ecto.Query.t()
  def finished do
    from(x in Submission,
      where: is_nil(x.redacted_at),
      where:
        x.status in ~w(rejected expired spam) or
          (x.status == "accepted" and not is_nil(x.closed_at))
    )
  end

  @doc "Clears everything personal from the row and keeps the log line: type, jurisdiction, dates, outcome (14 §20)."
  @spec redact(Submission.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def redact(s) do
    if Files.delete(s) do
      update(s,
        identity_enc: nil,
        answers_enc: nil,
        messages_enc: nil,
        contact_email_enc: nil,
        contact_ok: false,
        files: [],
        subject_hash: nil,
        person_hash: nil,
        ip_hash: nil,
        client: %{},
        status_token_hash: nil,
        verify_hash: nil,
        code_hash: nil,
        download_hash: nil,
        download_code_hash: nil,
        reason: nil,
        redacted_at: DateTime.utc_now()
      )
    else
      {:error, Error.new(:unavailable, "an uploaded file was not deleted")}
    end
  end

  # -- the requester's pages

  @doc "The submission behind a status token."
  @spec by_status(String.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def by_status(token) do
    with {:ok, id, hash} <- Tokens.open(token),
         %Submission{} = s <- Repo.get(Submission, id),
         true <- Tokens.same?(s.status_token_hash, hash) do
      {:ok, s}
    else
      _ -> {:error, Error.new(:not_found, "this link is invalid or has expired")}
    end
  end

  @doc "The status token of `s`, for somebody who proved the address or for whom no proof was asked."
  @spec status_token(Submission.t()) :: String.t()
  def status_token(s), do: s.env_id |> Tokens.status(s.id) |> elem(0)

  @doc """
  What the requester sees: `unverified`, `received`, `in_review`, `needs_info`, `processing`, `completed`, `rejected`,
  `expired`. Without any proof it stays `received`, whether a person was found or not.
  """
  @spec public_state(Submission.t()) :: String.t()
  def public_state(%{status: "unverified"}), do: "unverified"
  def public_state(%{status: "rejected"}), do: "rejected"
  def public_state(%{status: "expired"}), do: "expired"
  def public_state(%{info_requested_at: %DateTime{}}), do: "needs_info"
  def public_state(%{status: "spam"}), do: "received"
  def public_state(%{verified_via: []}), do: "received"
  def public_state(%{status: s}) when s in @open, do: "in_review"

  def public_state(%{dsr_id: id, env_id: env, closed_at: closed}) do
    case closed && DSR.get(env, id) do
      nil -> "processing"
      {:ok, %{status: "rejected"}} -> "rejected"
      _ -> "completed"
    end
  end

  @doc "The status page's data (14 §18.3): nothing personal."
  @spec public(Submission.t()) :: map()
  def public(s) do
    f = Forms.of(s)
    state = public_state(s)
    strings = Definition.strings(f, s.locale)

    %{
      type: s.request_type,
      type_label: Definition.label(f, s.request_type, s.locale),
      state: state,
      state_label: strings["state.#{state}"],
      submitted_at: s.inserted_at,
      deadline_at: s.deadline_at,
      reason: if(s.status == "rejected", do: s.reason),
      message: if(state == "needs_info", do: s |> messages() |> last_question()),
      can_download:
        s.verified_via != [] and is_binary(s.download_hash) and later?(s.download_expires_at),
      locale: s.locale
    }
  end

  defp last_question(messages),
    do: messages |> Enum.filter(&(&1["from"] == "member")) |> List.last(%{}) |> Map.get("text")

  @doc "The requester's answer to `request_info`, with files when the form takes some; a member looks at it again."
  @spec reply(Submission.t(), String.t(), [map()]) :: {:ok, Submission.t()} | {:error, Error.t()}
  def reply(%{info_requested_at: nil}, _text, _files),
    do: {:error, Error.new(:conflict, "no reply is expected for this request")}

  def reply(s, text, files) do
    f = Forms.of(s)

    text =
      if is_binary(text) and String.valid?(text),
        do: text |> String.replace("\0", "") |> String.trim(),
        else: ""

    with :ok <- if(text == "", do: Input.error("text", "required"), else: :ok),
         :ok <-
           if(byte_size(text) > f.protection["max_answer_bytes"],
             do: Input.error("text", "too_long"),
             else: :ok
           ),
         {:ok, files} <- Input.check_files(f, files, Enum.map(files, & &1.field)),
         :ok <-
           if(length(s.files) + length(files) > f.protection["max_files"],
             do: Input.error("files", "file_count"),
             else: :ok
           ),
         {:ok, ct} <- thread(s, "requester", text),
         {:ok, refs} <- Files.store(f, files),
         {:ok, new} <- replied(s, ct, refs) do
      audit(new, "dsr_submissions.replied", %{
        status: [s.status, new.status],
        files: [length(s.files), length(new.files)]
      })

      event("dsr_submission.needs_review", new)
      waiting(new, f, "needs_review")
      {:ok, new}
    end
  end

  defp replied(s, ct, refs) do
    set = [
      messages_enc: ct,
      files: s.files ++ refs,
      info_requested_at: nil,
      status: "needs_review",
      reason: "the requester replied"
    ]

    with {:error, _} = e <- update(s, set) do
      Files.delete(refs)
      e
    end
  end

  @doc """
  The export download (14 §18.2): the emailed link's token and the code of the other email give a link to the zip,
  valid `protection.download_link_ttl_s`, at most `protection.max_downloads` times until the export is deleted. Audited.
  """
  @spec download(String.t(), String.t(), map()) :: {:ok, map()} | {:error, Error.t()}
  def download(token, code, client),
    do: with({:ok, s} <- by_download(token), do: unlock(s, code, client))

  @doc "The submission behind an emailed download link."
  @spec by_download(String.t()) :: {:ok, Submission.t()} | {:error, Error.t()}
  def by_download(token) do
    with {:ok, id, hash} <- Tokens.open(token),
         %Submission{} = s <- Repo.get(Submission, id),
         true <- Tokens.same?(s.download_hash, hash) and later?(s.download_expires_at) do
      {:ok, s}
    else
      _ -> {:error, Error.new(:not_found, "this link is invalid or has expired")}
    end
  end

  defp unlock(s, code, client) do
    %{"max_downloads" => max, "download_link_ttl_s" => ttl} = Forms.of(s).protection

    with true <- is_binary(code) and attempt?(s, :download_attempts),
         true <- Tokens.same?(s.download_code_hash, Tokens.code_hash(s, String.trim(code))),
         {:ok, link} <- DSR.download(s.env_id, s.dsr_id, ttl),
         {1, _} <-
           Repo.update_all(from(x in Submission, where: x.id == ^s.id and x.downloads < ^max),
             set: [download_attempts: 0],
             inc: [downloads: 1]
           ) do
      Audit.SensitiveRead.record(
        %{kind: "link", id: s.id},
        "dsr.export_downloaded",
        target(s),
        %{resource_id: s.dsr_id, ip: client[:ip], user_agent: client[:user_agent]}
      )

      {:ok, link}
    else
      false -> {:error, wrong_code()}
      {0, _} -> {:error, Error.new(:gone, "the export was downloaded as often as allowed")}
      {:error, _} = e -> e
    end
  end

  # -- for `KetWeb.DataRequests`

  defdelegate burst(ip), to: Limits
  defdelegate base(), to: Mail
  defdelegate suggest(f, region), to: Input
  defdelegate form_token(f), to: Tokens, as: :form

  @doc "The status page of `s` (`status_token/1`)."
  @spec status_url(Submission.t()) :: String.t()
  def status_url(s), do: Mail.url("status", status_token(s))

  @doc "Whether submission `id` was made with form `f`."
  @spec of_form?(term(), Form.t()) :: boolean()
  def of_form?(id, f) do
    is_binary(id) and match?({:ok, _}, Ket.ID.decode(id, "dss")) and
      Repo.exists?(from(s in Submission, where: s.id == ^id and s.form_id == ^f.id))
  end

  # -- sweep (Jobs.Sweep)

  @doc "Marks unconfirmed submissions past their time `expired`, but one confirmed meanwhile. Returns how many."
  @spec expire(DateTime.t()) :: non_neg_integer()
  def expire(now \\ DateTime.utc_now()) do
    rows =
      Repo.all(
        from(s in Submission,
          where: s.status == "unverified" and s.expires_at < ^now,
          limit: 1_000
        )
      )

    for s <- rows, {:ok, s} <- [close(s, status: "expired")], reduce: 0 do
      n ->
        audit(s, "dsr_submissions.expired", %{status: ["unverified", "expired"]})
        n + 1
    end
  end

  @doc """
  Retention (14 §20): deletes spam after `dsr_submissions_spam` days and expired or rejected submissions after
  `dsr_submissions`; redacts accepted ones after `dsr_records`. Returns the rows handled.
  """
  @spec purge(DateTime.t()) :: non_neg_integer()
  def purge(now \\ DateTime.utc_now()) do
    envs = Repo.all(from(s in Submission, distinct: true, select: s.env_id))

    for id <- envs, env = Ket.Tenancy.get_environment(id), reduce: 0 do
      n ->
        days = Retention.effective(env)
        before = fn kind -> DateTime.add(now, -days[kind], :day) end
        q = from(s in Submission, where: s.env_id == ^id, limit: 1_000)
        spam = before.("dsr_submissions_spam")
        old = before.("dsr_submissions")
        records = before.("dsr_records")

        gone =
          Repo.all(
            from(s in q,
              where:
                (s.status == "spam" and s.inserted_at < ^spam) or
                  (s.status in ~w(expired rejected) and s.inserted_at < ^old)
            )
          )

        for s <- gone,
            Files.delete(s),
            do: forget(s)

        done =
          Repo.all(
            from(s in q,
              where: s.status == "accepted" and s.inserted_at < ^records,
              where: is_nil(s.redacted_at) and not is_nil(s.closed_at)
            )
          )

        for s <- done, do: redact(s)
        n + length(gone) + length(done)
    end
  end

  # not a spam row a member accepted meanwhile
  defp forget(s),
    do: Repo.delete_all(from(x in Submission, where: x.id == ^s.id and x.status == ^s.status))

  # -- webhooks, audit, jobs

  @doc "The webhook / Op view of a submission: nothing the requester typed."
  @spec object(Submission.t()) :: map()
  def object(s),
    do:
      Map.take(s, [
        :id,
        :form_id,
        :status,
        :request_type,
        :jurisdiction,
        :verified_via,
        :dsr_id,
        :source,
        :reason,
        :deadline_at,
        :inserted_at,
        :verified_at
      ])

  @doc "`dsr.overdue` for a submission no member decided on yet."
  @spec overdue(Submission.t(), String.t()) :: :ok
  def overdue(%{status: st} = s, stage) when st in @open,
    do: event("dsr.overdue", s, %{stage: stage, type: s.request_type, submission_id: s.id})

  def overdue(_s, _stage), do: :ok

  defp event(type, s, extra \\ %{}),
    do: Ket.Webhooks.enqueue(type, s.env_id, @system, Map.merge(object(s), extra))

  defp mail(s, kind, extra \\ %{}),
    do: insert_job(Jobs.Mail.new(%{"id" => s.id, "kind" => kind, "extra" => extra}))

  defp job(worker, s), do: insert_job(worker.new(%{"id" => s.id}))

  defp insert_job(changeset) do
    # every node with an app DB runs Oban; only tests run without one
    if Oban.whereis(Oban) != nil, do: {:ok, _} = Oban.insert(changeset)
    :ok
  end

  # writes only while the row still is what the caller read: of two callers one wins, the other gets a `conflict`
  defp update(s, fields) do
    q = from(x in Submission, where: x.id == ^s.id and x.status == ^s.status)

    q =
      Enum.reduce([:dsr_id, :info_requested_at, :closed_at], q, fn k, q ->
        case Map.fetch!(s, k) do
          nil -> from(x in q, where: is_nil(field(x, ^k)))
          v -> from(x in q, where: field(x, ^k) == ^v)
        end
      end)

    {n, _} = Repo.update_all(q, set: [updated_at: DateTime.utc_now()] ++ fields)
    now = Repo.get(Submission, s.id)

    if n == 1,
      do: {:ok, now},
      else:
        {:error,
         Error.new(:conflict, "the submission was changed meanwhile: load it again", %{
           status: now && now.status
         })}
  end

  # what the public or a job changed; a member's Op call writes its own entry
  defp audit(s, op, changes) do
    {:ok, _} =
      s
      |> target()
      |> Map.merge(%{
        actor_kind: "system",
        actor_id: "data_requests",
        op: op,
        resource_type: "dsr_submissions",
        resource_id: s.id,
        changes: changes
      })
      |> Audit.record()

    :ok
  end

  defp target(s) do
    f = Repo.get!(Form, s.form_id)
    %{org_id: f.org_id, project_id: f.project_id, env_id: f.env_id}
  end
end
