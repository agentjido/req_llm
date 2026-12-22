defmodule ReqLLM.OpenAI.SessionConnectTest do
  use ExUnit.Case, async: true

  alias ReqLLM.OpenAI.{Realtime, Responses}

  setup do
    {:ok, listener} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)

    {:ok,
     opts: [base_url: "http://127.0.0.1:#{port}/v1", connect_timeout: 1_000, api_key: "test-key"]}
  end

  describe "Realtime.connect/2" do
    test "rejects a model from another provider before connecting" do
      model = ReqLLM.model!("anthropic:claude-sonnet-4-5")

      assert {:error, %ReqLLM.Error.Invalid.Provider{provider: :anthropic}} =
               Realtime.connect(model, [])
    end

    test "returns the connection error when the endpoint refuses", %{opts: opts} do
      for spec <- ["openai:gpt-realtime", {:openai, "gpt-realtime", []}] do
        assert {:error, %WebSockex.ConnError{original: :econnrefused}} =
                 Realtime.connect(spec, opts)
      end
    end
  end

  describe "Responses.connect/2" do
    test "rejects a model from another provider before connecting" do
      assert {:error, %ReqLLM.Error.Invalid.Provider{provider: :anthropic}} =
               Responses.connect("anthropic:claude-sonnet-4-5")
    end

    test "returns the connection error when the endpoint refuses", %{opts: opts} do
      assert {:error, %WebSockex.ConnError{original: :econnrefused}} =
               Responses.connect("openai:gpt-5", opts)
    end
  end

  describe "Responses.steer/3" do
    test "rejects user messages whose content is neither text nor content items" do
      session = %Responses.Session{pid: self(), model: ReqLLM.model!("openai:gpt-6.1-sol")}

      input = [
        %{"role" => "user", "content" => [%{"type" => "input_text", "text" => "First"}]},
        %{"role" => "user", "content" => 42}
      ]

      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               Responses.steer(session, "resp_1", input)

      assert message =~ "nonempty user input"
    end
  end
end
