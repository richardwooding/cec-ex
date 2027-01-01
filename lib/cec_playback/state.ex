defmodule CecPlayback.State do
  @moduledoc """
  The adapter's addresses, from `CecPlayback.state/1`.

    * `:connected` - whether a TV (a sink with a valid physical address) is
      present and a logical address is claimed.
    * `:physical_address` - the HDMI physical address as a tuple, such as
      `{1, 0, 0, 0}` for 1.0.0.0, or `nil` while no TV is connected.
    * `:logical_address` - the claimed CEC logical address (4, 8, 9 or 11
      for a playback device), or `nil` while none is claimed.
  """

  @type physical_address :: {0..15, 0..15, 0..15, 0..15}

  @type t :: %__MODULE__{
          connected: boolean(),
          physical_address: physical_address() | nil,
          logical_address: 0..14 | nil
        }

  defstruct connected: false, physical_address: nil, logical_address: nil

  @doc false
  # The NIF's {connected, phys :: 16-bit integer | nil, logical | nil}.
  @spec from_native({boolean(), non_neg_integer() | nil, non_neg_integer() | nil}) :: t()
  def from_native({connected, phys, logical}) do
    %__MODULE__{
      connected: connected,
      physical_address: physical_address_from_native(phys),
      logical_address: logical
    }
  end

  @doc false
  # The NIF's 16-bit physical address (nil for f.f.f.f) as a tuple.
  @spec physical_address_from_native(non_neg_integer() | nil) :: physical_address() | nil
  def physical_address_from_native(nil), do: nil
  def physical_address_from_native(phys), do: physical_address(phys)

  defp physical_address(<<a::4, b::4, c::4, d::4>>), do: {a, b, c, d}
  defp physical_address(n) when is_integer(n), do: physical_address(<<n::16>>)
end
