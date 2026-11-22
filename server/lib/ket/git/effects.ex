defmodule Ket.Git.Effects do
  @moduledoc """
  The deploy side of a ref update (03 §21.4 steps 2–6), plugged into `Ket.Git.Apply.ref_update/4` with `effects:` by
  a context that depends on git (`Ket.Scripts.GitDeploy`). `ctx` carries `repo`, `project`, `actor`, `via`, `options`
  (push options `%{message, canary}`) and `current` (refs by name before the update).

  - `check/3` runs per ref after Apply's own checks, before any write: `{:ok, plan}` or `{:ng, reason}` (the build
    gate, a missing environment).
  - `commit/4` runs in the same savepoint right after the ref moved: `{:ok, %{deployment_ids, deploy_request_id,
    messages}}` (the first two go to `git_ref_log`, the messages to the pusher as `remote:` lines) or
    `{:error, reason}`, which undoes the ref move.
  """
  @callback check(ctx :: map(), update :: map(), before :: Ket.Git.Ref.t() | nil) ::
              {:ok, term()} | {:ng, String.t()}
  @callback commit(ctx :: map(), update :: map(), before :: Ket.Git.Ref.t() | nil, plan :: term()) ::
              {:ok, map()} | {:error, String.t()}
end
