defmodule Mix.Tasks.ReqLlm.Gen do
  @shortdoc "Generate text or objects from any AI model"

  @moduledoc """
  Generate text or a structured object. Generation can incur provider charges.

      mix req_llm.gen "Your prompt" [options]

  Use `mix req_llm.doctor --provider PROVIDER` to check credentials offline.
  ReqLLM uses LLMDB metadata and provider overrides for key names.

  ## Options

      --model, -m MODEL       Provider and model ID (provider:model)
      --system, -s SYSTEM     System prompt
      --max-tokens TOKENS     Output token limit
      --temperature, -t TEMP  Sampling temperature
      --reasoning-effort LEVEL  Provider reasoning effort
      --no-stream             Wait for the complete response
      --json                  Generate a structured object
      --schema SCHEMA         Override the default person schema for JSON
      --log-level, -l LEVEL   warning (content only), info (default), or debug

  ## Examples

      mix req_llm.gen "Explain recursion" --no-stream
      mix req_llm.gen "Describe Ada Lovelace" --json -l warning

  Set the default model with `config :req_llm, default_model: "provider:model"`.
  Output streams by default. Model capabilities depend on the provider.
  """
  use Mix.Task

  @preferred_cli_env ["req_llm.gen": :dev]
  alias ReqLLM.Generation.Command

  @impl Mix.Task
  def run(args) do
    {prompts, opts, level} = Command.parse(args)
    Logger.configure(level: if(level == :debug, do: :debug, else: :warning))
    Application.ensure_all_started(:req_llm)

    case Command.execute(prompts, opts, level) do
      :error -> System.halt(1)
      result -> result
    end
  end
end
