defmodule Plumbline.Api.DebugTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Debug do
    @function info: 1
    @function log: 1
    @macro dbug: 1
    @macro dbug: 2
    @spec enabled?() :: boolean()
    @spec info((-> String.t()) | String.t(), keyword()) :: :ok
    @spec log((-> String.t()) | String.t(), keyword()) :: :ok
  end
end
