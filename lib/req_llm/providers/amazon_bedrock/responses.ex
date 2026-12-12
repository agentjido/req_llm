defmodule ReqLLM.Providers.AmazonBedrock.Responses do
  @moduledoc """
  Bedrock Mantle adapter for the OpenAI Responses API wire format.

  Request encoding and response decoding delegate to the native OpenAI
  Responses implementation. Bedrock remains responsible for routing and
  authentication.
  """

  alias ReqLLM.Providers.OpenAI.ResponsesAPI

  def format_request(model_id, context, opts) when is_list(opts) do
    openai_model = openai_model(model_id)
    opts = prepare_object_options(opts)
    operation = opts[:operation] || :chat
    provider_opts = Keyword.put_new(opts[:provider_options] || [], :store, false)

    build_opts =
      opts
      |> Keyword.put(:provider_options, provider_opts)
      |> Keyword.put(:model, openai_model.id)
      |> Keyword.put(:id, openai_model.id)
      |> Keyword.put(:context, context)
      |> Keyword.put(:req_llm_model, openai_model)

    operation
    |> ResponsesAPI.build_body(openai_model, context, build_opts)
    |> Map.drop([:model, "model"])
    |> Map.put(:model, model_id)
    |> Map.put("store", provider_opts[:store])
  end

  defp prepare_object_options(opts) do
    if opts[:operation] == :object do
      compiled_schema = Keyword.fetch!(opts, :compiled_schema)

      tool =
        ReqLLM.Tool.new!(
          name: "structured_output",
          description: "Generate structured output matching the provided schema",
          parameter_schema: compiled_schema.schema,
          strict: true,
          callback: fn _args -> {:ok, "structured output generated"} end
        )

      opts
      |> Keyword.update(:tools, [tool], &[tool | &1])
      |> Keyword.put(:tool_choice, %{type: "function", function: %{name: "structured_output"}})
      |> Keyword.put(:parallel_tool_calls, false)
    else
      opts
    end
  end

  def parse_response(body, opts) do
    model = openai_model(opts[:model])
    ResponsesAPI.decode_body(body, model, opts)
  end

  def decode_stream_event(event, model, state) do
    ResponsesAPI.decode_stream_event(event, as_openai_model(model), state)
  end

  def extract_usage(body, model) do
    ResponsesAPI.extract_usage(body, model)
  end

  defp openai_model(model_id) do
    %LLMDB.Model{
      provider: :openai,
      id: openai_model_id(model_id),
      model: openai_model_id(model_id)
    }
  end

  defp as_openai_model(%LLMDB.Model{} = model) do
    model_id = model.provider_model_id || model.id
    %{model | provider: :openai, id: openai_model_id(model_id), provider_model_id: nil}
  end

  defp openai_model_id(model_id) do
    model_id
    |> strip_region_prefix()
    |> String.replace_prefix("openai.", "")
  end

  defp strip_region_prefix(model_id) do
    case String.split(model_id, ".", parts: 2) do
      [region, rest] when region in ~w(us eu ap apac ca au jp us-gov global) -> rest
      _ -> model_id
    end
  end
end
