defmodule KetSdk.TokenTest do
  # The literal server/test/ket/user_token_golden_test.exs verifies and @ket/js mints.
  use ExUnit.Case, async: true

  @secret %{env: "env_golden", kid: "kid_golden", secret: "ket_idsec_golden_0123456789abcdef"}
  @golden "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImtpZF9nb2xkZW4ifQ." <>
            "eyJzdWIiOiJ1c2VyXzQyIiwiZW52IjoiZW52X2dvbGRlbiIsImlhdCI6MTc5NTE2ODgwMCwiZXhwIjoxNzk1MTcyNDAwLCJraWQiOiJraWRfZ29sZGVuIn0." <>
            "VenI7eL8xPm6_a8-IRXLSwtF0g4vcK8XPhmKg94vRSQ"

  test "mints the golden token" do
    assert KetSdk.mint_user_token(@secret, "user_42", now: 1_795_168_800, ttl_s: 3600) == @golden
  end

  test "rejects a bad ttl or user id" do
    assert_raise ArgumentError, fn ->
      KetSdk.mint_user_token(@secret, "u", ttl_s: 7 * 86_400 + 1)
    end

    assert_raise ArgumentError, fn -> KetSdk.mint_user_token(@secret, "u", ttl_s: 0) end
    assert_raise ArgumentError, fn -> KetSdk.mint_user_token(@secret, "") end

    assert_raise ArgumentError, fn ->
      KetSdk.mint_user_token(@secret, String.duplicate("x", 201))
    end
  end
end
