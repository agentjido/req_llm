defmodule Plumbline.Api.ProvidersTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers do
    @function get!: 1
    @function get: 1
    @function list: 0
    @spec get_env_key(atom()) :: String.t() | nil
    @spec initialize() :: :aborted | :ok
    @spec register!(module()) :: atom()
    @spec register(module()) :: :aborted | :error | {:error, Exception.t()} | {:ok, atom()}
    @spec unregister(atom()) :: :aborted | :ok
  end
end
