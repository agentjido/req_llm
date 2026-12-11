defmodule ReqLLM.Providers.GoogleFinchTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Pool
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Providers.Google
  alias ReqLLM.Streaming.FinchClient

  describe "prepare_request/4 Finch pool routing" do
    test "routes the request to the configured Finch pool by default" do
      {:ok, %Request{} = request} =
        Google.prepare_request(:chat, "google:gemini-2.5-flash", "Hello", api_key: "test")

      {finch_name, _finch_opts, _build_opts} = Pool.resolve_finch_options(request.options)

      assert finch_name == ReqLLM.Application.finch_name()
    end

    test "preserves a custom Finch pool configured via http_options" do
      {:ok, %Request{} = request} =
        Google.prepare_request(
          :chat,
          "google:gemini-2.5-flash",
          "Hello",
          api_key: "test",
          http_options: [finch: MyApp.CustomFinch]
        )

      {finch_name, _finch_opts, _build_opts} = Pool.resolve_finch_options(request.options)

      assert request.options[:finch] == MyApp.CustomFinch
      assert finch_name == MyApp.CustomFinch
    end

    test "builds a streaming Finch request for Google models" do
      model = ReqLLM.model!("google:gemini-2.5-flash")
      context = Context.new([Context.user("Hello")])

      assert {:ok, %Finch.Request{} = finch_request, _http_context, _canonical_json} =
               FinchClient.build_stream_request(
                 Google,
                 model,
                 context,
                 [api_key: "test"],
                 ReqLLM.Finch
               )

      assert finch_request.path == "/v1beta/models/gemini-2.5-flash:streamGenerateContent"
      assert finch_request.query == "alt=sse"
    end
  end
end
