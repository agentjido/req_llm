defmodule ReqLLM.Providers.TrustedRouter do
  @moduledoc """
  TrustedRouter provider using the OpenAI-compatible Chat Completions API.

  TrustedRouter exposes models from many vendors through `https://api.trustedrouter.com/v1`,
  so this provider reuses ReqLLM's OpenAI-compatible request, response, and streaming defaults.
  Model IDs use the `vendor/model` form, for example `deepseek/deepseek-v4-flash`.
  `GET https://api.trustedrouter.com/v1/models` lists the available models without a key.
  An ID that is not in LLMDB yet still works; ReqLLM logs an unverified-model warning.

  ## Configuration

      TRUSTEDROUTER_API_KEY=your-trustedrouter-api-key

  Create a key at https://trustedrouter.com/console/api-keys?utm_source=reqllm.

  Requests carry a fixed `X-Title: ReqLLM` header so TrustedRouter can tell which app they come from.

  ## Examples

      ReqLLM.generate_text("trustedrouter:deepseek/deepseek-v4-flash", "Hello!")

      ReqLLM.stream_text("trustedrouter:anthropic/claude-sonnet-5.5", "Tell me a story",
        max_tokens: 512
      )
  """

  use ReqLLM.Provider,
    id: :trustedrouter,
    default_base_url: "https://api.trustedrouter.com/v1",
    default_env_key: "TRUSTEDROUTER_API_KEY"

  alias ReqLLM.Provider.Defaults

  @provider_schema []
  @supported_operations [:chat, :object]
  @app_title "ReqLLM"

  @impl ReqLLM.Provider
  def prepare_request(operation, model_spec, input, opts)
      when operation in @supported_operations do
    Defaults.prepare_request(__MODULE__, operation, model_spec, input, opts)
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    unsupported_operation(operation)
  end

  @impl ReqLLM.Provider
  def attach(request, model, opts) do
    request
    |> Req.Request.put_new_header("x-title", @app_title)
    |> then(&Defaults.default_attach(__MODULE__, &1, model, opts))
  end

  @doc false
  def streaming_http(_model, api_key, _opts) do
    %{
      path: "/chat/completions",
      headers: [
        {"Authorization", "Bearer " <> api_key},
        {"Content-Type", "application/json"},
        {"x-title", @app_title}
      ]
    }
  end

  defp unsupported_operation(operation) do
    {:error,
     ReqLLM.Error.Invalid.Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(__MODULE__)}. Supported operations: #{inspect(@supported_operations)}"
     )}
  end
end
