defmodule ReqLLM.Coverage.XAI.WatermarkTest do
  use ExUnit.Case, async: false

  import ReqLLM.Test.Helpers

  alias ReqLLM.ProviderTest.Comprehensive
  alias ReqLLM.Response
  alias ReqLLM.Test.{CompatibilityScenario, Fixtures}

  @moduletag :coverage
  @moduletag provider: "xai"
  @moduletag model: "grok-4.3"
  @moduletag timeout: 180_000

  @model_spec "xai:grok-4.3"

  if Fixtures.mode() == :record do
    @moduletag skip: "The comprehensive and web search tests record these four fixtures"
  end

  @tag CompatibilityScenario.tag!(:basic)
  test "replays watermark metadata from a Chat Completions response" do
    assert_watermark(Comprehensive.basic(:xai, @model_spec), :basic)
  end

  @tag CompatibilityScenario.tag!(:streaming)
  test "replays watermark metadata from a streamed Chat Completions response" do
    assert_watermark(Comprehensive.streaming(:xai, @model_spec), :streaming)
  end

  @tag CompatibilityScenario.tag!(:web_search_basic)
  test "replays watermark metadata from a Responses API response" do
    opts =
      fixture_opts(CompatibilityScenario.fixture!(:web_search_basic),
        xai_tools: [%{type: "web_search"}]
      )

    assert {:ok, response} =
             ReqLLM.generate_text(
               @model_spec,
               "Use web search to find one recent AI model announcement and cite the source.",
               opts
             )

    assert_watermark(response, :web_search_basic)
  end

  @tag CompatibilityScenario.tag!(:web_search_streaming)
  test "replays watermark metadata from a streamed Responses API response" do
    opts =
      fixture_opts(CompatibilityScenario.fixture!(:web_search_streaming),
        stream: true,
        xai_tools: [%{type: "web_search"}]
      )

    assert {:ok, stream_response} =
             ReqLLM.stream_text(
               @model_spec,
               "Use web search to find one recent AI model announcement and cite the source.",
               opts
             )

    assert {:ok, response} = ReqLLM.StreamResponse.to_response(stream_response)
    assert_watermark(response, :web_search_streaming)
  end

  defp assert_watermark(response, scenario) do
    path = Fixtures.replay_file(@model_spec, CompatibilityScenario.fixture!(scenario))
    fixture = path |> File.read!() |> Jason.decode!()
    assert [value] = List.wrap(get_in(fixture, ["response", "headers", "x-watermark"]))
    assert value in ["true", "false"]

    expected = value == "true"
    assert response.provider_meta[:watermarked] == expected
    assert Response.call_metadata(response).provider_metadata[:watermarked] == expected
    refute Map.has_key?(response.provider_meta, :headers)
    refute Map.has_key?(response.provider_meta, "headers")
  end
end
