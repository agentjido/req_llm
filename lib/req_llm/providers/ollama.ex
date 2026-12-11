defmodule ReqLLM.Providers.Ollama do
  @moduledoc """
  Ollama provider — local LLM inference via Ollama's OpenAI-compatible API.

  Routes to Ollama's `/v1` endpoint (port 11434 by default). No API key required.

  ## Usage

      # In jido_ai model alias config
      config :jido_ai, model_aliases: [default: "ollama:gemma4:27b"]

      # Direct usage
      ReqLLM.generate_text("ollama:llama3", "Hello!")
      ReqLLM.generate_object("ollama:llama3", "Extract the name", schema)

  ## Configuration

      # Optional — defaults to http://localhost:11434/v1
      config :req_llm, :ollama, base_url: "http://my-ollama-host:11434/v1"

  ## Ollama-Specific Options

  Pass via `provider_options:` keyword:

  - `num_ctx` — context window size in tokens (Ollama `options.num_ctx`)
  - `keep_alive` — how long to keep model loaded, e.g. `"30m"` or `0` to unload immediately

  ## Reasoning models

  `reasoning_effort` is a **core** ReqLLM option. ReqLLM's default body
  builder accepts it but does not emit it, so this provider forwards it.
  `"none"` disables thinking entirely for reasoning models. Ollama honors
  this on the `/v1` endpoint; the native `think` flag does not apply there.

  ## Examples

      ReqLLM.generate_text("ollama:gemma4:27b", "Hello",
        provider_options: [num_ctx: 16_384, keep_alive: "30m"]
      )

      # Disable thinking on a reasoning model:
      ReqLLM.generate_object("ollama:qwen3:14b", "Extract entities…", schema,
        reasoning_effort: :none
      )
  """

  use ReqLLM.Provider,
    id: :ollama,
    default_base_url: "http://localhost:11434/v1",
    auth: :none

  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Evaluation.{Execution, Protocol}
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.Options

  @reasoning_efforts [:none, :low, :medium, :high, :max]
  @reasoning_effort_strings Enum.map(@reasoning_efforts, &Atom.to_string/1)

  @provider_schema [
    num_ctx: [
      type: :non_neg_integer,
      doc: "Context window size in tokens (passed as options.num_ctx in Ollama body)"
    ],
    keep_alive: [
      type: {:or, [:string, :non_neg_integer]},
      doc: "How long to keep model loaded (e.g. \"30m\", 0). Top-level body field."
    ],
    response_format: [
      type: :map,
      doc: "Response format configuration for Ollama's OpenAI-compatible API"
    ]
  ]

  @impl ReqLLM.Provider
  def translate_options(_operation, _model, opts) do
    {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)

    case normalize_reasoning_effort(reasoning_effort) do
      {:ok, nil} ->
        {opts, []}

      {:ok, normalized} ->
        {Keyword.put(opts, :reasoning_effort, normalized), []}

      {:clamped, normalized} ->
        warning =
          "Ollama reasoning_effort #{inspect(reasoning_effort)} was clamped to " <>
            inspect(normalized)

        {Keyword.put(opts, :reasoning_effort, normalized), [warning]}

      :unsupported ->
        warning =
          "Ollama supports reasoning_effort values :none, :low, :medium, :high, and :max; " <>
            "#{inspect(reasoning_effort)} will be ignored"

        {opts, [warning]}
    end
  end

  @impl ReqLLM.Provider
  def evaluation_protocols, do: ["typesafe_systemone"]

  @impl ReqLLM.Provider
  def prepare_request(:evaluate, model_spec, input, opts) do
    with {:ok, model} <- ReqLLM.model(model_spec),
         {:ok, execution} <- Execution.contract(model),
         {:ok, endpoint} <-
           Execution.endpoint(
             model,
             Options.effective_base_url(__MODULE__, model, []),
             opts
           ) do
      contract =
        endpoint
        |> Map.put(:wire_protocol, execution.wire_protocol)
        |> Map.put(
          :provider_model_id,
          execution[:provider_model_id] || model.provider_model_id || model.id
        )

      Protocol.prepare_request(model, input, opts, contract, nil)
    end
  end

  def prepare_request(:object, model_spec, prompt, opts) do
    Defaults.prepare_json_schema_object_request(__MODULE__, model_spec, prompt, opts)
  end

  def prepare_request(:chat, model_spec, prompt, opts) do
    Defaults.prepare_chat_request(__MODULE__, model_spec, prompt, opts)
  end

  def prepare_request(:embedding, model_spec, text, opts) do
    Defaults.prepare_embedding_request(__MODULE__, model_spec, text, opts)
  end

  def prepare_request(operation, _model_spec, _input, _opts) do
    supported = [:chat, :object, :embedding, :evaluate]

    {:error,
     Parameter.exception(
       parameter:
         "operation: #{inspect(operation)} not supported by #{inspect(__MODULE__)}. " <>
           "Supported operations: #{inspect(supported)}"
     )}
  end

  @doc """
  Builds the Ollama request body.

  Extends the standard OpenAI-compat body with Ollama-specific fields:
  - `options.num_ctx` — nested under the `options` map (Ollama model parameter)
  - `keep_alive` — top-level field controlling how long the model stays loaded
  - `reasoning_effort` — top-level field controlling thinking (`"none"` disables it).
    `default_build_body/4` recognizes `reasoning_effort` as an option but does not
    emit it, so the Ollama provider forwards it here.
  """
  @impl ReqLLM.Provider
  def build_body(operation, model, input, opts) do
    provider_opts = opts[:provider_options] || []

    Defaults.default_build_body(operation, model, input, opts)
    |> maybe_add_num_ctx(opts[:num_ctx] || provider_opts[:num_ctx])
    |> maybe_add_keep_alive(opts[:keep_alive] || provider_opts[:keep_alive])
    |> maybe_add_reasoning_effort(opts[:reasoning_effort])
  end

  @impl ReqLLM.Provider
  def decode_response(%Request{} = request, %HTTPResponse{} = response) do
    operation =
      Request.get_private(request, :operation) || Request.get_option(request, :operation)

    case operation do
      :evaluate -> Protocol.decode_response(request, response)
      _other -> Defaults.default_decode_response(request, response)
    end
  end

  defp maybe_add_num_ctx(body, nil), do: body
  defp maybe_add_num_ctx(body, num_ctx), do: Map.put(body, :options, %{num_ctx: num_ctx})

  defp maybe_add_keep_alive(body, nil), do: body
  defp maybe_add_keep_alive(body, keep_alive), do: Map.put(body, :keep_alive, keep_alive)

  defp maybe_add_reasoning_effort(body, nil), do: body

  defp maybe_add_reasoning_effort(body, effort),
    do: Map.put(body, :reasoning_effort, to_string(effort))

  defp normalize_reasoning_effort(nil), do: {:ok, nil}
  defp normalize_reasoning_effort(:default), do: {:ok, nil}
  defp normalize_reasoning_effort("default"), do: {:ok, nil}
  defp normalize_reasoning_effort(:minimal), do: {:clamped, "low"}
  defp normalize_reasoning_effort("minimal"), do: {:clamped, "low"}
  defp normalize_reasoning_effort(:xhigh), do: {:clamped, "max"}
  defp normalize_reasoning_effort("xhigh"), do: {:clamped, "max"}

  defp normalize_reasoning_effort(effort) when effort in @reasoning_efforts,
    do: {:ok, Atom.to_string(effort)}

  defp normalize_reasoning_effort(effort) when is_binary(effort) do
    if effort in @reasoning_effort_strings,
      do: {:ok, effort},
      else: :unsupported
  end

  defp normalize_reasoning_effort(_effort), do: :unsupported

  @doc false
  @spec resolved_doctor_requirement() :: {:all, []}
  def resolved_doctor_requirement, do: {:all, []}

  @doc false
  @spec resolved_credential_requirement() :: :none
  def resolved_credential_requirement, do: :none
end
