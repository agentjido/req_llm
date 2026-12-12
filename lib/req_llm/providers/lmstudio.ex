defmodule ReqLLM.Providers.LMStudio do
  @moduledoc """
  Local inference through LM Studio's OpenAI-compatible API.

  Supports chat, streaming, tool calling, image inputs, structured output, and
  embeddings when the selected model supports them. Model identifiers come from
  LM Studio's `/v1/models` endpoint; catalog membership is not required.

      model = ReqLLM.model!(%{provider: :lmstudio, id: "my-local-model"})
      ReqLLM.generate_text(model, "Hello!", reasoning_effort: :none)

  The default endpoint is `http://127.0.0.1:1234/v1`. Override it with `base_url`
  on a request or model, or `config :req_llm, :lmstudio, base_url: "..."`.

  Authentication is optional. For servers requiring a token, use `api_key`,
  `config :req_llm, :lmstudio_api_key`, or `LMSTUDIO_API_KEY`, in that order.

  Provider options include `ttl` (JIT-loaded model idle time in seconds),
  `repeat_penalty`, and `response_format`. Context size and model loading are
  configured in LM Studio. See the LM Studio provider guide for details.
  """

  use ReqLLM.Provider,
    id: :lmstudio,
    default_base_url: "http://127.0.0.1:1234/v1",
    default_env_key: "LMSTUDIO_API_KEY",
    auth: :optional_bearer

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Provider.Defaults

  @reasoning_efforts [:none, :minimal, :low, :medium, :high, :xhigh]
  @reasoning_effort_strings Enum.map(@reasoning_efforts, &Atom.to_string/1)

  @provider_schema [
    ttl: [type: :non_neg_integer, doc: "Idle time in seconds for a JIT-loaded model"],
    repeat_penalty: [type: :float, doc: "Repetition penalty supported by the model runtime"],
    response_format: [type: :map, doc: "OpenAI-compatible response format configuration"]
  ]

  @doc "Returns the provider name used in diagnostics."
  @spec display_name() :: String.t()
  def display_name, do: "LM Studio"

  @doc """
  Prepares chat, structured-output, or embedding `ReqLLM.HTTP.Request` structs.

  Explicit model maps are normalized without requiring catalog membership.
  Structured output uses the compiled schema as a native JSON response format.
  A configured LM Studio key becomes a bearer token; an absent key adds no auth.
  Unsupported operations return a structured parameter error.
  """
  @impl ReqLLM.Provider
  def prepare_request(:object, model_spec, prompt, opts) do
    Defaults.prepare_json_schema_object_request(
      __MODULE__,
      model_spec,
      prompt,
      opts,
      strict: true
    )
  end

  def prepare_request(:chat, model_spec, prompt, opts) do
    Defaults.prepare_chat_request(__MODULE__, model_spec, prompt, opts)
  end

  def prepare_request(:embedding, model_spec, text, opts) do
    Defaults.prepare_embedding_request(__MODULE__, model_spec, text, opts)
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    {:error,
     Parameter.exception(parameter: "LM Studio does not support operation #{inspect(operation)}")}
  end

  @doc """
  Extends the OpenAI-compatible body with LM Studio's chat inference controls.

  TTL, repetition penalty, and reasoning effort are emitted for chat and object
  requests. Embeddings retain the default embedding body format.
  """
  @impl ReqLLM.Provider
  def build_body(operation, model, input, opts) do
    body = Defaults.default_build_body(operation, model, input, opts)

    if operation == :embedding or opts[:operation] == :embedding do
      body
    else
      provider_opts = opts[:provider_options] || []

      reasoning_effort = opts[:reasoning_effort] && to_string(opts[:reasoning_effort])

      body
      |> maybe_put(:ttl, opts[:ttl] || provider_opts[:ttl])
      |> maybe_put(:repeat_penalty, opts[:repeat_penalty] || provider_opts[:repeat_penalty])
      |> maybe_put(:reasoning_effort, reasoning_effort)
    end
  end

  @doc """
  Normalizes reasoning effort while retaining canonical atoms for validation.

  The default effort is omitted and `:max` is clamped to `:xhigh` with a warning.
  Unsupported values are omitted with a warning. Reprocessing is idempotent;
  conversion to the wire string occurs only when building the request body.
  """
  @impl ReqLLM.Provider
  def translate_options(_operation, _model, opts) do
    {effort, opts} = Keyword.pop(opts, :reasoning_effort)

    case effort do
      value when value in [nil, :default, "default"] ->
        {opts, []}

      value when value in @reasoning_efforts or value in @reasoning_effort_strings ->
        {Keyword.put(opts, :reasoning_effort, normalize_effort(value)), []}

      value when value in [:max, "max"] ->
        {Keyword.put(opts, :reasoning_effort, :xhigh),
         ["LM Studio reasoning_effort :max was clamped to :xhigh"]}

      _other ->
        {opts, ["Unsupported LM Studio reasoning_effort #{inspect(effort)} will be ignored"]}
    end
  end

  defp normalize_effort(effort) when is_atom(effort), do: effort
  defp normalize_effort(effort), do: String.to_existing_atom(effort)

  @doc false
  @spec resolved_credential_requirement() :: :none
  def resolved_credential_requirement, do: :none
end
