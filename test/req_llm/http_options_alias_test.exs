defmodule ReqLLM.HTTPOptionsAliasTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  alias ReqLLM.Provider.Options
  alias ReqLLM.Test

  @moduletag contract: :public_api
  @model %{provider: :openai, id: "local", extra: %{wire: %{protocol: "openai_chat"}}}
  @opts [api_key: "offline", base_url: "http://127.0.0.1:1", max_retries: 0]
  @warning ":req_http_options is deprecated. Use :http_options instead."

  test "either spelling accepts native extensions, maps and keyword lists" do
    for value <- [[custom: :private, retry: false], %{custom: :private, retry: false}] do
      assert capture_log(fn ->
               assert {:ok, [http_options: canonical]} =
                        Options.normalize_http_options(http_options: value)

               assert Keyword.fetch!(canonical, :custom) == :private
               assert Keyword.fetch!(canonical, :retry) == false
             end) == ""

      assert_warning(fn ->
        assert Options.normalize_http_options(req_http_options: value) ==
                 Options.normalize_http_options(http_options: value)
      end)
    end
  end

  test "provider callbacks keep the HTTP option format and position for either name" do
    for value <- [%{receive_timeout: 1234}, [receive_timeout: 1234]] do
      opts = [temperature: 0.1, http_options: value, max_tokens: 15]
      legacy = [temperature: 0.1, req_http_options: value, max_tokens: 15]
      assert {:ok, ^opts} = Options.normalize_http_options(opts, :preserve)

      assert_warning(fn ->
        assert {:ok, ^opts} = Options.normalize_http_options(legacy, :preserve)
      end)
    end
  end

  test "a change to validated options must pass validation again" do
    model = ReqLLM.model!(@model)

    input = %ReqLLM.RequestPlan.Input{
      model: model,
      operation: :chat,
      input: "hi",
      options: @opts ++ [http_options: [retry: false]]
    }

    assert {:ok, plan} = ReqLLM.RequestPlan.from_input(input, ReqLLM.Providers.OpenAI, :finch)

    for invalid <- [
          [http_options: [plug: :private]],
          [http_options: [retry: false], http_options: []]
        ] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               Options.process_plan(plan, :chat, invalid)

      assert {:error, {:build_request_failed, %ReqLLM.Error.Invalid.Parameter{}}} =
               ReqLLM.Streaming.FinchClient.prepare_stream_request(
                 plan,
                 model,
                 ReqLLM.Context.new([]),
                 invalid,
                 ReqLLM.Finch
               )
    end
  end

  test "direct provider calls warn once and check invalid options before dispatch" do
    for {mod, spec} <- [
          {ReqLLM.Providers.OpenAI, @model},
          {ReqLLM.Providers.Anthropic, "anthropic:claude-sonnet-4-5"}
        ] do
      model = ReqLLM.model!(spec)

      assert_warning(fn ->
        assert {:ok, request} =
                 mod.prepare_request(
                   :chat,
                   model,
                   "hi",
                   @opts ++ [req_http_options: %{headers: [{"x-test", "one"}]}]
                 )

        assert {"x-test", "one"} in request.headers
      end)

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               mod.prepare_request(
                 :chat,
                 model,
                 "hi",
                 @opts ++ [req_http_options: [plug: :private]]
               )
    end
  end

  test "plan diagnostics keep transport values private and name invalid options" do
    http = %{headers: [{"x-test", "private"}], retry: false}
    assert {:ok, plan} = ReqLLM.plan(@model, :chat, http_options: http)

    assert_warning(fn ->
      assert {:ok, ^plan} = ReqLLM.plan(@model, :chat, req_http_options: http)
    end)

    refute inspect(plan) =~ "private"

    for key <- [:http_options, :req_http_options],
        bad <- [:plug, :error_steps, :retry, :adapter] do
      assert {:error, %{parameter: message}} =
               ReqLLM.plan(@model, :chat, [{key, [{bad, "private"}]}])

      assert message =~ inspect(bad)
      refute message =~ "private"
    end

    for opts <- [
          [req_http_options: nil, http_options: http],
          [req_http_options: [], req_http_options: http],
          [http_options: [], http_options: http]
        ] do
      assert {:error, %{parameter: message}} = ReqLLM.plan(@model, :chat, opts)
      assert message =~ "pass only one"
      refute message =~ "private"
    end
  end

  test "the buffered entry point warns once and passes the native adapter and headers" do
    body =
      Jason.encode!(%{
        id: "r",
        model: "local",
        choices: [
          %{index: 0, message: %{role: "assistant", content: "ok"}, finish_reason: "stop"}
        ]
      })

    adapter =
      Test.response(body: body, headers: [{"content-type", "application/json"}]) |> Test.capture()

    http = %{adapter: adapter, headers: [{"x-test", "private"}], retry: false}

    assert_warning(fn ->
      assert {:ok, response} =
               ReqLLM.generate_text(@model, "input", @opts ++ [req_http_options: http])

      assert ReqLLM.Response.text(response) == "ok"
    end)

    assert_receive {:req_llm_request, request}
    assert {"x-test", "private"} in request.headers
    assert request.options.retry == false
    assert Jason.decode!(request.body)["model"] == "local"
    refute_received {:req_llm_request, _}
  end

  test "the stream entry point warns once and intercepts raw wire data" do
    frames = [
      ~s(data: {"choices":[{"index":0,"delta":{"content":"ok"}}]}\n\n),
      ~s(data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}\n\n),
      "data: [DONE]\n\n"
    ]

    adapter = Test.stream(frames) |> Test.capture()

    assert_warning(fn ->
      assert {:ok, response} =
               ReqLLM.stream_text(
                 @model,
                 "input",
                 @opts ++ [req_http_options: [adapter: adapter]]
               )

      assert ReqLLM.StreamResponse.text(response) == "ok"
    end)

    assert_receive {:req_llm_request, request}
    assert Jason.decode!(request.body)["stream"]
    refute_received {:req_llm_request, _}
  end

  test "obsolete hooks, invalid adapters and ambiguous input fail before dispatch" do
    adapter = Test.capture(Test.error(:unused))

    for key <- [:req_http_options, :http_options],
        bad <- [
          [request_steps: :private, adapter: adapter],
          [error_steps: :private, adapter: adapter],
          [plug: :private, adapter: adapter],
          [adapter: :private],
          [retry: :private],
          [timeout: :private]
        ] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               ReqLLM.generate_text(@model, "input", @opts ++ [{key, bad}])

      refute message =~ "private"
      assert message =~ inspect(hd(Keyword.keys(bad)))
    end

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: reason}} =
             ReqLLM.stream_text(
               @model,
               "input",
               @opts ++ [http_options: [adapter: adapter], req_http_options: []]
             )

    assert reason =~ "pass only one"
    refute_received {:req_llm_request, _}
  end

  defp assert_warning(fun) do
    log = capture_log([level: :warning], fun)
    assert length(String.split(log, @warning)) == 2, log
    refute log =~ "private"
  end
end
