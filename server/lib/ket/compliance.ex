defmodule Ket.Compliance do
  @moduledoc """
  Privacy and compliance controls (06 §5). Built so far: per-event consent enforcement at the edge
  (`Ket.Compliance.Consent`, 06 §5.3.3) and cookieless daily ids (`Ket.Compliance.Cookieless`, 06 §5.3.4).
  """
  use Boundary, deps: [Ket.ID, Ket.Repo, Ket.Tenancy], exports: [Consent, Cookieless]
end
