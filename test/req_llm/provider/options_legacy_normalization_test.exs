defmodule ReqLLM.Provider.OptionsLegacyNormalizationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Provider.Options

  defmodule PlainProvider do
    @behaviour ReqLLM.Provider

    def provider_id, do: :plain
    def default_base_url, do: "https://api.plain.test"
    def supported_provider_options, do: []

    def attach(_request, _model, _opts), do: nil
    def prepare_request(_operation, _model, _input, _opts), do: {:error, :not_implemented}
    def encode_body(_request), do: nil
    def decode_response(_response), do: nil
  end

  @model %LLMDB.Model{provider: :plain, id: "plain-model"}

  describe "process/4 legacy option shapes" do
    test "renames :stop_sequences to :stop" do
      {:ok, processed} = Options.process(PlainProvider, :chat, @model, stop_sequences: ["END"])

      assert processed[:stop] == ["END"]
      refute Keyword.has_key?(processed, :stop_sequences)
    end

    test "wraps a single tool in a list" do
      tool = ReqLLM.Tool.new!(name: "clock", description: "Clock", callback: fn _ -> {:ok, 1} end)

      {:ok, processed} = Options.process(PlainProvider, :chat, @model, tools: tool)

      assert processed[:tools] == [tool]
    end

    test "returns an error for provider options that are not a keyword list" do
      assert {:error, %ArgumentError{message: message}} =
               Options.process(PlainProvider, :chat, @model, provider_options: ["not", "keyword"])

      assert message =~ "expected a keyword list"
    end

    test "adds a migration tip when legacy structured-output options are passed" do
      assert {:error, %ReqLLM.Error.Unknown.Unknown{error: error}} =
               Options.process(PlainProvider, :chat, @model, mode: :json)

      assert error.message =~ "unknown options [:mode]"
      assert error.message =~ "Tip: Use the :output option with a ReqLLM.Output descriptor."
    end
  end

  describe "generation option helpers" do
    test "extract_generation_opts/1 keeps only generation options" do
      assert Options.extract_generation_opts(temperature: 0.7, custom_param: "x", max_tokens: 10) ==
               [temperature: 0.7, max_tokens: 10]
    end

    test "filter_generation_options/2 keeps only the requested keys in order" do
      assert Options.filter_generation_options([temperature: 0.7, seed: 1, top_p: 0.9], [
               :top_p,
               :temperature
             ]) == [temperature: 0.7, top_p: 0.9]
    end
  end

  describe "put_model_max_tokens_default/3 for unresolvable models" do
    test "uses a positive fallback when the model cannot be resolved" do
      assert Options.put_model_max_tokens_default([], "unknown_provider:model", fallback: 512) ==
               [max_tokens: 512]

      assert Options.put_model_max_tokens_default([], "unknown_provider:model",
               fallback: 512,
               key: :max_output_tokens
             ) == [max_output_tokens: 512]
    end

    test "keeps options unchanged without a usable fallback or when a limit is present" do
      assert Options.put_model_max_tokens_default([seed: 1], "unknown_provider:model") == [
               seed: 1
             ]

      assert Options.put_model_max_tokens_default([], "unknown_provider:model", fallback: 0) == []

      assert Options.put_model_max_tokens_default(
               [max_completion_tokens: 50],
               "unknown_provider:model",
               fallback: 512
             ) == [max_completion_tokens: 50]
    end
  end
end
