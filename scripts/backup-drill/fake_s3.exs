# The object store of the restore drill: Ket.Test.FakeS3 in the Ket image (bin/ket eval), as R2 or as Hugging Face.
# DRILL_S3_MODE: r2 | hf. DRILL_S3_CDN: the other host name of this container, where the hf profile redirects a
# download.
defmodule Boundary do
  # a compile-time dependency, so not in the release
  defmacro __using__(_opts), do: nil
end

{:ok, _} = Application.ensure_all_started(:bandit)
Code.compile_file(System.fetch_env!("DRILL_FAKE_S3"))

# in a variable: the module does not exist yet when this file is compiled
fake_s3 = Ket.Test.FakeS3

fake =
  fake_s3.start(
    mode: String.to_existing_atom(System.fetch_env!("DRILL_S3_MODE")),
    ip: :any,
    port: 9000,
    cdn_host: System.get_env("DRILL_S3_CDN")
  )

IO.puts("fake object store (#{System.fetch_env!("DRILL_S3_MODE")}) on port #{fake.port}")
Process.sleep(:infinity)
