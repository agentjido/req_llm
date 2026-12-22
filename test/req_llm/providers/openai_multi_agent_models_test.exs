defmodule ReqLLM.Providers.OpenAIMultiAgentModelsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.OpenAI

  test "enables multi-agent for GPT-6.1 Sol and GPT-5.6 snapshots" do
    for id <- ["gpt-6.1-sol-2026-05-01", "gpt-5.6", "gpt-5.6-2026-04-01"] do
      model = ReqLLM.model!(%{provider: :openai, id: id})

      assert {:ok, request} =
               OpenAI.prepare_request(:chat, model, "Hello",
                 api_key: "test-key",
                 provider_options: [multi_agent: [enabled: true]]
               )

      request = OpenAI.encode_body(request)
      assert Req.Request.get_header(request, "openai-beta") == ["responses_multi_agent=v1"]
      assert Jason.decode!(request.body)["multi_agent"] == %{"enabled" => true}
    end
  end

  test "rejects a multi-agent configuration that is not a map or keyword list" do
    model = ReqLLM.model!(%{provider: :openai, id: "gpt-6.1-sol"})

    assert {:error, error} =
             OpenAI.prepare_request(:chat, model, "Hello",
               api_key: "test-key",
               provider_options: [multi_agent: true]
             )

    assert Exception.message(error) =~ "multi_agent must be a map or keyword list"
  end

  test "treats items without a root agent attribution as subagent output" do
    assert OpenAI.MultiAgent.root_item?(%{agent: %{agent_name: "/root"}})
    refute OpenAI.MultiAgent.root_item?(%{agent: %{agent_name: "/root/researcher"}})
  end
end
