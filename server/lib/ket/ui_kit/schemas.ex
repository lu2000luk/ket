defmodule Ket.UiKit.Item do
  @moduledoc """
  A UI Kit item (`ui_items`, `uik_`, 19 §4.3): one `ui/<kind>/<name>` directory of the project repo, or a React
  email `templates/<key>/email.tsx`. Made the first time a pushed commit holds it; its versions are
  `Ket.UiKit.Version` rows.
  """
  use Ket.ID.Schema, prefix: "uik"

  @type t :: %__MODULE__{}

  schema "ui_items" do
    field :project_id, Ket.ID.Type, prefix: "prj"
    field :kind, :string
    field :path, :string
    field :title, :string
    timestamps()
  end
end

defmodule Ket.UiKit.Version do
  @moduledoc """
  One validated item tree (`ui_versions`, `uiv_`, 19 §4.2): keyed by `(item, tree_sha)`, where `tree_sha` is the
  item directory's tree id, or a sha1 over it and the trees of the components and kit it imports, so identical
  trees across branches and envs share one row. `commit_sha` is the first commit seen with it. `output` holds the
  manifest, entry, files, locales, variants, fixtures, imports and sizes (#374 adds the compiled files);
  `diagnostics` the warnings.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, Ket.ID.Type, prefix: "uiv", autogenerate: true}
  schema "ui_versions" do
    field :item_id, Ket.ID.Type, prefix: "uik"
    field :tree_sha, :string
    field :commit_sha, :string
    field :status, :string
    field :runtime, :string
    field :output, Ket.Types.JSON
    field :diagnostics, Ket.Types.JSON, default: []
    field :inserted_at, :utc_datetime_usec
  end
end

defmodule Ket.UiKit.EnvVersion do
  @moduledoc "What an env runs (`ui_env_versions`, 19 §4.3): per item the version of its deployed commit."
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ui_env_versions" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :item_id, Ket.ID.Type, prefix: "uik", primary_key: true
    field :version_id, Ket.ID.Type, prefix: "uiv"
    field :commit_sha, :string
    field :updated_at, :utc_datetime_usec
  end
end

defmodule Ket.UiKit.Binding do
  @moduledoc """
  An env binding (`ui_bindings`, 19 §11.1): the item that serves `slot` (`consent_banner`, `feedback_widget`,
  `crash_dialog`, `survey`, `survey:<srv_…>`, `survey_kit`, `survey_kit:<srv_…>`, `in_app`, `in_app:<message key>`),
  with optional `variants` (`{experiment | flag, map: {variant => variant key | null}}`).
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ui_bindings" do
    field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
    field :slot, :string, primary_key: true
    field :item_id, Ket.ID.Type, prefix: "uik"
    field :variants, Ket.Types.JSON
    field :updated_by, :string
    field :updated_at, :utc_datetime_usec
  end
end

defmodule Ket.UiKit.VendorPackage do
  @moduledoc """
  An npm package an instance admin vendored for UI Kit items (`ui_vendor_packages`, 19 §5, Op `ui_kit.vendor_add`):
  instance-wide, pinned for good (a new version is a new row). `sha256` names its tarball in `Ket.Storage`
  (`ui-vendor/<sha256>.tgz`); `integrity` is the registry's.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key false
  schema "ui_vendor_packages" do
    field :name, :string, primary_key: true
    field :version, :string, primary_key: true
    field :license, :string
    field :integrity, :string
    field :sha256, :string
    field :bytes, :integer
    field :files, :integer
    field :dependencies, Ket.Types.JSON, default: %{}
    field :added_by, :string
    field :inserted_at, :utc_datetime_usec
  end
end

defmodule Ket.UiKit.PreviewLink do
  @moduledoc """
  A preview link (`ui_preview_links`, `uip_`, 19 §13.6): one env, one version and variant, until `expires_at`
  (24 h at most). Its id is the token a page passes as `?ket_ui_preview=`; revoking deletes the row.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  @primary_key {:id, Ket.ID.Type, prefix: "uip", autogenerate: true}
  schema "ui_preview_links" do
    field :env_id, Ket.ID.Type, prefix: "env"
    field :version_id, Ket.ID.Type, prefix: "uiv"
    field :variant, :string
    field :created_by, :string
    field :expires_at, :utc_datetime_usec
  end
end
