defmodule ReqLLM.RequestPlan.ProtocolTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Provider.ResponseBuilder
  alias ReqLLM.Providers.{AmazonBedrock, Azure, OpenAI}
  alias ReqLLM.RequestPlan

  test "Azure binds both forms of Responses metadata to the same decoder and builder" do
    for extra <- [
          %{wire_protocol: "openai_responses"},
          %{wire: %{protocol: "openai_responses"}},
          %{"wire" => %{"protocol" => "openai_responses"}}
        ] do
      model = ReqLLM.model!(%{provider: :azure, id: "gpt-5", extra: extra})
      input = %RequestPlan.Input{model: model, operation: :chat, input: "Hello", options: []}
      assert {:ok, plan} = RequestPlan.from_input(input, Azure, :stream)
      assert plan.provider_module == Azure
      assert plan.wire_protocol == :openai_responses
      assert plan.stream_decoder == Azure.ResponsesAPI
      assert plan.response_builder == OpenAI.ResponsesAPI.ResponseBuilder
      assert ResponseBuilder.for_model(model) == plan.response_builder

      chunks =
        for {text, index} <- [{"First", 0}, {"Second", 1}] do
          ReqLLM.StreamChunk.thinking(text, %{
            summary_index: index,
            output_index: 0,
            item_id: "r1"
          })
        end

      assert {:ok, response} =
               plan.response_builder.build_response(chunks, %{finish_reason: :stop},
                 context: ReqLLM.Context.new([]),
                 model: model
               )

      assert ReqLLM.Response.thinking(response) == "First\n\nSecond"
    end
  end

  test "preparation uses the planned API for both translation and encoding" do
    model =
      ReqLLM.model!(%{
        provider: :openai,
        id: "chat-latest",
        extra: %{wire: %{protocol: "openai_responses"}}
      })

    input = %RequestPlan.Input{
      model: model,
      operation: :chat,
      input: "Hello",
      options: [max_tokens: 2, api_key: "test", on_unsupported: :ignore]
    }

    assert {:ok, plan} = RequestPlan.from_input(input, OpenAI, :finch)
    assert plan.api_module == OpenAI.ResponsesAPI
    model_without_hint = %{model | extra: %{}}
    assert {:ok, req} = ReqLLM.Runtime.prepare(%{plan | model: model_without_hint}, "Hello")
    assert req.url == "/responses"
    assert ReqLLM.Test.Helpers.decoded_request_body(req)["max_output_tokens"] == 16
  end

  test "Bedrock binds the normalized endpoint, wire protocol, and parser before streaming" do
    model = ReqLLM.model!(%{provider: :amazon_bedrock, id: "openai.gpt-5.4"})

    for {provider_opts, wire, path} <- [
          {[amazon_bedrock: [endpoint: :mantle]], :openai_responses, "/responses"},
          {[runtime_api: :compatible], :openai_responses, "/responses"},
          {[use_converse: true], :bedrock_converse, "/converse-stream"},
          {[use_converse: false], :openai_chat, "/invoke-with-response-stream"}
        ] do
      opts = [api_key: "test", region: "us-west-2", stream: true, provider_options: provider_opts]
      input = %RequestPlan.Input{model: model, operation: :chat, input: "Hi", options: opts}
      assert {:ok, plan} = RequestPlan.from_input(input, AmazonBedrock, :stream)
      assert plan.wire_protocol == wire
      assert {:ok, request} = ReqLLM.Provider.Adapter.prepare_request(plan, "Hi")
      assert String.ends_with?(request.url, path)

      if wire == :openai_responses do
        assert plan.stream_decoder == AmazonBedrock.Responses
        assert plan.response_builder == OpenAI.ResponsesAPI.ResponseBuilder
        assert {:ok, [_], _} = plan.protocol_parser.("data: {}\n\n", "")
      else
        assert plan.stream_decoder == AmazonBedrock.StreamDecoder
        assert plan.response_builder == ReqLLM.Provider.Defaults.ResponseBuilder
      end
    end
  end

  test "OpenAI stream selection agrees with diagnostics for namespaced options" do
    model = ReqLLM.model!("openai:gpt-4o-mini")
    opts = [provider_options: [openai: [openai_stream_transport: :websocket]], stream: true]
    input = %RequestPlan.Input{model: model, operation: :chat, input: "Hello", options: opts}

    assert {:ok, %{transport: :websocket}} = ReqLLM.plan(model, :chat, opts)
    assert {:ok, plan} = RequestPlan.from_input(input, OpenAI, :stream)
    assert plan.transport == :websocket
    assert plan.options == opts
  end

  test "a top-level Bedrock inference profile uses the same path as direct preparation" do
    model =
      ReqLLM.model!(%{provider: :amazon_bedrock, id: "anthropic.claude-3-haiku-20240307-v1:0"})

    opts = [
      api_key: "test",
      region: "us-west-2",
      inference_profile_arn:
        "arn:aws:bedrock:us-west-2:123456789012:application-inference-profile/test"
    ]

    input = %RequestPlan.Input{model: model, operation: :chat, input: "Hi", options: opts}
    assert {:ok, direct} = AmazonBedrock.prepare_request(:chat, model, "Hi", opts)
    assert {:ok, plan} = RequestPlan.from_input(input, AmazonBedrock, :finch)
    assert {:ok, request} = ReqLLM.Runtime.prepare(plan, "Hi")
    assert request.url == direct.url
    assert request.url =~ "application-inference-profile%2Ftest"
  end
end
