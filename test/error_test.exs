defmodule CecPlayback.ErrorTest do
  use ExUnit.Case, async: true

  doctest CecPlayback.Error

  test "is an exception" do
    error = CecPlayback.Error.closed()
    assert error.code == :closed
    assert_raise CecPlayback.Error, "cec: device is closed", fn -> raise error end
  end
end
