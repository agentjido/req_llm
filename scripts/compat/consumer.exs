Application.put_env(:req_llm, :load_dotenv, false)
{:ok, _} = Application.ensure_all_started(:req_llm)
Logger.configure(level: :emergency)
ExUnit.start(seed: 173)
root = Path.expand("../..", __DIR__)

for path <- ~w(test/contracts/v1_application_api_test.exs test/req_llm/v1_compatibility_test.exs),
    do: Code.require_file(path, root)

defmodule PackagedApplicationTest do
  use ExUnit.Case, async: true

  test "a dependency-only application can intercept a buffered request" do
    refute Code.ensure_loaded?(ReqLLM.HTTP.Test)
    owner = self()

    adapter = fn req ->
      send(owner, {:intercepted, req.method})

      raw = %{
        "id" => "r1",
        "model" => "gpt-4o",
        "choices" => [
          %{
            "index" => 0,
            "message" => %{"role" => "assistant", "content" => "ok"},
            "finish_reason" => "stop"
          }
        ]
      }

      {:ok,
       ReqLLM.HTTP.Response.new(
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: Jason.encode!(raw)
       )}
    end

    assert {:ok, result} =
             ReqLLM.generate_text(
               %{provider: :openai, id: "local", extra: %{wire: %{protocol: "openai_chat"}}},
               "sample",
               api_key: "offline",
               base_url: "http://127.0.0.1:1",
               max_retries: 0,
               http_options: [adapter: adapter]
             )

    assert_receive {:intercepted, :post}
    assert ReqLLM.Response.text(result) == "ok"
  end
end
