defmodule ReqLLM.Test.Models do
  @moduledoc """
  Shared catalog examples for tests that can use a different model with the same capabilities.
  """

  @specs %{
    openai_structured_output: "openai:gpt-6.1-sol",
    openai_terra_structured_output: "openai:gpt-6.1-terra",
    openai_alternate_structured_output: "openai:gpt-6.2-sol",
    openai_image_generation: "openai:gpt-image-2.5-sunburst"
  }

  def all, do: @specs
  def spec!(role), do: Map.fetch!(@specs, role)

  def id!(role) do
    [_provider, id] = role |> spec!() |> String.split(":", parts: 2)
    id
  end
end
