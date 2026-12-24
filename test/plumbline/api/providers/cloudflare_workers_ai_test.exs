defmodule Plumbline.Api.Providers.CloudflareWorkersAiTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Providers.CloudflareWorkersAI.Clairic do
    @function extract: 3
    @spec extract(String.t(), String.t(), map(), keyword()) ::
            {:error, Exception.t()} | {:ok, ReqLLM.Response.t()}
  end
end
