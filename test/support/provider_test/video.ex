defmodule ReqLLM.ProviderTest.Video do
  @moduledoc """
  A video scenario spans submission and every poll. Explicit IDs support
  hosted models that do not have a catalog entry yet.
  """

  defmacro __using__(opts) do
    provider = Keyword.fetch!(opts, :provider)
    models = Keyword.fetch!(opts, :models)

    quote bind_quoted: [provider: provider, models: models] do
      use ExUnit.Case, async: false
      @moduletag :coverage
      @moduletag category: :video, provider: provider, timeout: 300_000
      @provider provider

      for id <- models, ReqLLM.ProviderTest.Video.selected?(provider, id) do
        @model %LLMDB.Model{
          provider: @provider,
          id: id,
          provider_model_id: id,
          capabilities: %{video: true}
        }
        @tag model: id
        @tag ReqLLM.Test.CompatibilityScenario.tag!(:video_basic)
        test "#{id} submits a video and polls until completion" do
          name = ReqLLM.Test.CompatibilityScenario.fixture!(:video_basic)

          ReqLLM.Test.VideoFixture.run(@model, name, fn opts, interval ->
            {:ok, task} =
              ReqLLM.generate_video(
                @model,
                [prompt: "A red ball bouncing on a beach at sunset"],
                [duration: 4, resolution: "768P", ratio: "16:9"] ++ opts
              )

            assert is_binary(task.task_id)

            {:ok, completed} =
              ReqLLM.wait_video(
                @model,
                task.task_id,
                [timeout: 240_000, poll_interval: interval] ++ opts
              )

            assert completed.task_id == task.task_id
            assert completed.status == :succeeded
            assert is_binary(completed.url)
          end)
        end
      end
    end
  end

  @doc false
  def selected?(provider, id) do
    patterns = String.split(System.get_env("REQ_LLM_MODELS", "all"), [",", " "], trim: true)
    Enum.any?(patterns, &(&1 in ["all", "*:*", "#{provider}:*", "#{provider}:#{id}"]))
  end
end
