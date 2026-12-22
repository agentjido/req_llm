defmodule ReqLLM.Providers.AmazonBedrock.BatchTest do
  @moduledoc """
  Tests Bedrock batch JSONL validation and decoding, and the job status, cancel
  and credential errors of the batch control plane, through `ReqLLM.Batch`.
  """

  use ExUnit.Case, async: false

  alias ReqLLM.{Batch, Context, Error, Response}
  alias ReqLLM.Batch.Job
  alias ReqLLM.Message.ContentPart

  @model %{provider: :amazon_bedrock, id: "example.new-model-v1:0"}
  @arn "arn:aws:bedrock:us-west-2:123456789012:model-invocation-job/abc123def456"
  @auth_opts [
    access_key_id: "AKIDEXAMPLE",
    secret_access_key: "example-secret",
    req_http_options: [plug: {Req.Test, __MODULE__}, retry: false]
  ]

  describe "encode_jsonl/3" do
    test "rejects inference options that are not a valid keyword list" do
      assert {:error, %Error.Invalid.Parameter{parameter: parameter}} =
               Batch.encode_jsonl(@model, [{"r1", "Hi"}], %{max_tokens: 5})

      assert parameter == "expected a keyword list of inference options"

      assert {:error, %Error.Invalid.Parameter{parameter: parameter}} =
               Batch.encode_jsonl(@model, [{"r1", "Hi"}], max_tokens: "many")

      assert parameter =~ "max_tokens"
    end

    test "rejects records that are not {id, prompt} with a non-empty ID" do
      for record <- [{"", "Hi"}, "Hi", {:r1, "Hi"}] do
        assert {:error, %Error.Invalid.Parameter{parameter: parameter}} =
                 Batch.encode_jsonl(@model, [record])

        assert parameter == "expected a {record_id, prompt} with a non-empty string ID"
      end
    end

    test "rejects tool result and empty messages" do
      for message <- [
            Context.tool_result("call_1", "done"),
            %ReqLLM.Message{role: :user, content: []}
          ] do
        context = Context.new([Context.user("Hi"), message])

        assert {:error, %Error.Invalid.Parameter{parameter: parameter}} =
                 Batch.encode_jsonl(@model, [{"r1", context}])

        assert parameter == ~s(batch record "r1": Bedrock batch records support text-only prompts)
      end
    end

    test "names the record when Converse rejects its content" do
      part = ContentPart.text("Hi", %{guard_content: %{qualifiers: "query"}})

      assert {:error, %Error.Invalid.Parameter{parameter: parameter}} =
               Batch.encode_jsonl(@model, [{"r1", Context.new([Context.user([part])])}])

      assert parameter =~ ~s(batch record "r1": )
      assert parameter =~ "guard_content qualifiers must be a list"
    end
  end

  describe "decode_jsonl/2" do
    test "rebuilds a multi-turn text context from the model input" do
      line =
        Jason.encode!(%{
          "recordId" => "r1",
          "modelInput" => %{
            "system" => [%{"text" => "Be brief."}],
            "messages" => [
              %{"role" => "user", "content" => [%{"text" => "Hi"}]},
              %{"role" => "assistant", "content" => [%{"text" => "Hello"}]},
              %{"role" => "user", "content" => [%{"text" => "Bye"}]}
            ]
          },
          "modelOutput" => converse_output("Goodbye")
        })

      assert [{"r1", {:ok, response}}] = decode([line])
      assert Response.text(response) == "Goodbye"

      assert Enum.map(response.context.messages, &{&1.role, message_text(&1)}) == [
               {:system, "Be brief."},
               {:user, "Hi"},
               {:assistant, "Hello"},
               {:user, "Bye"},
               {:assistant, "Goodbye"}
             ]
    end

    test "uses an empty context when the row has no model input" do
      line = Jason.encode!(%{"recordId" => "r1", "modelOutput" => converse_output("Done")})

      assert [{"r1", {:ok, response}}] = decode([line])
      assert Enum.map(response.context.messages, & &1.role) == [:assistant]
    end

    test "reports model input that is not text-only Converse input" do
      inputs = [
        "Hi",
        %{"messages" => [%{"role" => "user", "content" => []}]},
        %{"messages" => [%{"role" => "user", "content" => [%{"text" => "Hi"}]}], "system" => "S"}
      ]

      for input <- inputs do
        line =
          Jason.encode!(%{
            "recordId" => "r1",
            "modelInput" => input,
            "modelOutput" => converse_output("x")
          })

        assert [{"r1", {:error, %Error.API.Response{reason: reason}}}] = decode([line])
        assert reason == "Bedrock batch output line 1: invalid text-only Converse modelInput"
      end
    end

    test "reports rows without an ID, incomplete lines and unparsable outputs" do
      broken_output = converse_output("x") |> Map.put("usage", 5)

      lines = [
        Jason.encode!(%{"modelOutput" => converse_output("x")}),
        nil,
        Jason.encode!(%{"recordId" => "r3", "modelOutput" => broken_output})
      ]

      assert [
               {nil, {:error, %Error.API.Response{reason: missing_id}}},
               {nil, {:error, %Error.API.Response{reason: incomplete}}},
               {"r3", {:error, %Error.API.Response{reason: unparsable}}}
             ] = decode(lines)

      assert missing_id == "Bedrock batch output line 1: missing batch record ID"
      assert incomplete == "Bedrock batch output line 2: expected a complete JSONL line"
      assert unparsable == "Bedrock batch output line 3: invalid Converse response"
    end
  end

  describe "status/2 and cancel/2" do
    test "reports a job response without a status" do
      Req.Test.stub(__MODULE__, &Req.Test.json(&1, %{"jobArn" => @arn}))

      assert {:error, %Error.API.Response{reason: reason, response_body: %{"jobArn" => @arn}}} =
               Batch.status(job(), @auth_opts)

      assert reason == "missing status in Bedrock batch job"
    end

    test "rejects a job without an ARN" do
      assert {:error, %Error.Invalid.Parameter{parameter: "expected a Bedrock batch job ARN"}} =
               Batch.status(%Job{provider: :amazon_bedrock, id: nil}, @auth_opts)
    end

    test "rejects options that are not a valid keyword list" do
      assert {:error, %Error.Invalid.Parameter{parameter: parameter}} =
               Batch.cancel(job(), %{region: "us-west-2"})

      assert parameter == "expected a keyword list of Bedrock batch options"

      assert {:error, %Error.Invalid.Parameter{parameter: parameter}} =
               Batch.cancel(job(), @auth_opts ++ [region: 2])

      assert parameter =~ "region"
    end

    test "wraps transport failures" do
      Req.Test.stub(__MODULE__, &Req.Test.transport_error(&1, :timeout))

      assert {:error, %Error.API.Request{reason: "Bedrock batch request failed", cause: cause}} =
               Batch.cancel(job(), @auth_opts)

      assert %Req.TransportError{reason: :timeout} = cause
    end
  end

  describe "credentials" do
    setup do
      ReqLLM.Test.Env.isolate!(~w(AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN))
      :ok
    end

    test "reads IAM credentials from the environment when none are given" do
      System.put_env("AWS_ACCESS_KEY_ID", "AKIDENVEXAMPLE")
      System.put_env("AWS_SECRET_ACCESS_KEY", "env-secret")

      Req.Test.stub(__MODULE__, fn conn ->
        [authorization] = Plug.Conn.get_req_header(conn, "authorization")
        send(self(), {:authorization, authorization})
        Plug.Conn.send_resp(conn, 200, "")
      end)

      assert :ok = Batch.cancel(job(), req_http_options: [plug: {Req.Test, __MODULE__}])
      assert_received {:authorization, authorization}
      assert authorization =~ "Credential=AKIDENVEXAMPLE/"
    end

    test "requires IAM credentials" do
      System.delete_env("AWS_ACCESS_KEY_ID")
      System.delete_env("AWS_SECRET_ACCESS_KEY")

      assert {:error, %Error.Invalid.Parameter{parameter: parameter}} =
               Batch.cancel(job(), req_http_options: [plug: {Req.Test, __MODULE__}])

      assert parameter == "Bedrock batch jobs require AWS IAM credentials"
    end
  end

  defp message_text(message), do: Enum.map_join(message.content, & &1.text)

  defp job, do: %Job{provider: :amazon_bedrock, id: @arn}

  defp decode(lines) do
    assert {:ok, results} = Batch.decode_jsonl(@model, lines)
    Enum.to_list(results)
  end

  defp converse_output(text) do
    %{
      "output" => %{"message" => %{"role" => "assistant", "content" => [%{"text" => text}]}},
      "stopReason" => "end_turn",
      "usage" => %{"inputTokens" => 3, "outputTokens" => 1, "totalTokens" => 4}
    }
  end
end
