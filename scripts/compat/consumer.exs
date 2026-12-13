Code.require_file("../../test/support/v1_api.ex", __DIR__)
Application.put_env(:req_llm, :load_dotenv, false)
{:ok, _} = Application.ensure_all_started(:req_llm)
Logger.configure(level: :warning)
ExUnit.start(seed: 173)
root = Path.expand("../..", __DIR__)

for path <-
      ~w(test/contracts/v1_application_api_test.exs test/contracts/no_req_dependency_contract_test.exs test/req_llm/v1_compatibility_test.exs test/req_llm/v1_finch_test.exs test/req_llm/http_options_alias_test.exs test/req_llm/test_test.exs),
    do: Code.require_file(path, root)

defmodule PackagedApplicationTest do
  use ExUnit.Case, async: true

  test "an application can extend the consolidated request protocol" do
    assert ReqLLM.Telemetry.RequestSource.server(%Consumer.Source{host: "local"}) == %{
             address: "local"
           }
  end

  test "the packaged deprecation ledger, scenario catalog and Mix entry points are available" do
    assert :ok = ReqLLM.Migration.validate_ledger()

    assert Enum.any?(
             ReqLLM.Compatibility.ScenarioCatalog.operation_routes(),
             &(&1.operation == :transcription)
           )

    for task <- [
          Mix.Tasks.ReqLlm.Billing,
          Mix.Tasks.ReqLlm.Doctor,
          Mix.Tasks.ReqLlm.Gen,
          Mix.Tasks.ReqLlm.ModelCompat,
          Mix.Tasks.ReqLlm.ModelSupport,
          Mix.Tasks.ReqLlm.ProviderDrift,
          Mix.Tasks.Test.Livebooks
        ] do
      assert Code.ensure_loaded?(task)
      assert function_exported?(task, :run, 1)
    end
  end

  test "a provider in a separate package controls the public stream request" do
    ReqLLM.Providers.register!(Consumer.Provider)

    adapter =
      ReqLLM.Test.stream([
        ~s(data: {"choices":[{"index":0,"delta":{"content":"ok"}}]}\n\n),
        "data: [DONE]\n\n"
      ])
      |> ReqLLM.Test.capture()

    assert {:ok, response} =
             ReqLLM.stream_text(%{provider: :consumer, id: "local"}, "test",
               api_key: "offline",
               max_retries: 0,
               http_options: [adapter: adapter]
             )

    assert ReqLLM.StreamResponse.text(response) == "ok"
    assert_receive {:req_llm_request, request}
    assert request.url.path == "/consumer"
    assert {"x-owner", "app"} in request.headers
    assert Jason.decode!(request.body)["client"] == "consumer"
    refute_received {:req_llm_request, _}
  end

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
