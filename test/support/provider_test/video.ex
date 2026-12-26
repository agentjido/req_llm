defmodule ReqLLM.ProviderTest.Video do
  @moduledoc """
  A video scenario covers submission and every poll for the selected model.
  """

  defmacro __using__(opts) do
    provider = Keyword.fetch!(opts, :provider)

    quote bind_quoted: [provider: provider] do
      use ExUnit.Case, async: false
      @moduletag :coverage
      @moduletag category: :video, provider: provider, timeout: 300_000
      @models ReqLLM.Test.ModelMatrix.models_for_provider(provider, operation: :video)
      @settings if provider == :trustedrouter,
                  do: [],
                  else: [duration: 4, resolution: "768P", ratio: "16:9"]

      for spec <- @models do
        @model ReqLLM.model!(spec)
        if spec == "minimax:MiniMax-H3", do: @tag(:architecture)
        @tag model: @model.id
        @tag ReqLLM.Test.CompatibilityScenario.tag!(:video_basic)
        test "#{spec} submits a video and polls until completion" do
          name = ReqLLM.Test.CompatibilityScenario.fixture!(:video_basic)

          ReqLLM.Test.VideoFixture.run(@model, name, fn opts, interval ->
            {:ok, task} =
              ReqLLM.generate_video(
                @model,
                [prompt: "A red ball bouncing on a beach at sunset"],
                @settings ++ opts
              )

            assert is_binary(task.task_id) and task.task_id != ""

            {:ok, completed} =
              ReqLLM.wait_video(
                @model,
                task.task_id,
                [timeout: 240_000, poll_interval: interval] ++ opts
              )

            assert completed.task_id == task.task_id
            assert completed.status == :succeeded
            assert %URI{scheme: "https", host: host} = URI.parse(completed.url)
            assert is_binary(host) and host != ""
          end)
        end
      end
    end
  end
end
