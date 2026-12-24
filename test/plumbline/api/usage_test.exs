defmodule Plumbline.Api.UsageTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Usage do
    @spec merge(map(), map()) :: map()
    @spec normalize(any() | map()) :: map()
    @spec zero(any() | map()) :: map()
  end

  public_api ReqLLM.Usage.ProviderCost do
    @type t() :: %{cost: number(), byok: boolean(), upstream_cost: nil | number()}
  end
end
