defmodule ReqLLM.RouterTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Router
  alias ReqLLM.Router.Request

  defmodule StaticRouter do
    @behaviour Router

    defstruct [:model_spec]

    @impl true
    def resolve(%__MODULE__{model_spec: model_spec}, %Request{}), do: ReqLLM.model(model_spec)
  end

  defmodule InspectingRouter do
    @behaviour Router

    defstruct [:test_pid]

    @impl true
    def resolve(%__MODULE__{test_pid: test_pid}, %Request{} = request) do
      send(test_pid, {:resolve, request})
      {:error, :stopped_after_routing}
    end
  end

  defmodule InvalidResultRouter do
    @behaviour Router

    defstruct []

    @impl true
    def resolve(%__MODULE__{}, %Request{}), do: {:ok, "openai:gpt-4o-mini"}
  end

  defmodule ContextRouter do
    @behaviour Router

    defstruct [:test_pid]

    @impl true
    def resolve(%__MODULE__{test_pid: test_pid}, %Request{} = request) do
      [message] = request.context.messages
      [%{text: prompt}] = message.content
      send(test_pid, {:routed, prompt, request.routing_context})
      ReqLLM.model(request.routing_context.model)
    end
  end

  defmodule CallbackOnly do
    defstruct []

    def resolve(%__MODULE__{}, %Request{}), do: ReqLLM.model("openai:gpt-4o-mini")
  end

  test "an application struct implements the router behaviour directly" do
    router = %StaticRouter{model_spec: "openai:gpt-4o-mini"}
    assert Router.implementation?(router)
    refute Router.implementation?(%CallbackOnly{})
    refute Router.implementation?("openai:gpt-4o-mini")

    assert {:ok, request} = Request.new("Hello")

    assert {:ok, %LLMDB.Model{provider: :openai, id: "gpt-4o-mini"}} =
             Router.resolve(router, request)
  end

  test "router callbacks must return a concrete LLMDB model" do
    assert {:ok, request} = Request.new("Hello")

    assert {:error, error} = Router.resolve(%InvalidResultRouter{}, request)
    assert error.tag == :invalid_router_result
    assert Exception.message(error) =~ "must return {:ok, %LLMDB.Model{}}"

    assert {:error, error} = Router.resolve(%CallbackOnly{}, request)
    assert error.tag == :invalid_router
  end

  test "request normalizes context and exposes only stable routing data" do
    tool =
      ReqLLM.Tool.new!(
        name: "lookup",
        description: "Looks up a value",
        parameter_schema: [],
        callback: fn _arguments -> {:ok, "value"} end
      )

    assert {:ok, request} =
             Request.new("Hello",
               system_prompt: "Be brief",
               tools: [tool],
               reasoning_effort: :high,
               routing_context: %{tenant: "acme"},
               api_key: "secret"
             )

    assert %ReqLLM.Context{} = request.context
    assert Enum.map(request.context.messages, & &1.role) == [:system, :user]
    assert request.context.tools == [tool]
    assert request.routing_context == %{tenant: "acme"}

    assert request |> Map.from_struct() |> Map.keys() |> Enum.sort() == [
             :context,
             :routing_context
           ]

    refute inspect(request) =~ "secret"
  end

  test "routing_context must be a map" do
    assert {:error, error} =
             Request.new("Hello", routing_context: [:not, :a, :map])

    assert error.tag == :invalid_routing_context
  end

  test "request schema requires a normalized context" do
    request = %Request{context: "Hello", routing_context: %{}}

    assert {:error, _errors} = Zoi.parse(Request.schema(), request)
  end

  test "generate_text continues through the existing provider path after routing" do
    router = %StaticRouter{model_spec: "openai:gpt-4o-mini"}

    Req.Test.stub(__MODULE__.TextHTTP, fn conn ->
      assert conn.body_params["model"] == "gpt-4o-mini"

      Req.Test.json(conn, %{
        "id" => "response-1",
        "model" => "gpt-4o-mini",
        "choices" => [%{"message" => %{"role" => "assistant", "content" => "Hello"}}],
        "usage" => %{"prompt_tokens" => 2, "completion_tokens" => 1, "total_tokens" => 3}
      })
    end)

    assert {:ok, response} =
             ReqLLM.generate_text(router, "Hi",
               api_key: "test-key",
               routing_context: %{request_class: :interactive},
               req_http_options: [plug: {Req.Test, __MODULE__.TextHTTP}]
             )

    assert response.model == "gpt-4o-mini"
  end

  test "concurrent calls through one router keep their own context and selected model" do
    Req.Test.stub(__MODULE__.IsolationHTTP, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      body = Jason.decode!(raw_body)
      [prompt] = Regex.run(~r/prompt-\d+/, raw_body)

      if String.ends_with?(conn.request_path, "/responses") do
        Req.Test.json(conn, %{
          "id" => "resp-#{prompt}",
          "object" => "response",
          "model" => body["model"],
          "status" => "completed",
          "output" => [
            %{
              "type" => "message",
              "role" => "assistant",
              "content" => [%{"type" => "output_text", "text" => prompt}]
            }
          ],
          "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
        })
      else
        Req.Test.json(conn, %{
          "id" => "chat-#{prompt}",
          "model" => body["model"],
          "choices" => [%{"message" => %{"role" => "assistant", "content" => prompt}}],
          "usage" => %{"prompt_tokens" => 2, "completion_tokens" => 1, "total_tokens" => 3}
        })
      end
    end)

    router = %ContextRouter{test_pid: self()}
    specs = ["openai:gpt-4o-mini", "openai:gpt-4.1-mini"]

    calls =
      for index <- 1..12 do
        spec = Enum.at(specs, rem(index, 2))
        {"prompt-#{index}", spec, %{model: spec, call: index}}
      end

    results =
      calls
      |> Task.async_stream(
        fn {prompt, _spec, routing_context} ->
          ReqLLM.generate_text(router, prompt,
            api_key: "test-key",
            routing_context: routing_context,
            req_http_options: [plug: {Req.Test, __MODULE__.IsolationHTTP}]
          )
        end,
        max_concurrency: 12,
        ordered: true
      )
      |> Enum.map(fn {:ok, result} -> result end)

    for {{prompt, spec, routing_context}, result} <- Enum.zip(calls, results) do
      assert {:ok, response} = result
      assert ReqLLM.Response.text(response) == prompt
      assert response.model == ReqLLM.model!(spec).id
      assert_received {:routed, ^prompt, ^routing_context}
    end
  end

  test "all generation forms send the same minimal request to the router" do
    router = %InspectingRouter{test_pid: self()}
    routing_context = %{speed: :fast}

    assert {:error, :stopped_after_routing} =
             ReqLLM.generate_text(router, "text prompt",
               reasoning_effort: :medium,
               routing_context: routing_context
             )

    assert_receive {:resolve,
                    %Request{
                      context: %ReqLLM.Context{},
                      routing_context: ^routing_context
                    }}

    assert {:error, :stopped_after_routing} =
             ReqLLM.stream_text(router, "stream prompt", routing_context: routing_context)

    assert_receive {:resolve,
                    %Request{
                      context: %ReqLLM.Context{},
                      routing_context: ^routing_context
                    }}

    schema = [name: [type: :string, required: true]]

    assert {:error, :stopped_after_routing} =
             ReqLLM.generate_object(router, "object prompt", schema,
               routing_context: routing_context
             )

    assert_receive {:resolve,
                    %Request{
                      context: %ReqLLM.Context{},
                      routing_context: ^routing_context
                    }}

    assert {:error, :stopped_after_routing} =
             ReqLLM.stream_object(router, "stream object prompt", schema,
               routing_context: routing_context
             )

    assert_receive {:resolve,
                    %Request{
                      context: %ReqLLM.Context{},
                      routing_context: ^routing_context
                    }}

    output = ReqLLM.Output.object(schema)

    assert {:error, :stopped_after_routing} =
             ReqLLM.generate_text(router, "output prompt",
               output: output,
               routing_context: routing_context
             )

    assert_receive {:resolve,
                    %Request{
                      context: %ReqLLM.Context{},
                      routing_context: ^routing_context
                    }}
  end
end
