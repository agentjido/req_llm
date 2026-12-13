defmodule ReqLLM.Providers.AmazonBedrock.BatchTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Batch, Context, Error, Response}
  alias ReqLLM.Batch.Job
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Test, as: HTTPTest

  @model %{provider: :amazon_bedrock, id: "example.new-model-v1:0"}
  @arn "arn:aws-cn:bedrock:cn-north-1:123456789012:model-invocation-job/abc123def456"
  @auth [
    access_key_id: "AKIDEXAMPLE",
    secret_access_key: "example-secret",
    http_options: [adapter: {HTTPTest, __MODULE__}]
  ]
  @job [
         region: "cn-north-1",
         job_name: "translate",
         output_uri: "s3://out/results/",
         role_arn: "arn:aws-cn:iam::123456789012:role/Batch"
       ] ++ @auth

  test "the decoded row restores the original turns when the job includes its input" do
    assert Batch.supported?(Map.put(@model, :capabilities, %{batch: %{supported: true}}))
    refute Batch.supported?(%{provider: :openai, id: "m"})

    context =
      Context.new([
        Context.system("Translate"),
        Context.user("one"),
        Context.assistant("uno"),
        Context.user("two")
      ])

    assert {:ok, [line]} =
             Batch.encode_jsonl(@model, [{"row", context}], stop: "END", max_tokens: 17)

    input = Jason.decode!(IO.iodata_to_binary(line))["modelInput"]
    assert %{"maxTokens" => 17, "stopSequences" => ["END"]} = input["inferenceConfig"]

    output = %{
      output: %{message: %{role: "assistant", content: [%{text: "dos"}]}},
      stopReason: "end_turn"
    }

    row = %{recordId: "row", modelOutput: output}
    rows = [Map.put(row, :modelInput, input), Map.put(row, :modelInput, %{messages: []}), row]
    assert {:ok, stream} = Batch.decode_jsonl(@model, Enum.map(rows, &Jason.encode!/1))

    assert [
             {"row", {:ok, full}},
             {"row", {:error, %Error.API.Response{reason: reason}}},
             {"row", {:ok, short}}
           ] = Enum.to_list(stream)

    assert reason =~ "line 2"
    assert Response.text(short) == "dos"

    assert Enum.map(Context.to_list(full.context), & &1.role) == [
             :system,
             :user,
             :assistant,
             :user,
             :assistant
           ]
  end

  test "row errors preserve the record ID or the line number and do not stop decoding" do
    failure = Jason.encode!(%{recordId: "r", error: %{errorCode: "BadInput", errorMessage: "no"}})

    assert {:ok, stream} =
             Batch.decode_jsonl(@model, ["{", nil, "{}", ~s({"recordId":"x"}), failure])

    assert [
             a,
             b,
             c,
             {"x", {:error, %Error.API.Response{}}},
             {"r", {:error, %Error.API.Request{provider_code: "BadInput", reason: "no"}}}
           ] = Enum.to_list(stream)

    for {row, n} <- Enum.with_index([a, b, c], 1) do
      assert {nil, {:error, error}} = row
      assert error.reason =~ "line #{n}"
    end
  end

  test "encoding rejects invalid IDs, non-text prompts and unsupported options" do
    row = {"a", "one"}

    for records <- [
          [],
          [{"", "one"}],
          [row, row],
          [{"r", Context.new([Context.assistant("x")])}],
          [{"r", Context.new([Context.user("")])}]
        ],
        do: assert({:error, %Error.Invalid.Parameter{}} = Batch.encode_jsonl(@model, records))

    for opts <- [%{}, [seed: 1]],
        do: assert({:error, %Error.Invalid.Parameter{}} = Batch.encode_jsonl(@model, [row], opts))
  end

  test "a saved China partition ARN determines the status and stop endpoints" do
    HTTPTest.stub(__MODULE__, fn request ->
      uri = Request.build_uri(request)
      assert uri.host == "bedrock.cn-north-1.amazonaws.com.cn"

      case {request.method, uri.path} do
        {:post, "/model-invocation-job"} ->
          body = Jason.decode!(request.body)
          assert body["modelId"] == @model.id
          assert byte_size(body["clientRequestToken"]) == 32
          HTTPTest.json(%{"jobArn" => @arn})

        {:get, "/model-invocation-job/abc123def456"} ->
          HTTPTest.json(%{"status" => "InProgress", "message" => "processing"})

        {:post, "/model-invocation-job/abc123def456/stop"} ->
          HTTPTest.text(200, "")
      end
    end)

    assert {:ok, %Job{id: @arn} = job} = Batch.submit(@model, "s3://in/records", @job)

    assert {:ok, %Job{status: "InProgress", message: "processing", output: "s3://out/results/"}} =
             Batch.status(job, @auth)

    assert :ok = Batch.cancel(job, @auth)
  end

  test "invalid routes fail locally and service errors keep their code" do
    job = %Job{provider: :amazon_bedrock, id: @arn}

    for opts <- [[region: "us-west-2"], [unknown: 1], %{}],
        do: assert({:error, %Error.Invalid.Parameter{}} = Batch.status(job, opts))

    for id <- [nil, "abc"],
        do: assert({:error, %Error.Invalid.Parameter{}} = Batch.cancel(%{job | id: id}, @auth))

    for {uri, opts} <- [{"s3:///file", @job}, {"s3://in", Keyword.put(@job, :region, "bad/path")}],
        do: assert({:error, %Error.Invalid.Parameter{}} = Batch.submit(@model, uri, opts))

    HTTPTest.stub(__MODULE__, fn _ -> HTTPTest.json(%{"jobArn" => "bad"}) end)
    assert {:error, %Error.API.Response{}} = Batch.submit(@model, "s3://in", @job)
    assert {:error, %Error.API.Response{}} = Batch.status(job, @auth)

    HTTPTest.stub(__MODULE__, fn _ ->
      HTTPTest.json(400, %{}, [{"x-amzn-errortype", "InvalidJob"}])
    end)

    assert {:error, %Error.API.Request{status: 400, provider_code: "InvalidJob"}} =
             Batch.cancel(job, @auth)
  end
end
