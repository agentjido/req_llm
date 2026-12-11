defmodule ReqLLM.Test.AnthropicToolHelpers do
  @moduledoc false

  import ReqLLM.ProviderCase, only: [context_fixture: 0]

  alias ReqLLM.Providers.Anthropic
  alias ReqLLM.Schema
  alias ReqLLM.Test.Helpers

  @spec deferred_tool(String.t()) :: ReqLLM.Tool.t()
  def deferred_tool(name) do
    ReqLLM.Tool.new!(
      name: name,
      description: "A deferred tool",
      parameter_schema: [name: [type: :string, required: true]],
      callback: fn _ -> {:ok, "result"} end,
      provider_options: [anthropic: [defer_loading: true]]
    )
  end

  @spec direct_tool(String.t()) :: ReqLLM.Tool.t()
  def direct_tool(name) do
    ReqLLM.Tool.new!(
      name: name,
      description: "An always-loaded tool",
      parameter_schema: [name: [type: :string, required: true]],
      callback: fn _ -> {:ok, "result"} end
    )
  end

  # `anthropic_prompt_cache` is read from the request options, where the
  # option pipeline flattens it; the search config is a provider option.
  @spec encode_tools([ReqLLM.Tool.t()], keyword(), keyword()) :: [map()]
  def encode_tools(tools, provider_options, request_options \\ []) do
    {:ok, model} = ReqLLM.model("anthropic:claude-sonnet-4-6")

    opts =
      [
        stream: false,
        tools: tools,
        provider_options: provider_options
      ] ++ request_options

    body =
      case Anthropic.build_body(:chat, model, context_fixture(), opts) do
        {:ok, body_map} -> body_map
        body_map when is_map(body_map) -> body_map
      end

    body
    |> Schema.apply_property_ordering()
    |> Helpers.decoded_request_body()
    |> Map.fetch!("tools")
  end
end
