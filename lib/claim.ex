defmodule OneAndDone.Claim do
  @moduledoc """
  Marks an idempotency key as in use while the first request with that key is still running.

  Claims are stored under the same cache key as the final `OneAndDone.Response`, which replaces
  the claim once the request finishes. The `ref` identifies the request that owns the claim, so
  that a request never releases a claim that belongs to another one.
  """

  @type t :: %__MODULE__{ref: reference()}

  @enforce_keys [:ref]
  defstruct [:ref]

  @doc """
  Builds a new, unique claim.
  """
  @spec new() :: t()
  def new, do: %__MODULE__{ref: make_ref()}
end
