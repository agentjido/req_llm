defmodule ReqLLM.Telemetry.RequestOptionsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Telemetry.RequestOptions

  describe "extract/2" do
    test "drops nil values and stamps stream? from the mode" do
      for {mode, stream?} <- [sync: false, stream: true] do
        assert RequestOptions.extract(mode, []) == %{stream?: stream?},
               "mode #{inspect(mode)}"
      end
    end

    test "promotes scalar inference parameters" do
      result =
        RequestOptions.extract(:sync,
          temperature: 0.7,
          top_p: 0.9,
          max_tokens: 1024,
          seed: 42
        )

      assert result.temperature == 0.7
      assert result.top_p == 0.9
      assert result.max_tokens == 1024
      assert result.seed == 42
    end

    test "normalizes stop_sequences from :stop or :stop_sequences (string or list)" do
      assert %{stop_sequences: ["END"]} =
               RequestOptions.extract(:sync, stop: "END")

      assert %{stop_sequences: ["A", "B"]} =
               RequestOptions.extract(:sync, stop_sequences: ["A", "B"])
    end

    test "drops invalid choice counts" do
      assert :n not in Map.keys(RequestOptions.extract(:sync, n: 0))
      assert :n not in Map.keys(RequestOptions.extract(:sync, n: "two"))
      assert %{n: 3} = RequestOptions.extract(:sync, n: 3)
    end

    test "normalizes encoding_format into a list" do
      for {input, expected} <- [
            {"float", ["float"]},
            {["float", "base64"], ["float", "base64"]}
          ] do
        result = RequestOptions.extract(:sync, encoding_format: input)

        assert result[:encoding_formats] == expected, "encoding_format #{inspect(input)}"
      end
    end

    test "reads conversation_id from telemetry opt (keyword or map, atom or string key)" do
      assert %{conversation_id: "tid-1"} =
               RequestOptions.extract(:sync, telemetry: [conversation_id: "tid-1"])

      assert %{conversation_id: "tid-2"} =
               RequestOptions.extract(:sync, telemetry: %{"conversation_id" => "tid-2"})
    end

    test "service_tier falls back to provider_options" do
      assert %{service_tier: "priority"} =
               RequestOptions.extract(:sync, provider_options: [service_tier: "priority"])

      # top-level wins
      assert %{service_tier: "default"} =
               RequestOptions.extract(:sync,
                 service_tier: "default",
                 provider_options: [service_tier: "priority"]
               )
    end

    test "includes model-call timeout and retry controls" do
      assert %{
               receive_timeout: 5_000,
               total_timeout: 60_000,
               stream_idle_timeout: 10_000,
               max_retries: 2
             } =
               RequestOptions.extract(:stream,
                 receive_timeout: 5_000,
                 total_timeout: 60_000,
                 stream_idle_timeout: 10_000,
                 max_retries: 2
               )
    end
  end
end
