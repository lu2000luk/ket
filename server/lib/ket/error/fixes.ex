defmodule Ket.Error.Fixes do
  @moduledoc """
  Why each error happens and how to fix it (#616): one entry per code of `Ket.Error`, sharper cases for codes with
  many causes (`unavailable`, `forbidden`), and the facts of `details` (the missing permission, the seconds to
  wait). `Ket.Error.explain/1` puts them into the problem body, MCP results, the CLI and the generated reference.

  A fix is `text` plus what to act with: `command` (runs as is in a default compose install), `setting` (an env var
  or setting name), `page` (a dashboard route template and its name) and `docs` (a page below `docs/`).
  `scripts/ci/error-fixes.mjs` checks that every code has an entry and that pages, docs and variables exist.
  """

  @type fix :: %{
          required(:text) => String.t(),
          optional(:command) => String.t(),
          optional(:setting) => String.t(),
          optional(:page) => %{path: String.t(), label: String.t()},
          optional(:docs) => String.t()
        }

  @doctor "docker compose exec ket /opt/ket/bin/ket-entry doctor"
  @logs "docker compose logs --tail 100 ket"

  @members {"/$org/settings/members", "Members"}
  @keys {"/$org/settings/api-keys", "API keys"}
  @security {"/account/security", "Account security"}
  @sso {"/$org/settings/sso", "Single sign-on"}
  @health {"/admin/health", "Health"}
  @instance {"/admin/settings", "Instance settings"}
  @connectors {"/$org/$project/$env/connectors", "Connectors"}
  @integrations {"/$org/$project/$env/settings/integrations", "Integrations"}
  @scripts {"/$org/$project/$env/scripts", "Scripts"}
  @ai_status {"/$org/$project/$env/ai/status", "AI status"}
  @ai_providers {"/$org/$project/$env/ai/providers", "AI providers"}
  @ai_models {"/$org/$project/$env/ai/models", "AI models"}
  @backups {"/admin/backups", "Backups"}

  # code => {cause, fix text, options}
  defp entries do
    %{
      invalid_input:
        {"One or more fields hold a value this action does not accept.",
         "Correct the fields named in the message, then send it again.",
         docs: "reference/errors.md"},
      invalid_id:
        {"The id is misspelled, cut off, or belongs to another kind of object (ids start with their kind, such as `env_` or `usr_`).",
         "Copy the id again from the object's page or menu.", []},
      input_required:
        {"The call left out a value it cannot guess.", "Fill in the missing field and try again.",
         []},
      unauthenticated:
        {"The request carried no key or session, or the one it carried was revoked, has expired or is for another environment.",
         "Sign in again. For an API call, send `Authorization: Bearer <key>` with a key that is still active.",
         page: @keys, docs: "admin/troubleshooting.md#a-key-or-token-is-refused"},
      invalid_credentials:
        {"No member has this email with this password.",
         "Check the email and password. An owner can set a new password from the server.",
         command:
           "docker compose exec -it ket /opt/ket/bin/ket-entry admin create you@example.com --reset",
         docs: "admin/members.md#lost-passwords-and-lost-second-factors"},
      totp_required:
        {"The account has two-factor sign-in on.",
         "Enter the 6-digit code of your authenticator app, or a recovery code.",
         docs: "admin/sso-and-2fa.md"},
      invalid_totp:
        {"Codes change every 30 seconds and a recovery code works once. A device clock that is off makes every code wrong.",
         "Enter the newest code. When it keeps failing, set the device's clock to automatic or use a recovery code.",
         docs: "admin/members.md#lost-passwords-and-lost-second-factors"},
      two_factor_required:
        {"The organization requires two-factor sign-in and this account has none.",
         "Turn it on for your account, then open the page again.",
         page: @security, docs: "admin/sso-and-2fa.md"},
      sso_required:
        {"The organization accepts only sessions of its identity provider.",
         "Sign out, then choose Continue with SSO. Owners can still use a password.",
         docs: "admin/sso-and-2fa.md"},
      sso_failed:
        {"The answer of the identity provider had a wrong signature, issuer, audience or nonce, or the sign-in took too long.",
         "Start the sign-in again. When it repeats, compare the issuer, client id and secret of the connection with the provider.",
         page: @sso, docs: "admin/sso-and-2fa.md"},
      sso_no_account:
        {"The connection does not create accounts on first sign-in, and no member has this email.",
         "Ask an admin to add you, or turn on account creation on the connection.",
         page: @sso, docs: "admin/troubleshooting.md#sign-in"},
      sso_email_unverified:
        {"The identity provider sent the email without `email_verified`, so Ket cannot trust it.",
         "Verify the email at the identity provider, or make it send the `email_verified` claim.",
         docs: "admin/troubleshooting.md#sign-in"},
      sso_domain_not_allowed:
        {"The connection lists the email domains it accepts, and this one is not among them.",
         "Sign in with an address of an allowed domain, or add the domain to the connection.",
         page: @sso, docs: "admin/sso-and-2fa.md#verified-domains"},
      reauth_required:
        {"This action is protected and your last sign-in is more than a few minutes old.",
         "Confirm your password (or sign in through SSO again), then repeat the action.",
         docs: "admin/sso-and-2fa.md"},
      forbidden:
        {"Your role, or the key's scopes and grants, do not cover this.",
         "Ask an owner or admin of the organization for a role that does, or use a key that covers it.",
         page: @members, docs: "admin/troubleshooting.md#a-member-cannot-see-something"},
      identity_unverified:
        {"This key trusts a user id only together with a signed token, and none or an invalid one was sent.",
         "Sign a `ket-user-token` for the user in your backend and pass it to the SDK.",
         docs: "recipes/identity-verification/README.md"},
      not_found:
        {"It was deleted, its id or name is wrong, or your role does not include it.",
         "Check the id and that the right project and environment are open. Ask an admin when you should have access.",
         docs: "admin/troubleshooting.md#a-member-cannot-see-something"},
      conflict:
        {"Someone changed or created the same thing first, or it is in a state that does not allow this.",
         "Reload to see the current state, then try again.", []},
      confirmation_required:
        {"An AI model asked for a change that needs a person's approval.",
         "Open the approval and decide.", docs: "admin/mcp.md#confirmations"},
      approval_required:
        {"The environment is protected: another member must approve this change.",
         "Ask a second member with the same permission to approve it.",
         page: {"/$org/$project/$env/deploy-requests", "Requests"},
         docs: "admin/environments.md#approvals"},
      approval_pending:
        {"No member has decided on the change yet.", "Approve or reject it, then call again.",
         docs: "admin/mcp.md#confirmations"},
      rejected_by_user:
        {"A member rejected the change.",
         "Change the proposal to what the member wants and ask again.",
         docs: "admin/mcp.md#confirmations"},
      unavailable:
        {"A service Ket depends on did not answer: a database, the object storage or another node.",
         "Try again in a moment. When it repeats, check the health page or run the doctor, which names the service.",
         command: @doctor,
         page: @health,
         docs: "hosting/troubleshooting.md#readiness-stays-at-503"},
      compute_failed:
        {"The script that computes this value failed or ran out of time.",
         "Open the script's invocations to see its error.",
         page: @scripts, docs: "scripts/troubleshooting.md"},
      script_error:
        {"The script threw an error or returned a value of the wrong shape.",
         "Open the script's invocations to see the error and the line, fix it and deploy again.",
         page: @scripts, docs: "scripts/troubleshooting.md"},
      script_load_error:
        {"The script's version could not be loaded: its bundle is missing or fails while it starts.",
         "Fix code that runs outside a hook, then save and deploy a new version.",
         page: @scripts, docs: "scripts/troubleshooting.md"},
      script_timeout:
        {"The hook did not finish before its deadline.",
         "Move slow work to a `.background` hook or raise the hook's `timeoutMs`.",
         page: @scripts, docs: "scripts/troubleshooting.md"},
      script_killed:
        {"The script used more CPU time or memory than it may, so the watchdog stopped it.",
         "Look for an endless loop or a large value kept in memory. The limits of the node are settings.",
         setting: "KET_WORKERD_MEMORY_MAX", page: @scripts, docs: "hosting/script-limits.md"},
      script_quarantined:
        {"This version was stopped by the watchdog several times in a row and no longer runs.",
         "Roll back to an earlier version, or fix the script and deploy a new one.",
         page: @scripts, docs: "scripts/troubleshooting.md"},
      script_rejected:
        {"Every script process is at its limit of calls in flight.",
         "Try again. When it repeats, raise the limit or the number of processes.",
         setting: "KET_SCRIPTS_MAX_INFLIGHT", docs: "hosting/script-limits.md"},
      script_overloaded:
        {"The script process has more work queued than it can take.",
         "Try again. When it repeats, run more processes.",
         setting: "KET_WORKERD_PROCS", docs: "hosting/script-limits.md"},
      script_crashed:
        {"The script process exited while the call ran, usually because it ran out of memory.",
         "Try again. When it repeats, read the server log and raise the memory limit.",
         command: @logs, setting: "KET_WORKERD_MEMORY_MAX", docs: "hosting/script-limits.md"},
      script_unavailable:
        {"No script process is ready on the node: it is still starting, or it keeps failing to start.",
         "Try again in a few seconds. When it repeats, the server log says why it does not start.",
         command: @logs, page: @health, docs: "hosting/troubleshooting.md#scripts"},
      script_host_error:
        {"The script process answered something Ket could not read.",
         "Try again. When it repeats, the server log has the details of the request id.",
         command: @logs, docs: "scripts/troubleshooting.md"},
      hook_failed:
        {"A hook this action waits for failed or timed out, and it is set to stop the action.",
         "Open the script's invocations to see its error, or set the hook's `onError` to `open`.",
         page: @scripts, docs: "scripts/troubleshooting.md"},
      forbidden_capability:
        {"The script called something its deployment was not granted.",
         "Add the capability to the script's `capabilities`, deploy it and approve the new grant.",
         page: @scripts, docs: "scripts/troubleshooting.md"},
      quota_exceeded:
        {"The invocation used up one of its limits (calls, response bytes or the caller's budget).",
         "Do less in one invocation: ask for smaller pages, or split the work over several jobs.",
         docs: "hosting/script-limits.md"},
      upstream_unreachable:
        {"The address the script called does not resolve, refused the connection or redirected too often.",
         "Check the URL, and that the server Ket runs on can reach it.",
         docs: "scripts/troubleshooting.md"},
      read_only_cached_hook:
        {"The hook declares `deps`, so its result is cached and it may only read.",
         "Move the write to a `.background` hook, or remove `deps`.",
         docs: "scripts/troubleshooting.md"},
      method_not_allowed:
        {"The address exists but takes another HTTP method.",
         "Use the method the API reference names for it.", docs: "reference/api/README.md"},
      gone:
        {"Links, uploads and approvals are kept for a limited time, and this one is over.",
         "Create a new one.", []},
      limit_exceeded:
        {"The project or environment already holds the most of these it may.",
         "Delete ones you no longer use, then add this one.", []},
      invalid_frame:
        {"The body is not a complete Ket ingest frame. A proxy that changes bodies can break one.",
         "Update the SDK. When it repeats, send the events past the proxy once to compare.",
         docs: "guides/troubleshooting.md#events"},
      unsupported_wire_version:
        {"The SDK is newer or much older than this server.",
         "Upgrade Ket, or use the SDK version of the server's release.",
         docs: "hosting/upgrades.md"},
      unsupported_section:
        {"The SDK is newer than this server.",
         "Upgrade Ket, or use the SDK version of the server's release.",
         docs: "hosting/upgrades.md"},
      unsupported_value:
        {"A property holds a type that cannot be stored.",
         "Send strings, numbers, booleans, lists and objects only.",
         docs: "guides/troubleshooting.md#events"},
      batch_too_large:
        {"A batch holds at most 1000 events.", "Split the batch into smaller ones.",
         docs: "guides/troubleshooting.md#events"},
      request_timeout:
        {"The upload was too slow: the body did not arrive in time.",
         "Check the connection and try again, with a smaller body when you can.", []},
      payload_too_large:
        {"The body is over the size this address accepts.",
         "Send less at once. When a proxy in front of Ket answers this, raise its body limit.",
         docs: "hosting/reverse-proxy.md"},
      unsupported_codec:
        {"The body uses a compression this server does not read.",
         "Send it uncompressed, or with gzip, br or zstd.", docs: "reference/errors.md"},
      unsupported_dict:
        {"The SDK compressed with a dictionary of another release.",
         "Upgrade Ket, or use the SDK version of the server's release.",
         docs: "hosting/upgrades.md"},
      misdirected_request:
        {"The load balancer sent the request to a node that does not run the role it needs.",
         "Route this path to a node with that role, or give the node the role.",
         setting: "KET_ROLES", docs: "hosting/how-ket-runs.md"},
      rate_limited:
        {"Too many requests arrived in a short time.", "Wait a moment, then try again.", []},
      render_busy:
        {"The node draws only a few exports at once, and every slot is in use.",
         "Try again in a few seconds, or allow more at once.",
         setting: "KET_RENDER_MAX_CONCURRENCY",
         docs: "guides/troubleshooting.md#exports-and-reports"},
      render_failed:
        {"The chart could not be drawn from this data.",
         "Try another format, or a smaller date range or breakdown.",
         command: @logs, docs: "guides/troubleshooting.md#exports-and-reports"},
      connector_error:
        {"Your database refused the query or could not be reached.",
         "Read the database's message above, fix the query or the connector, and test the connector.",
         page: @connectors, docs: "admin/connectors.md"},
      deadline_exceeded:
        {"The work took longer than it may.",
         "Ask for less at once: a shorter date range, fewer rows or a simpler query.",
         docs: "guides/troubleshooting.md#insights"},
      capability_missing:
        {"The analytics database of this install cannot run one of the query's functions.",
         "Rewrite that part of the query, or move the install to a backend that has it.",
         command: "ket migrate --help", docs: "hosting/analytics-backends.md"},
      tail_limit:
        {"Each open Live events view holds one stream, and all of them are in use.",
         "Close another Live events tab and try again.", []},
      query_concurrency:
        {"Other queries are still running, and only a few run at once.",
         "Wait for them to finish or cancel one, then run this again.",
         docs: "guides/troubleshooting.md#insights"},
      query_timeout:
        {"The query read more data than fits into its time limit.",
         "Choose a shorter date range, add a filter on the event name, or allow sampling. An admin can raise the time limit.",
         setting: "KET_QUERY_TIMEOUT_S", docs: "guides/troubleshooting.md#insights"},
      query_limit:
        {"The query went over its limit of rows or memory.",
         "Choose a shorter date range, a filter, or a breakdown with fewer values. An admin can raise the memory limit.",
         setting: "KET_QUERY_MEMORY_MAX_BYTES", docs: "guides/troubleshooting.md#insights"},
      query_cancelled:
        {"It was cancelled, or the page that asked for it closed.", "Run it again.", []},
      query_failed:
        {"The analytics database refused the query.",
         "In the SQL editor, fix the place the message names. For an insight, try a smaller date range and check the database.",
         command: @doctor, docs: "hosting/troubleshooting.md#the-sql-editor-answers-an-error"},
      native_work_exceeded:
        {"The analysis covers more users or events than one run may.",
         "Choose a shorter date range or a smaller cohort.",
         docs: "guides/troubleshooting.md#insights"},
      budget_exceeded:
        {"The AI budget that covers this request is spent for its period.",
         "Raise the budget, or wait for its next period.",
         page: {"/$org/$project/$env/ai/budgets", "AI budgets"},
         docs: "guides/troubleshooting.md#ai-gateway"},
      model_not_allowed:
        {"The key, or the policy of the environment, lists the models it may use, and this one is not among them.",
         "Add the model to the key, or call one it allows.",
         page: {"/$org/$project/$env/ai/keys", "AI keys"},
         docs: "guides/troubleshooting.md#ai-gateway"},
      unknown_model:
        {"No alias or provider of this environment has a model of this name.",
         "Check the spelling, or add an alias with a target for it.",
         page: @ai_models, docs: "guides/troubleshooting.md#ai-gateway"},
      unsupported_feature:
        {"The model or provider behind this request cannot do what it asks for.",
         "Choose another model, or leave out the feature the message names.",
         page: @ai_models, docs: "guides/ai-gateway.md"},
      guardrail_blocked:
        {"A guardrail matched the text of the request or the answer.",
         "Change the text, or the guardrail when it is too strict.",
         page: {"/$org/$project/$env/ai/guardrails", "Guardrails"}, docs: "guides/ai-gateway.md"},
      context_length_exceeded:
        {"The conversation and the tools together are longer than the model can read.",
         "Shorten the input, start a new conversation, or use a model with a larger context.",
         page: @ai_models, docs: "guides/ai-gateway.md"},
      no_healthy_target:
        {"Every provider of this model failed recently and is cooling down.",
         "See which provider fails and why, then try again or add another target.",
         page: @ai_status, docs: "guides/troubleshooting.md#ai-gateway"},
      upstream_timeout:
        {"The provider accepted the request and did not answer in time.",
         "Try again, or raise the alias's timeout. The status page shows whether the provider is slow for everyone.",
         page: @ai_status, docs: "guides/troubleshooting.md#ai-gateway"},
      provider_auth_failed:
        {"The provider's API key stored in Ket is wrong, revoked or out of credit.",
         "Enter a working key on the provider's page and test it.",
         page: @ai_providers, docs: "guides/troubleshooting.md#ai-gateway"},
      provider_script_failed:
        {"The script that converts requests for this custom provider failed.",
         "Open the script's invocations to see its error.",
         page: @scripts, docs: "scripts/troubleshooting.md"},
      upstream_error:
        {"An outside service answered with an error, or the connection to it broke.",
         "Try again. When it repeats, check that service's status and the credentials Ket has for it.",
         docs: "guides/troubleshooting.md#ai-gateway"},
      invalid_model_variant:
        {"The part after the `:` of the model name is not a known variant.",
         "Remove the suffix, or use one the AI gateway guide lists.",
         docs: "guides/ai-gateway.md"},
      alias_loop:
        {"A `resolveAlias` hook keeps answering with another placeholder.",
         "Make the hook return a real model within 3 steps.",
         page: @scripts, docs: "guides/ai-gateway.md"},
      output_expired:
        {"Providers keep generated files for a short time, and Ket stores them only when told to.",
         "Generate it again. Turn on media storage in the AI settings to keep outputs.",
         page: {"/$org/$project/$env/ai/settings", "AI settings"}, docs: "guides/ai-gateway.md"},
      invalid_request:
        {"The app sent a sign-in request with a missing or doubled parameter.",
         "Start the connection again from the app. When it repeats, update the app.",
         docs: "admin/mcp.md#signing-in"},
      invalid_client:
        {"Ket does not know this app, or its secret is wrong. Apps nobody used for a while are removed.",
         "Remove the Ket connection in the app and add it again.",
         docs: "admin/mcp.md#signing-in"},
      invalid_grant:
        {"The sign-in code or refresh token was used already or has expired.",
         "Sign in to Ket again from the app.", docs: "admin/mcp.md#signing-in"},
      unauthorized_client:
        {"The app registered without the way of signing in it now uses.",
         "Remove the Ket connection in the app and add it again.",
         docs: "admin/mcp.md#signing-in"},
      unsupported_grant_type:
        {"Ket signs apps in with an authorization code or a refresh token only.",
         "Use the authorization code flow with PKCE.", docs: "admin/mcp.md#signing-in"},
      unsupported_response_type:
        {"Ket answers sign-in requests with a code only.", "Use `response_type=code`.",
         docs: "admin/mcp.md#signing-in"},
      invalid_scope:
        {"The app asked for a permission Ket does not have or does not give to apps.",
         "Ask only for the scopes the server metadata lists.", docs: "admin/mcp.md#signing-in"},
      invalid_target:
        {"The app signed in for another address than this server's.",
         "Use the exact MCP address of this instance, and set the public URL to the address people use.",
         setting: "KET_PUBLIC_URL", docs: "admin/mcp.md#signing-in"},
      invalid_redirect_uri:
        {"The app asked to return to an address it did not register.",
         "Remove the Ket connection in the app and add it again.",
         docs: "admin/mcp.md#signing-in"},
      invalid_client_metadata:
        {"The app registered itself with a field Ket does not accept.",
         "Update the app, or use a personal access token instead.",
         page: @keys, docs: "admin/mcp.md#tokens"},
      access_denied:
        {"The request to connect the app was declined.",
         "Connect again from the app and choose Allow.", docs: "admin/mcp.md#signing-in"},
      precondition_failed:
        {"The agent skipped a step it must do before this one, such as a dry run.",
         "Do the step the message names first, then repeat the call.", docs: "admin/agent.md"},
      backup_format_too_new:
        {"The backup was written by a newer version of Ket.",
         "Upgrade this server to that version or later, then restore.",
         page: @backups, docs: "hosting/backups.md#errors"},
      backup_format_unknown:
        {"The file is not a Ket backup, or it was changed after the download.",
         "Choose the `.ketbak` file as Ket wrote it.",
         page: @backups, docs: "hosting/backups.md#errors"},
      backup_critical_unknown:
        {"The backup holds data this version of Ket does not know and must not skip.",
         "Upgrade this server to the version that wrote it, then restore.",
         page: @backups, docs: "hosting/backups.md#errors"},
      backup_schema_too_new:
        {"The backup comes from a newer version of Ket than this server.",
         "Upgrade this server to that version or later, then restore.",
         page: @backups, docs: "hosting/backups.md#errors"},
      backup_key_failed:
        {"The backup is encrypted with a key or passphrase this server does not have.",
         "Put the old key back into the list, or enter the passphrase of the plan.",
         setting: "KET_ENCRYPTION_KEYS", docs: "hosting/backups.md#lost-keys"},
      backup_hash_mismatch:
        {"The file is damaged: the bytes differ from what Ket wrote.",
         "Download it again. When it repeats, restore another backup.",
         page: @backups, docs: "hosting/backups.md#errors"},
      restore_mismatch:
        {"Some restored tables hold other row counts or hashes than the backup's manifest.",
         "The restore's report names the tables. Restore again, or go back to the backup made before it.",
         page: @backups, docs: "hosting/backups.md#errors"},
      template_invalid:
        {"The message has a mistake: Liquid, MJML, an unknown variable or a missing unsubscribe link.",
         "Fix the places the message names, then save again.",
         page: {"/$org/$project/$env/messaging/templates", "Templates"}, docs: "guides/growth.md"},
      maintenance:
        {"An admin turned maintenance mode on, or a restore is running.",
         "Wait until it ends. An admin can end it on the instance settings page.",
         page: @instance, docs: "admin/instance-settings.md#maintenance-mode"},
      migrating:
        {"The project's scripts are moving between Ket's repository and a forge.",
         "Try again in a minute. The Git settings show how far the move is.",
         page: {"/$org/$project/$env/settings/git", "Git"},
         docs: "guides/git-forge-primary.md#move-with-your-history"},
      protocol_unsupported:
        {"The KRM agent and this server are too many versions apart.",
         "Update the older one of the two.", docs: "hosting/upgrades.md"},
      peer_upgrade_required:
        {"The calling Ket instance is older than this one still accepts.",
         "Update the calling instance to the version of this one, then try again.",
         docs: "hosting/upgrades.md"},
      peer_identity_changed:
        {"The address or share key now leads to another Ket instance than the one it was paired with: it was moved, reinstalled or restored, or someone else answers there.",
         "Ask the other instance's admin whether that is expected. If it is, confirm it: `ket_peers.handshake` with `confirm_instance_id` on the calling side, `ket_shares.update` with `reset_peer` on the sharing side.",
         docs: "guides/ket-to-ket.md"},
      peer_schema_changed:
        {"The other Ket instance was updated or changed what it shares since its schemas were read.",
         "Run `ket_peers.handshake` for this connection to read them again, then repeat the call.",
         docs: "guides/ket-to-ket.md"},
      internal:
        {"Something failed that Ket did not expect.",
         "Try again. When it repeats, search the server log for the request id.",
         command: @logs, docs: "guides/troubleshooting.md"}
    }
  end

  # sharper cases of a code: `{code, reasons and message parts, cause, fix text, options}`; the first match wins
  defp cases do
    [
      # --- unavailable
      {:unavailable,
       [
         "feedback store",
         "analytics",
         "identity store",
         "event log",
         "results query",
         "subject set",
         "metric could not be read",
         "profile could not be read",
         "shard partition",
         "SQL editor setup",
         "still running: call again"
       ], "The analytics database (ClickHouse, Doris or DuckDB) did not answer.",
       "Check that it runs and that its URL and password are right. The doctor names what is wrong.",
       command: @doctor,
       setting: "KET_CH_URL",
       page: @health,
       docs: "hosting/troubleshooting.md#readiness-stays-at-503"},
      {:unavailable,
       [
         "shedding load",
         "ingest is unavailable",
         "in flight",
         "no edge node took",
         "shutting down"
       ],
       "The node takes no more work right now: it is stopping, its disk is nearly full, or too many requests run at once.",
       "The SDKs retry on their own. When it lasts, free disk space or raise the limits.",
       setting: "KET_INGEST_MAX_INFLIGHT",
       page: @health,
       docs: "hosting/troubleshooting.md#ingest-answers-503"},
      {:unavailable, ["KET_KMS_URI"], "The key service did not answer or refused the call.",
       "Check that it is reachable and that Ket's credentials may use the key.",
       setting: "KET_KMS_URI",
       docs: "hosting/operations.md#encryption-keys-for-secrets-ket_encryption_keys-ket_kms_uri"},
      {:unavailable, ["encryption key", "vault", "KET_ENCRYPTION_KEYS", "no_key"],
       "Ket stores secrets only encrypted, and no encryption key is set.",
       "Generate a key, set it on the server and restart Ket.",
       command: "echo \"k1:$(openssl rand -base64 32)\"",
       setting: "KET_ENCRYPTION_KEYS",
       docs: "hosting/configuration.md#generating-the-keys"},
      {:unavailable, ["decrypt", "value unreadable", "passphrase could not be unwrapped"],
       "The stored secret was encrypted with a key that is no longer on the server.",
       "Put the old key back into the list and restart, or enter the secret again.",
       setting: "KET_ENCRYPTION_KEYS", docs: "hosting/troubleshooting.md#scripts"},
      {:unavailable, ["KET_SECRET_KEY_BASE"], "The server runs without its base secret.",
       "Set it to 64 or more random characters and restart.",
       command: "openssl rand -base64 64 | tr -d '\\n'",
       setting: "KET_SECRET_KEY_BASE",
       docs: "hosting/configuration.md#what-you-must-set"},
      {:unavailable, ["KET_PLUGINS_DIR", "KET_PLUGINS_ENABLED"],
       "Elixir plugins are off on this server.",
       "Set the plugins directory, turn plugins on and restart.",
       setting: "KET_PLUGINS_DIR", docs: "admin/troubleshooting.md#instance-settings"},
      {:unavailable, ["KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS"],
       "The server does not allow changing plugin files from here.",
       "Set the variable to true and restart, or change the files on the server.",
       setting: "KET_ALLOW_DASHBOARD_UPLOAD_ELIXIR_PLUGINS",
       docs: "admin/troubleshooting.md#instance-settings"},
      {:unavailable, ["KET_ALLOW_DASHBOARD_RESTART"],
       "The server does not allow restarts from here.",
       "Restart the container yourself, or set the variable to true.",
       command: "docker compose restart ket",
       setting: "KET_ALLOW_DASHBOARD_RESTART",
       docs: "admin/instance-settings.md#restart-the-instance"},
      {:unavailable, ["KET_PROXY_RANGES_AUTO_UPDATE"],
       "Updates of the proxy address lists are off on this server.",
       "Set the variable to true and restart, or keep the bundled lists.",
       setting: "KET_PROXY_RANGES_AUTO_UPDATE", docs: "hosting/reverse-proxy.md"},
      {:unavailable,
       [
         "object storage",
         "bundle",
         "sources",
         "object of the export",
         "objects not deleted",
         "could not be stored",
         "could not store",
         "could not be written",
         "stored body",
         "tarball",
         "git tree",
         "evidence pack",
         "screenshots not deleted",
         "trace could not"
       ],
       "The object storage could not be read or written: it is full, unreachable or not writable.",
       "Check the free space and the storage address. The doctor tests both.",
       command: @doctor,
       setting: "KET_STORAGE_URL",
       page: @health,
       docs: "hosting/operations.md#object-storage-and-ad-hoc-exports-ket_storage_url"},
      {:unavailable,
       [
         "scripts node",
         "scripts runtime",
         "runs scripts",
         "bridge",
         "workerd",
         "scratch run",
         "secrets.get returned",
         "hook jobs"
       ], "No node that runs scripts answered.",
       "Try again in a few seconds. When it repeats, check that a node has the `scripts` role and read the server log.",
       command: @logs,
       setting: "KET_ROLES",
       page: @health,
       docs: "hosting/troubleshooting.md#scripts"},
      {:unavailable, ["symbolizer"],
       "The program that reads debug symbols is missing or crashed.",
       "Try again. When it repeats, raise its memory limit; the server log says why it stopped.",
       command: @logs,
       setting: "KET_SYMBOLIZER_MEMORY_MAX",
       docs: "hosting/script-limits.md#crash-symbolizer"},
      {:unavailable, ["npm registry"],
       "The server cannot download packages: no internet access, or the registry is down.",
       "Allow the server to reach the registry, or set one it can reach.",
       setting: "KET_UI_NPM_REGISTRY", docs: "hosting/configuration.md"},
      {:unavailable, ["UI vendor", "vendored package"],
       "The packages bundled for UI Kit are missing or were changed.",
       "Unset the directory to use the ones of the image, or fill it again.",
       setting: "KET_UI_VENDOR_DIR", docs: "hosting/configuration.md"},
      {:unavailable,
       [
         "queued",
         "could not start",
         "restore #",
         "backup",
         "snapshot",
         "staging",
         "restore failed",
         "work dir",
         "cannot create"
       ],
       "The job could not start or finish: the app database is busy, or the disk is full or not writable.",
       "Free disk space and try again. The doctor checks the databases and the disks.",
       command: @doctor, page: {"/admin/queues", "Job queues"}, docs: "hosting/troubleshooting.md"},
      {:unavailable, ["disabled"], "It was turned off in this environment.",
       "Turn it on in its settings, then try again.", []},
      {:unavailable, ["circuit_open", "circuit open", "restarting its pool", "no driver"],
       "The last calls to this database failed, so Ket waits before it tries again.",
       "Fix the database or the connector's address, then test the connector.",
       page: @connectors, docs: "admin/connectors.md"},
      {:unavailable, ["Grafana"], "Grafana did not answer, or refused the request.",
       "Check the address and the token of the Grafana integration, then test it.",
       page: @integrations, docs: "admin/integrations/README.md"},
      {:unavailable, ["streams"], "This environment has as many open streams as it may.",
       "Close idle clients. SDKs fall back to polling until a stream is free.",
       docs: "guides/feature-flags.md"},
      {:unavailable, ["docs MCP"], "The docs MCP server failed three times in a row.",
       "Ket reads the bundled docs until it answers again. Test it in the docs settings.",
       page: {"/admin/docs", "Docs"}, docs: "admin/troubleshooting.md#docs-settings"},
      {:unavailable, ["render worker"], "This server cannot draw this file format.",
       "Export as SVG, CSV or XLSX, or use the PNG download of the chart.",
       docs: "guides/troubleshooting.md#exports-and-reports"},
      {:unavailable, ["not materialized"],
       "The cohort has never been computed in this environment.",
       "Open the cohort and recompute it, then try again.",
       page: {"/$org/$project/$env/cohorts", "Cohorts"}, docs: "guides/cohorts.md"},
      # --- forbidden
      {:forbidden,
       [
         "egress_blocked",
         "egress blocked",
         "egress policy",
         "egress_denied",
         "egress_not_allowed"
       ],
       "Ket does not call private or blocked addresses, so nobody can use it to reach your internal network.",
       "Use a public address, or allow this one for the connector or integration.",
       docs: "admin/connectors.md#keep-it-safe"},
      {:forbidden, ["read_only", "write access", "read-only", "readonly", "read access"],
       "The connector is set to read only here.",
       "Give the connector write access in this environment, or send a query that only reads.",
       page: @connectors, docs: "admin/connectors.md#keep-it-safe"},
      {:forbidden, ["origin is not allowed"],
       "The key works only on the web origins it lists, and this page's origin is not one of them.",
       "Add the origin (scheme, host and port) to the key.",
       page: @keys, docs: "admin/keys.md#restrict-a-key"},
      {:forbidden, ["secret key", "from secret keys only"],
       "Public keys are visible to everyone, so this address does not accept them.",
       "Call it from your backend with a `ket_sk_` key.",
       page: @keys, docs: "admin/keys.md#kinds"},
      {:forbidden, ["x-ket-csrf"], "The page is older than your session.",
       "Reload the page and try again.", []},
      {:forbidden, ["grants"], "The key was issued with grants, and they do not cover this.",
       "Create a key with the grants it needs. An existing key can only lose grants.",
       page: @keys, docs: "admin/keys.md#narrow-a-key-later"},
      {:forbidden, ["OTLP receiver is off"],
       "The environment does not accept OpenTelemetry data.",
       "Turn the receiver on in the ingest settings.",
       page: {"/$org/$project/$env/settings/ingest", "Ingest settings"},
       docs: "guides/opentelemetry.md"},
      {:forbidden, ["script_control_disabled"],
       "The flag does not let scripts change it in this environment.",
       "Turn on script control in the flag's settings.",
       page: {"/$org/$project/$env/flags", "Flags"}, docs: "guides/feature-flags.md"},
      {:forbidden, ["enrollment key", "monitor is disabled", "KRM tokens"],
       "The key of this machine does not allow it.",
       "Check the enrollment key and the monitor on the Nodes page.",
       page: {"/$org/$project/$env/nodes", "Nodes"}, docs: "hosting/krm/platform-monitors.md"},
      {:forbidden, ["pii:read"],
       "The field identifies people, and you may not see personal data here.",
       "Ask an admin for a role with `pii:read`.",
       page: @members, docs: "reference/permissions.md"},
      # --- connector_error
      {:connector_error, ["nxdomain", "does not resolve"],
       "The host name does not exist, or the server's DNS does not know it.",
       "Check the spelling of the host. From a container, use the service name or `host.docker.internal`, not `localhost`.",
       page: @connectors, docs: "admin/connectors.md"},
      {:connector_error, ["unauthorized", "authentication failed", "password"],
       "The database rejected the user or password.",
       "Enter the credentials again on the connector and test it.",
       page: @connectors, docs: "admin/connectors.md"},
      {:connector_error, ["cannot reach", "connect"],
       "Nothing answers at the connector's address: wrong host or port, a firewall, or the database is down.",
       "Check that the database runs and accepts connections from the Ket server, then test the connector.",
       page: @connectors, docs: "admin/connectors.md"},
      {:connector_error, ["reply_too_large", "larger than", "max_rows"],
       "The answer is larger than Ket reads at once.",
       "Ask for fewer rows or columns, or add a LIMIT.", docs: "admin/connectors.md#limits"},
      # --- upstream_error
      {:upstream_error, ["provider", "the model", "embedding", "classifier", "moderation"],
       "The AI provider answered with an error, or the connection to it broke.",
       "Try again. The status page shows whether the provider fails for everyone; add a second target to survive that.",
       page: @ai_status, docs: "guides/troubleshooting.md#ai-gateway"},
      # --- capability of the install
      {:unsupported_feature, ["ClickHouse analytics database"],
       "This part of Ket works only on ClickHouse.", "Move the analytics data to ClickHouse.",
       command: "ket migrate --help", docs: "hosting/migrate.md"},
      {:identity_unverified, ["user-scoped key"],
       "The key is made for one user at a time and needs that user's signed token.",
       "Sign a `ket-user-token` in your backend and send it with the request.",
       docs: "recipes/identity-verification/README.md"}
    ]
  end

  @doc "Every code with an entry."
  @spec codes() :: [atom()]
  def codes, do: Map.keys(entries())

  @doc "The cause and fix of a code, without the facts of one error (the generated reference)."
  @spec entry(atom()) :: %{cause: String.t(), fix: fix()} | nil
  def entry(code) do
    with {cause, text, opts} <- entries()[code], do: shape(cause, text, opts)
  end

  @doc "The sharper cases as `%{code, match, cause, fix}` (the generated reference and its checks)."
  @spec cases_reference() :: [map()]
  def cases_reference,
    do:
      for(
        {code, match, cause, text, opts} <- cases(),
        do: Map.merge(%{code: Atom.to_string(code), match: match}, shape(cause, text, opts))
      )

  @doc """
  The cause and fix of one error: `details.fix` when the call site knows better (`%{cause, text, command, ...}`),
  else the first case matching `details.reason` or the message, else the code's entry; then the facts of `details`.
  """
  @spec explain(atom(), String.t(), map(), 400..599) :: %{cause: String.t(), fix: fix()}
  def explain(code, message, details, status) do
    base = own(details) || match(code, message, details) || entry(code) || by_status(status)
    facts(base, code, details)
  end

  defp own(%{fix: %{cause: cause, text: _} = fix}),
    do: %{cause: cause, fix: Map.delete(fix, :cause)}

  defp own(_), do: nil

  defp match(code, message, details) do
    reason = to_reason(details[:reason])

    Enum.find_value(cases(), fn {c, match, cause, text, opts} ->
      if c == code and (reason in match or String.contains?(message, match)),
        do: shape(cause, text, opts)
    end)
  end

  defp to_reason(r) when is_binary(r), do: r
  defp to_reason(r) when is_atom(r) and not is_nil(r), do: Atom.to_string(r)
  defp to_reason(_), do: nil

  # what `details` knows more exactly than the registry
  defp facts(e, :forbidden, %{permission: p}) when is_binary(p),
    do: %{
      cause: "This needs the permission `#{p}`, and your role or key does not have it here.",
      fix: %{
        e.fix
        | text: "Ask an owner or admin for a role with `#{p}`, or use a key that has it."
      }
    }

  defp facts(e, :rate_limited, %{retry_after: s}) when is_integer(s) and s > 0,
    do: put_in(e.fix.text, "Wait #{seconds(s)}, then try again.")

  defp facts(e, _code, %{retry_after: s}) when is_integer(s) and s > 0,
    do: put_in(e.fix.text, "Wait #{seconds(s)}. " <> e.fix.text)

  defp facts(e, _code, _details), do: e

  defp seconds(1), do: "1 second"
  defp seconds(s) when s < 120, do: "#{s} seconds"
  defp seconds(s), do: "#{ceil(s / 60)} minutes"

  # a code no registry entry knows yet; CI refuses those in the source (scripts/ci/error-fixes.mjs)
  defp by_status(status) when status < 500, do: entry(:invalid_input)
  defp by_status(_), do: entry(:internal)

  defp shape(cause, text, opts) do
    fix =
      Enum.reduce(opts, %{text: text}, fn
        {:page, {path, label}}, acc -> Map.put(acc, :page, %{path: path, label: label})
        {k, v}, acc when k in [:command, :setting, :docs] -> Map.put(acc, k, v)
      end)

    %{cause: cause, fix: fix}
  end
end
