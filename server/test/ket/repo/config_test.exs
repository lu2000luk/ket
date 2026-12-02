defmodule Ket.Repo.ConfigTest do
  use ExUnit.Case, async: true

  alias Ket.Repo.{Lite, PG}

  test "postgres schemes pick the PG repo" do
    for url <- ["postgres://u:p@h:5432/db", "postgresql://u:p@h/db"] do
      assert {PG, opts} = Ket.Repo.config(url)

      assert {opts[:username], opts[:password], opts[:hostname], opts[:database]} ==
               {"u", "p", "h", "db"}
    end
  end

  test "an unparsable postgres URL fails without echoing the password" do
    error =
      assert_raise ArgumentError, fn -> Ket.Repo.config("postgres://u:s3cret@h/") end

    refute error.message =~ "s3cret"
  end

  test "file: picks a local libSQL file" do
    assert {Lite, opts} = Ket.Repo.config("file:/var/lib/ket/app.db")
    assert opts[:database] == "/var/lib/ket/app.db"
    refute opts[:uri]
  end

  test "libsql:// is Turso remote" do
    assert Ket.Repo.config("libsql://db.turso.io?authToken=t0k") ==
             {Lite, uri: "libsql://db.turso.io", auth_token: "t0k"}
  end

  test "libsql:// with tls=false talks plain HTTP to a private libsql-server" do
    assert Ket.Repo.config("libsql://ket-libsql:8080?authToken=t0k&tls=false") ==
             {Lite, uri: "http://ket-libsql:8080", auth_token: "t0k"}

    assert {Lite, opts} =
             Ket.Repo.config("libsql+replica://h:8080?authToken=t&path=/d/app.db&tls=false")

    assert opts[:uri] == "http://h:8080"
  end

  test "libsql+replica:// is an embedded replica synced with Turso" do
    assert Ket.Repo.config("libsql+replica://db.turso.io?authToken=t0k&path=/data/app.db") ==
             {Lite,
              database: "/data/app.db", uri: "libsql://db.turso.io", auth_token: "t0k", sync: true}
  end

  test "missing parts and unknown schemes fail without echoing the URL" do
    for url <- [
          "libsql://db.turso.io",
          "libsql+replica://db.turso.io?authToken=s3cret",
          "mysql://u:s3cret@h/db"
        ] do
      error = assert_raise ArgumentError, fn -> Ket.Repo.config(url) end
      refute error.message =~ "s3cret"
    end
  end
end
