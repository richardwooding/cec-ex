defmodule CecPlayback.Vendor do
  @moduledoc """
  The TV vendor IDs (IEEE OUIs) that the device has quirks for, as
  `CecPlayback.tv_vendor_id/1` reports them. See "TV brands" in the
  `CecPlayback` docs.

  They are cec-playback's `VENDOR_*` constants, and the Go library's
  `Vendor*` ones.

  ## Examples

      case CecPlayback.tv_vendor_id(cec) do
        {:ok, vendor} when vendor == CecPlayback.Vendor.lg() -> :lg
        {:ok, nil} -> :not_known_yet
        {:ok, _other} -> :other
      end

      iex> CecPlayback.Vendor.lg()
      0x00E091
      iex> CecPlayback.Vendor.name(0x0000F0)
      :samsung
      iex> CecPlayback.Vendor.name(0x080046)
      nil
  """

  @vendors [
    samsung: 0x0000F0,
    toshiba: 0x000039,
    philips: 0x00903E,
    lg: 0x00E091,
    panasonic: 0x008045
  ]

  @typedoc "A 24-bit vendor ID."
  @type id :: 0..0xFFFFFF

  @typedoc "A vendor with quirks, by name."
  @type name :: :samsung | :toshiba | :philips | :lg | :panasonic

  @doc "Samsung (`0x0000F0`): Anynet+."
  @spec samsung() :: id()
  def samsung, do: @vendors[:samsung]

  @doc "Toshiba (`0x000039`)."
  @spec toshiba() :: id()
  def toshiba, do: @vendors[:toshiba]

  @doc "Philips (`0x00903E`)."
  @spec philips() :: id()
  def philips, do: @vendors[:philips]

  @doc "LG (`0x00E091`): SimpLink."
  @spec lg() :: id()
  def lg, do: @vendors[:lg]

  @doc "Panasonic (`0x008045`)."
  @spec panasonic() :: id()
  def panasonic, do: @vendors[:panasonic]

  @doc """
  All of them, as `{name, id}`.
  """
  @spec all() :: [{name(), id()}]
  def all, do: @vendors

  @doc """
  The name of a vendor ID that has quirks, or `nil` for any other (and
  for `nil`, as `CecPlayback.tv_vendor_id/1` gives before the TV answers).
  """
  @spec name(non_neg_integer() | nil) :: name() | nil
  for {name, id} <- @vendors do
    def name(unquote(id)), do: unquote(name)
  end

  def name(id) when is_integer(id) or is_nil(id), do: nil
end
