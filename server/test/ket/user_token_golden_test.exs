defmodule Ket.UserTokenGoldenTest do
  # The token `ket.users.mintToken` of @ket/js/node and /edge mints for these inputs
  # (packages/sdk-js/test/server.test.ts): both sides must agree on the literal.
  use ExUnit.Case, async: true

  alias Ket.Keys.UserToken

  @secrets [{"kid_golden", "ket_idsec_golden_0123456789abcdef"}]
  @iat 1_795_168_800
  @token "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImtpZF9nb2xkZW4ifQ." <>
           "eyJzdWIiOiJ1c2VyXzQyIiwiZW52IjoiZW52X2dvbGRlbiIsImlhdCI6MTc5NTE2ODgwMCwiZXhwIjoxNzk1MTcyNDAwLCJraWQiOiJraWRfZ29sZGVuIn0." <>
           "VenI7eL8xPm6_a8-IRXLSwtF0g4vcK8XPhmKg94vRSQ"

  test "the SDK-minted golden token verifies" do
    assert UserToken.verify("env_golden", @token, @secrets, @iat + 60) == {:ok, "user_42"}

    assert UserToken.verify("env_golden", @token, @secrets, @iat + 3600 + 60) ==
             {:error, :expired}

    assert UserToken.verify("env_other", @token, @secrets, @iat) == {:error, :wrong_env}

    assert UserToken.verify("env_golden", @token, [{"kid_golden", "x"}], @iat) ==
             {:error, :bad_signature}
  end
end
