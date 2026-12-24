defmodule Plumbline.Api.FinchRequestAdapterTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.FinchRequestAdapter do
    @callback call(Finch.Request.t()) :: Finch.Request.t()
  end
end
