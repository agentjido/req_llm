defmodule ReqLLM.Providers.CerebrasTest do
  @moduledoc """
  Provider-level tests for Cerebras implementation.
  """

  use ReqLLM.ProviderCase, provider: ReqLLM.Providers.Cerebras, async: true

  alias ReqLLM.Providers.Cerebras

  describe "body encoding" do
    test "build_body preserves atom tool_choice values" do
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
        body =
          Cerebras.build_body(:chat, model, context,
            stream: false,
            tools: [tool],
            tool_choice: tool_choice
          )

        assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
        decoded = decoded_request_body(body)

        assert is_list(decoded["tools"])
        assert decoded["tool_choice"] == to_string(tool_choice)
      end
    end

    test "build_body preserves function-specific tool_choice" do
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

      body =
        Cerebras.build_body(:chat, model, context,
          stream: false,
          tools: [tool],
          tool_choice: %{type: "function", function: %{name: "specific_tool"}}
        )

      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
      decoded = decoded_request_body(body)

      assert decoded["tool_choice"] == %{
               "type" => "function",
               "function" => %{"name" => "specific_tool"}
             }
    end

    test "build_body includes parallel_tool_calls when provided" do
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

      body =
        Cerebras.build_body(:chat, model, context,
          stream: false,
          tools: [tool],
          parallel_tool_calls: false
        )

      assert_no_duplicate_json_keys(ReqLLM.Test.Helpers.json_iodata(body))
      decoded = decoded_request_body(body)

      assert decoded["parallel_tool_calls"] == false
    end
  end
end
