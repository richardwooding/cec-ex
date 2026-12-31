defmodule CecPlayback.Error do
  @moduledoc """
  An error from `CecPlayback`.

  Functions return it as `{:error, %CecPlayback.Error{}}`; it is also an
  exception, so it can be raised.

  `:code` says what kind of error it is:

    * `:unsupported` - not Linux: the kernel CEC framework is unavailable
      (on macOS, so that applications can be developed there).
    * `:io` - a system call failed. `:errno` is the POSIX error as an atom,
      such as `:enoent` (no such device node), `:eacces` (no permission: add
      the user to the `video` group) or `:ebusy` (another program holds the
      adapter), or the error number when it has no name here; `:syscall`
      says what was being done, such as `"open"` or `"set log addrs"`.
    * `:device` - the adapter reported an error or hang-up (for example a
      USB adapter was unplugged).
    * `:closed` - the device is closed.
    * `:other` - anything else from the native layer.

  ## Examples

      iex> {:error, error} = CecPlayback.start(path: "/dev/cec-missing")
      iex> error.code in [:io, :unsupported]
      true
  """

  @typedoc "What kind of error this is."
  @type code :: :unsupported | :io | :device | :closed | :other

  @type t :: %__MODULE__{
          code: code(),
          message: String.t(),
          errno: atom() | integer() | nil,
          syscall: String.t() | nil
        }

  defexception code: :other, message: "cec: error", errno: nil, syscall: nil

  @doc false
  @spec closed() :: t()
  def closed, do: %__MODULE__{code: :closed, message: "cec: device is closed"}

  @doc false
  # The NIF's error map (see encode_error in native/cec_playback_nif).
  @spec from_native(map() | atom() | String.t()) :: t()
  def from_native(%{code: code, message: message} = e) do
    %__MODULE__{code: code, message: message, errno: e[:errno], syscall: e[:syscall]}
  end

  def from_native(:closed), do: closed()
  def from_native(message) when is_binary(message), do: %__MODULE__{message: message}
end
