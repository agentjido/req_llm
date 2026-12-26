defmodule ReqLLM.OutputRepairAndDescriptorTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.Generation
  alias ReqLLM.Output
  alias ReqLLM.Output.Result
  alias ReqLLM.Response

  @model %{provider: :openai, id: "gpt-4-turbo", extra: %{wire: %{protocol: "openai_chat"}}}

  defp response(opts) do
    %Response{
      id: "resp_output",
      model: "gpt-4-turbo",
      context: %Context{messages: []},
      message: Keyword.get(opts, :message),
      object: Keyword.get(opts, :object),
      finish_reason: :stop,
      provider_meta: %{}
    }
  end

  defp stub_tool_response(arguments) do
    stub = {__MODULE__, make_ref()}

    Req.Test.stub(stub, fn conn ->
      Req.Test.json(conn, %{
        "id" => "cmpl_output",
        "model" => "gpt-4-turbo",
        "choices" => [
          %{
            "message" => %{
              "role" => "assistant",
              "tool_calls" => [
                %{
                  "id" => "call_output",
                  "type" => "function",
                  "function" => %{
                    "name" => "structured_output",
                    "arguments" => Jason.encode!(arguments)
                  }
                }
              ]
            },
            "finish_reason" => "tool_calls"
          }
        ],
        "usage" => %{"prompt_tokens" => 1, "completion_tokens" => 1, "total_tokens" => 2}
      })
    end)

    stub
  end

  defp generate(output, stub, opts) do
    Generation.generate_text(
      @model,
      "Generate",
      [
        output: output,
        openai_structured_output_mode: :tool_strict,
        api_key: "test-key",
        req_http_options: [plug: {Req.Test, stub}]
      ] ++ opts
    )
  end

  defp person_output do
    Output.object(
      name: [type: :string, required: true],
      age: [type: :pos_integer, required: true]
    )
  end

  defp assert_failed_reason(row, repair, expected) do
    {status, response} =
      generate(person_output(), stub_tool_response(%{"name" => "Ada"}),
        output_validation: :compatible,
        output_repair: repair
      )

    assert status == :ok, "#{row}: #{inspect(response)}"
    result = Response.output_result(response, person_output())

    assert match?(
             %Result{valid?: false, repairs: [%{type: :callback, status: :failed}]},
             result
           ),
           "#{row}: #{inspect(result)}"

    [%{reason: reason}] = result.repairs
    assert reason == expected, "#{row}: got reason #{inspect(reason)}"

    assert "Local output repair callback failed: #{reason}" in result.warnings,
           "#{row}: got warnings #{inspect(result.warnings)}"
  end

  describe "repair callback failures" do
    test "record a reason for every kind of callback failure" do
      rows = [
        {"raised exception", fn _result -> raise "repair crashed" end, "repair crashed"},
        {"throw", fn _result -> throw(:gave_up) end, "callback returned an error"},
        {"error string", fn _result -> {:error, "no idea"} end, "no idea"},
        {"error exception", fn _result -> {:error, %RuntimeError{message: "bad"}} end, "bad"},
        {"error atom", fn _result -> {:error, :timeout} end, ":timeout"},
        {"error other term", fn _result -> {:error, {:nested, 1}} end,
         "callback returned an error"}
      ]

      for {row, repair, expected} <- rows do
        assert_failed_reason(row, repair, expected)
      end
    end
  end

  describe "repair callback for wrapped outputs" do
    test "wraps a repaired choice value under \"value\"" do
      output = Output.choice(["sunny", "rainy"])

      assert {:ok, response} =
               generate(output, stub_tool_response(%{"value" => "snowy"}),
                 output_validation: :strict,
                 output_repair: fn _result -> {:ok, "rainy"} end
               )

      assert response.object == %{"value" => "rainy"}
      assert Response.output(response, output) == "rainy"
    end
  end

  describe "strict validation with request failures" do
    test "returns the request error unchanged" do
      stub = {__MODULE__, make_ref()}

      Req.Test.stub(stub, fn conn ->
        conn |> Plug.Conn.put_status(400) |> Req.Test.json(%{"error" => %{"message" => "bad"}})
      end)

      assert {:error, %ReqLLM.Error.API.Request{status: 400}} =
               generate(person_output(), stub, output_validation: :strict, max_retries: 0)
    end
  end

  describe "Output.result/2" do
    test "reports a missing text value as an invalid type" do
      assert %Result{valid?: false, raw: nil, source: :missing, errors: [%{type: :invalid_type}]} =
               Output.result(response(message: nil), Output.text())
    end

    test "reads wrapped values stored under an atom key" do
      assert %Result{value: "sunny", source: :response_object} =
               Output.result(response(object: %{value: "sunny"}), Output.choice(["sunny"]))
    end

    test "raises for an unsupported descriptor type" do
      assert_raise ReqLLM.Error.Invalid.Parameter, ~r/unsupported ReqLLM.Output type: :xml/, fn ->
        Output.result(response(object: %{}), %Output{type: :xml})
      end
    end
  end

  describe "descriptor validation" do
    test "rejects descriptor options that are not a keyword list" do
      assert_raise ArgumentError, "output descriptor options must be a keyword list", fn ->
        Function.capture(Output, :json, 1).(:strict)
      end
    end

    test "rejects unsupported descriptor types in normalize and compile" do
      descriptor = %Output{type: :xml}

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               Output.normalize(descriptor)

      assert message == "unsupported ReqLLM.Output type: :xml"
      assert Output.compile(descriptor) == Output.normalize(descriptor)
    end

    test "rejects atom-keyed JSON schemas whose top level is not an object" do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               Output.compile(Output.object(%{type: :array}))

      assert message == "object output requires a top-level object schema, got: :array"
    end
  end
end
