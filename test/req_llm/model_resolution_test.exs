defmodule ReqLLM.ModelResolutionTest do
  use ExUnit.Case, async: true

  defmodule KeyProbe do
    @behaviour ReqLLM.Cache

    @impl true
    def generate_key(model, _request, opts) do
      send(opts[:owner], {:cache_model, model})
      make_ref()
    end

    @impl true
    def get(_key, _opts), do: {:error, :not_found}

    @impl true
    def put(_key, _value, _ttl, _opts), do: :ok

    @impl true
    def delete(_key, _opts), do: :ok
  end

  defmodule FixedRouter do
    @behaviour ReqLLM.Router

    defstruct [:model]

    @impl true
    def resolve(%__MODULE__{model: model}, %ReqLLM.Router.Request{}), do: {:ok, model}
  end

  setup do
    Req.Test.stub(__MODULE__.HTTP, fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      model = Jason.decode!(raw_body)["model"]

      if String.ends_with?(conn.request_path, "/responses") do
        Req.Test.json(conn, %{
          "id" => "resp-1",
          "object" => "response",
          "model" => model,
          "status" => "completed",
          "output" => [
            %{
              "type" => "message",
              "role" => "assistant",
              "content" => [%{"type" => "output_text", "text" => "ok"}]
            }
          ],
          "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
        })
      else
        Req.Test.json(conn, %{
          "id" => "chat-1",
          "model" => model,
          "choices" => [%{"message" => %{"role" => "assistant", "content" => "ok"}}],
          "usage" => %{"prompt_tokens" => 2, "completion_tokens" => 1, "total_tokens" => 3}
        })
      end
    end)

    :ok
  end

  defp generate(model_input) do
    ReqLLM.generate_text(model_input, "Hi",
      api_key: "test-key",
      cache: KeyProbe,
      cache_options: [owner: self()],
      req_http_options: [plug: {Req.Test, __MODULE__.HTTP}]
    )
  end

  test "generation resolves a static input once and keeps a Router's model as the router built it" do
    raw = %LLMDB.Model{provider: :openai, id: "gpt-4o-mini"}

    cases = [
      {"openai:gpt-4o-mini", ReqLLM.model!("openai:gpt-4o-mini")},
      {{:openai, "gpt-4o-mini", []}, ReqLLM.model!("openai:gpt-4o-mini")},
      {{:openai, id: "gpt-4o-mini"}, ReqLLM.model!("openai:gpt-4o-mini")},
      {%FixedRouter{model: raw}, raw}
    ]

    for {input, expected} <- cases do
      assert ReqLLM.model!(expected) != expected
      assert {:ok, _response} = generate(input)
      assert_received {:cache_model, ^expected}
    end
  end
end
