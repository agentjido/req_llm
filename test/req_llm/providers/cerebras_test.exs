defmodule ReqLLM.Providers.CerebrasTest do
  @moduledoc """
  Provider-level tests for Cerebras implementation.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Cerebras, async: true

  alias ReqLLM.Providers.Cerebras

  describe "body encoding" do
    test "encode_body preserves atom tool_choice values" do
      {:ok, model} = ReqLLM.model("cerebras:gpt-oss-120b")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      for tool_choice <- [:auto, :none, :required] do
        mock_request = %Req.Request{
          options: [
            context: context,
            model: model.model,
            stream: false,
            tools: [tool],
            tool_choice: tool_choice
          ]
        }

        updated_request = Cerebras.encode_body(mock_request)
        assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(updated_request))
        decoded = ReqLLM.Test.Helpers.json_body(updated_request)

        assert is_list(decoded["tools"])
        assert decoded["tool_choice"] == to_string(tool_choice)
      end
    end

    test "encode_body preserves function-specific tool_choice" do
      {:ok, model} = ReqLLM.model("cerebras:gpt-oss-120b")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          tools: [tool],
          tool_choice: %{type: "function", function: %{name: "specific_tool"}}
        ]
      }

      updated_request = Cerebras.encode_body(mock_request)
      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(updated_request))
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "specific_tool"}
             }
    end

    test "encode_body includes parallel_tool_calls when provided" do
      {:ok, model} = ReqLLM.model("cerebras:gpt-oss-120b")
      context = context_fixture()

      tool =
        ReqLLM.Tool.new!(
          name: "specific_tool",
          description: "A specific tool",
          parameter_schema: [
            value: [type: :string, required: true, doc: "A value parameter"]
          ],
          callback: fn _ -> {:ok, "result"} end
        )

      mock_request = %Req.Request{
        options: [
          context: context,
          model: model.model,
          stream: false,
          tools: [tool],
          parallel_tool_calls: false
        ]
      }

      updated_request = Cerebras.encode_body(mock_request)
      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(updated_request))
      decoded = ReqLLM.Test.Helpers.json_body(updated_request)

      assert decoded["parallel_tool_calls"] == false
    end
  end

  describe "parallel_tool_calls through option processing" do
    defp parallel_tool do
      ReqLLM.Tool.new!(
        name: "specific_tool",
        description: "A specific tool",
        parameter_schema: [
          value: [type: :string, required: true, doc: "A value parameter"]
        ],
        callback: fn _ -> {:ok, "result"} end
      )
    end

    test "accepts top level parallel_tool_calls and encodes it" do
      {:ok, request} =
        Cerebras.prepare_request(:chat, "cerebras:gpt-oss-120b", "hi",
          tools: [parallel_tool()],
          parallel_tool_calls: false,
          api_key: "k"
        )

      decoded = request |> Cerebras.encode_body() |> ReqLLM.Test.Helpers.json_body()

      assert decoded["parallel_tool_calls"] == false
    end

    test "preserves an explicit false value through Finch with flat and nested options" do
      model = ReqLLM.model!("cerebras:gpt-oss-120b")
      options = [parallel_tool_calls: false]

      for opts <- [options, [provider_options: options]] do
        assert {:ok, request} =
                 Cerebras.attach_stream(
                   model,
                   context_fixture(),
                   [api_key: "test-key"] ++ opts,
                   ReqLLM.Finch
                 )

        body = request.body |> IO.iodata_to_binary() |> Jason.decode!()
        assert body["stream"] == true
        assert body["parallel_tool_calls"] == false
      end
    end

    test "accepts parallel_tool_calls in provider_options and encodes it" do
      {:ok, request} =
        Cerebras.prepare_request(:chat, "cerebras:gpt-oss-120b", "hi",
          tools: [parallel_tool()],
          provider_options: [parallel_tool_calls: false],
          api_key: "k"
        )

      decoded = request |> Cerebras.encode_body() |> ReqLLM.Test.Helpers.json_body()

      assert decoded["parallel_tool_calls"] == false
    end
  end
end
