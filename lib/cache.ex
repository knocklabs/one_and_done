defmodule OneAndDone.Cache do
  @moduledoc """
  Defines the most basic cache interface.

  This module is used as a reference for Cache implementations. Although not used by
  OneAndDone, Cache implementations should be compliant with this module.

  This module is compliant with `Nebulex.Cache`. If you use Nebulex, you
  are already compliant with this module.
  """

  @doc """
  Retreive a value from the cache.
  """
  @callback get(key :: any()) :: any | nil

  @doc """
  Store a value in the cache under the given key.

  Opts must include a TTL, given in milliseconds.
  """
  @callback put(key :: any(), value :: any(), opts :: [ttl: pos_integer()]) :: :ok

  @doc """
  Atomically store a value under the given key, only if the key isn't already set.

  Returns `true` if the value was stored and `false` if the key was already set.
  Only required when claims are enabled. See `OneAndDone.Plug`.

  This must be atomic across every node that shares the cache. `Nebulex.Adapters.Multilevel` isn't.

  Opts must include a TTL, given in milliseconds.
  """
  @callback put_new(key :: any(), value :: any(), opts :: [ttl: pos_integer()]) :: boolean()

  @doc """
  Delete the value stored under the given key, if any.

  Only required when claims are enabled. See `OneAndDone.Plug`.
  """
  @callback delete(key :: any()) :: :ok

  @optional_callbacks put_new: 3, delete: 1
end
