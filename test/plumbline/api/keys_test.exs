defmodule Plumbline.Api.KeysTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Keys do
    @function fetch!: 1
    @function fetch!: 2
    @function fetch: 1
    @function fetch: 2
    @function get!: 1
    @function get: 1
    @spec config_key(atom()) :: atom()
    @spec env_var_name(atom()) :: String.t()
    @spec get!(LLMDB.Model.t() | atom(), keyword()) :: String.t() | no_return()
    @spec get(LLMDB.Model.t() | atom(), keyword()) ::
            {:error, String.t()} | {:ok, String.t(), key_source()}
    @type key_source() :: :application | :option | :system
  end
end
