defmodule ReqLLM.Providers.Mistral do
  @moduledoc """
  Mistral provider built on the official Mistral chat completions and embeddings APIs.

  ## Implementation

  Uses the shared OpenAI-compatible defaults for request/response handling with
  targeted overrides for Mistral-specific request fields:

  - `random_seed` instead of `seed`
  - `parallel_tool_calls`
  - `prompt_mode`
  - `safe_prompt`
  - `prediction`
  - `metadata`
  - `response_format`
  - `output_dimension` and `output_dtype` for embeddings

  ## Configuration

      MISTRAL_API_KEY=your-api-key

  ## Examples

      ReqLLM.generate_text("mistral:mistral-small-latest", "Hello!")

      ReqLLM.generate_embedding(
        "mistral:mistral-embed",
        "hello world",
        dimensions: 512
      )
  """

  use ReqLLM.Provider,
    id: :mistral,
    default_base_url: "https://api.mistral.ai/v1",
    default_env_key: "MISTRAL_API_KEY"

  import ReqLLM.Provider.Utils, only: [maybe_put: 3, maybe_put_skip: 4]

  @provider_schema [
    random_seed: [
      type: :non_neg_integer,
      doc: "Seed for deterministic sampling"
    ],
    metadata: [
      type: {:or, [:map, :keyword_list]},
      doc: "Arbitrary request metadata"
    ],
    prediction: [
      type: {:or, [:map, :keyword_list]},
      doc: "Expected content prediction object"
    ],
    response_format: [
      type: {:or, [:map, :keyword_list]},
      doc: "Response format configuration"
    ],
    parallel_tool_calls: [
      type: :boolean,
      doc: "Whether to allow multiple tool calls in parallel"
    ],
    prompt_mode: [
      type: {:or, [{:in, [:reasoning]}, {:in, ["reasoning"]}]},
      doc: "Prompt mode for reasoning models"
    ],
    safe_prompt: [
      type: :boolean,
      doc: "Whether to inject Mistral's safety prompt"
    ],
    output_dimension: [
      type: :pos_integer,
      doc: "Requested output embedding dimensions"
    ],
    output_dtype: [
      type: {:in, ["float", "int8", "uint8", "binary", "ubinary"]},
      doc: "Output embedding data type"
    ]
  ]

  @impl ReqLLM.Provider
  def translate_options(_operation, _model, opts) do
    warnings = []

    {reasoning_effort, opts} = Keyword.pop(opts, :reasoning_effort)

    {opts, warnings} =
      case normalize_reasoning_effort(reasoning_effort) do
        nil when is_nil(reasoning_effort) or reasoning_effort == :default ->
          {opts, warnings}

        nil ->
          warning =
            "Mistral supports reasoning_effort values :none, :low, :medium, and :high; #{inspect(reasoning_effort)} will be ignored"

          {Keyword.delete(opts, :reasoning_effort), [warning | warnings]}

        normalized ->
          {Keyword.put(opts, :reasoning_effort, normalized), warnings}
      end

    {prompt_mode, opts} = Keyword.pop(opts, :prompt_mode)

    {opts, warnings} =
      case normalize_prompt_mode(prompt_mode) do
        nil when is_nil(prompt_mode) ->
          {opts, warnings}

        nil ->
          warning =
            "Mistral supports prompt_mode value :reasoning; #{inspect(prompt_mode)} will be ignored"

          {Keyword.delete(opts, :prompt_mode), [warning | warnings]}

        normalized ->
          {Keyword.put(opts, :prompt_mode, normalized), warnings}
      end

    {opts, Enum.reverse(warnings)}
  end

  @impl ReqLLM.Provider
  @spec build_body(atom(), LLMDB.Model.t(), term(), keyword()) :: map()
  def build_body(:embedding, model, input, opts) do
    build_embedding_body(model, input, opts)
  end

  def build_body(operation, model, input, opts) do
    build_chat_body(operation, model, input, opts)
  end

  defp build_chat_body(operation, model, input, opts) do
    ReqLLM.Provider.Defaults.default_build_body(operation, model, input, opts)
    |> Map.delete(:seed)
    |> maybe_put(:random_seed, provider_option(opts, :random_seed) || opts[:seed])
    |> maybe_put(:metadata, normalized_provider_map(opts, :metadata))
    |> maybe_put(:prediction, normalized_provider_map(opts, :prediction))
    |> maybe_put(:response_format, normalized_provider_map(opts, :response_format))
    |> maybe_put_skip(
      :parallel_tool_calls,
      provider_option(opts, :parallel_tool_calls),
      [true]
    )
    |> maybe_put(:prompt_mode, normalize_prompt_mode(provider_option(opts, :prompt_mode)))
    |> maybe_put(
      :reasoning_effort,
      normalize_reasoning_effort(opts[:reasoning_effort])
    )
    |> maybe_put_skip(:safe_prompt, provider_option(opts, :safe_prompt), [false])
  end

  defp build_embedding_body(model, input, opts) do
    model_name = model.provider_model_id || model.id

    %{
      model: model_name,
      input: input || opts[:text]
    }
    |> maybe_put(:encoding_format, provider_option(opts, :encoding_format))
    |> maybe_put(
      :output_dimension,
      provider_option(opts, :output_dimension) || provider_option(opts, :dimensions)
    )
    |> maybe_put(:output_dtype, provider_option(opts, :output_dtype))
    |> maybe_put(:metadata, normalized_provider_map(opts, :metadata))
  end

  defp provider_option(opts, key) do
    provider_opts = opts[:provider_options] || []

    cond do
      option_present?(opts, key) ->
        option_value(opts, key)

      option_present?(provider_opts, key) ->
        option_value(provider_opts, key)

      true ->
        nil
    end
  end

  defp normalized_provider_map(opts, key) do
    opts
    |> provider_option(key)
    |> normalize_nested_value()
  end

  defp normalize_prompt_mode(:reasoning), do: "reasoning"
  defp normalize_prompt_mode("reasoning"), do: "reasoning"
  defp normalize_prompt_mode(_), do: nil

  defp normalize_reasoning_effort(effort) when effort in [:none, :low, :medium, :high],
    do: Atom.to_string(effort)

  defp normalize_reasoning_effort(effort) when effort in ["none", "low", "medium", "high"],
    do: effort

  defp normalize_reasoning_effort(_), do: nil

  defp normalize_nested_value(value) when is_list(value) do
    if Keyword.keyword?(value) do
      Map.new(value, fn {key, nested} ->
        {normalize_nested_key(key), normalize_nested_value(nested)}
      end)
    else
      Enum.map(value, &normalize_nested_value/1)
    end
  end

  defp normalize_nested_value(value) when is_map(value) do
    Map.new(value, fn {key, nested} ->
      {normalize_nested_key(key), normalize_nested_value(nested)}
    end)
  end

  defp normalize_nested_value(value), do: value

  defp normalize_nested_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_nested_key(key), do: key

  defp option_present?(value, key) when is_list(value), do: Keyword.has_key?(value, key)

  defp option_present?(value, key) when is_map(value) do
    Map.has_key?(value, key) or Map.has_key?(value, Atom.to_string(key))
  end

  defp option_present?(_value, _key), do: false

  defp option_value(value, key) when is_list(value), do: Keyword.fetch!(value, key)

  defp option_value(value, key) when is_map(value) do
    cond do
      Map.has_key?(value, key) -> Map.fetch!(value, key)
      Map.has_key?(value, Atom.to_string(key)) -> Map.fetch!(value, Atom.to_string(key))
      true -> nil
    end
  end

  @doc false
  @spec resolved_uncataloged_model(String.t()) :: {:inline, map()}
  def resolved_uncataloged_model(model_id) do
    base_attrs = %{
      provider: :mistral,
      id: model_id,
      model: model_id,
      provider_model_id: model_id
    }

    if String.contains?(model_id, "embed") do
      {:inline, Map.put(base_attrs, :capabilities, %{embeddings: true})}
    else
      {:inline,
       Map.merge(base_attrs, %{
         capabilities: %{chat: true, tools: %{enabled: true}},
         extra: %{wire: %{protocol: "openai_chat"}}
       })}
    end
  end

  @doc false
  defdelegate prepare_planned_request(plan, prompt),
    to: ReqLLM.Provider.Defaults.RequestPreparation
end
