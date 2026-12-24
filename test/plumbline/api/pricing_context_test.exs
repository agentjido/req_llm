defmodule Plumbline.Api.PricingContextTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.PricingContext do
    @function from_anthropic: 2
    @function from_anthropic: 3
    @function from_openai: 2
    @spec from_anthropic(
            String.t() | URI.t() | nil,
            map() | nil,
            keyword() | map() | nil,
            String.t() | map() | nil
          ) :: map()
    @spec from_openai(String.t() | URI.t() | nil, map() | nil, keyword() | map() | nil) :: map()
  end
end
