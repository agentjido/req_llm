defmodule ReqLLM.Embedding do
  @moduledoc """
  Embedding functionality for ReqLLM.

  This module provides embedding generation capabilities with support for:
  - Single text embedding generation
  - Batch text embedding generation
  - Multimodal inputs (images, audio, video, documents) on models whose
    provider supports them
  - Model validation for embedding support

  ## Multimodal Inputs

  Models for which the provider's `c:ReqLLM.Provider.multimodal_embedding?/1`
  returns true also accept `ReqLLM.Message.ContentPart` inputs of type
  `:text`, `:image`, `:image_url`, `:video_url` and `:file`, and inputs made
  of several parts; other models take plain strings only. A top-level list is
  always a batch, with one embedding per item; an item that is itself a list
  of strings and content parts is a single input made of several parts,
  embedded as one vector:

      alias ReqLLM.Message.ContentPart

      {:ok, vector} =
        ReqLLM.embed("google_vertex:gemini-embedding-2", ContentPart.image(png, "image/png"))

      {:ok, [photo, titled_report]} =
        ReqLLM.embed("google_vertex:gemini-embedding-2", [
          ContentPart.image_url("gs://bucket/photo.jpg"),
          ["Quarterly report", ContentPart.file(pdf, "report.pdf", "application/pdf")]
        ])

  ## Usage Tracking

  By default, `embed/3` returns only the embedding vectors. To also retrieve
  token usage data, pass `return_usage: true`:

      {:ok, %{embedding: vectors, usage: usage}} =
        ReqLLM.embed("openai:text-embedding-3-small", "Hello", return_usage: true)

  Usage maps include canonical token fields and, when model pricing is
  available, flat cost fields such as `total_cost`.
  """

  alias LLMDB.Model
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.RequestPlan
  alias ReqLLM.Runtime

  @embeddable_part_types [:text, :image, :image_url, :video_url, :file]

  @typedoc "One part of an embedding input."
  @type input_part :: String.t() | ContentPart.t()

  @typedoc "One embedding input: a single part, or several parts embedded as one vector."
  @type input :: input_part() | [input_part()]

  defp get_embedding_models do
    ReqLLM.Providers.list()
    |> Enum.flat_map(fn provider ->
      LLMDB.models(provider)
      |> Enum.filter(fn model ->
        model.capabilities && model.capabilities.embeddings
      end)
      |> Enum.map(fn model ->
        LLMDB.Model.spec(model)
      end)
    end)
  end

  @base_schema NimbleOptions.new!(
                 dimensions: [
                   type: :pos_integer,
                   doc: "Number of dimensions for the embedding vector"
                 ],
                 encoding_format: [
                   type: {:in, ["float", "base64"]},
                   doc: "Format for encoding the embedding vector",
                   default: "float"
                 ],
                 user: [
                   type: :string,
                   doc: "User identifier for tracking and abuse detection"
                 ],
                 provider_options: [
                   type: {:or, [:map, {:list, :any}]},
                   doc: "Provider-specific options (keyword list or map)",
                   default: []
                 ],
                 req_http_options: [
                   type: {:or, [:map, {:list, :any}]},
                   doc: "Req-specific options (keyword list or map)",
                   default: []
                 ],
                 telemetry: [
                   type: {:or, [:map, {:list, :any}]},
                   doc: "ReqLLM telemetry options (for example, [payloads: :raw])",
                   default: []
                 ],
                 total_timeout: [
                   type: {:or, [:pos_integer, {:in, [:infinity]}]},
                   doc: "Optional total model-call timeout in milliseconds, including retries"
                 ],
                 fixture: [
                   type: {:or, [:string, {:tuple, [:atom, :string]}]},
                   doc: "HTTP fixture for testing (provider inferred from model if string)"
                 ],
                 return_usage: [
                   type: :boolean,
                   default: false,
                   doc:
                     "When true, returns %{embedding: vectors, usage: usage_map} instead of just vectors"
                 ]
               )

  @doc """
  Returns the list of supported embedding model specifications.

  ## Examples

      ReqLLM.Embedding.supported_models()
      #=> ["openai:text-embedding-3-small", "openai:text-embedding-3-large", "openai:text-embedding-ada-002", "google:gemini-embedding-001"]

  """
  @spec supported_models() :: [String.t()]
  def supported_models, do: get_embedding_models()

  @doc """
  Validates that a model supports embedding operations.

  ## Parameters

    * `model_spec` - Model specification in various formats

  ## Examples

      ReqLLM.Embedding.validate_model("openai:text-embedding-3-small")
      #=> {:ok, %LLMDB.Model{provider: :openai, model: "text-embedding-3-small"}}

      ReqLLM.Embedding.validate_model("anthropic:claude-3-sonnet")
      #=> {:error, :embedding_not_supported}

  """
  @spec validate_model(ReqLLM.model_input()) ::
          {:ok, Model.t()} | {:error, term()}
  def validate_model(model_spec) do
    with {:ok, model} <- ReqLLM.model(model_spec) do
      validate_resolved_model(model)
    end
  end

  defp resolve_planning_input(model_spec, input, opts) do
    with {:ok, planning_input} <-
           RequestPlan.Input.resolve(model_spec, :embedding, input, opts),
         {:ok, _model} <- validate_resolved_model(planning_input.model) do
      {:ok, planning_input}
    end
  end

  defp validate_resolved_model(model) do
    with {:ok, _provider_module} <- ReqLLM.provider(model.provider) do
      model_string = LLMDB.Model.spec(model)

      if embedding_capable_model?(model) do
        {:ok, model}
      else
        {:error,
         ReqLLM.Error.Invalid.Parameter.exception(
           parameter: "model: #{model_string} does not support embedding operations"
         )}
      end
    end
  end

  # Fallback detection for embedding models when LLMDB capabilities metadata is missing/null.
  defp embedding_model_id?(model_id) when is_binary(model_id) do
    String.contains?(model_id, "embedding")
  end

  defp embedding_capable_model?(%Model{} = model) do
    model_string = LLMDB.Model.spec(model)
    capabilities = model.capabilities || %{}

    model_string in get_embedding_models() or
      embeddings_enabled?(capabilities) or
      embedding_model_id?(model.provider_model_id || model.id)
  end

  defp embeddings_enabled?(capabilities) when is_map(capabilities) do
    case capabilities[:embeddings] do
      true -> true
      %{enabled: true} -> true
      _ -> false
    end
  end

  defp embeddings_enabled?(_), do: false

  @doc """
  Returns the base embedding options schema.

  This schema contains embedding-specific options that are vendor-neutral.
  """
  @spec schema :: NimbleOptions.t()
  def schema, do: @base_schema

  @doc """
  Generates embeddings for single or multiple inputs.

  Accepts either a single input or a list of inputs, automatically handling
  both cases using pattern matching. An input is a string, or, on providers
  that support multimodal embeddings, a `ReqLLM.Message.ContentPart` or a list
  of strings and content parts embedded as one vector (see "Multimodal Inputs"
  in the module documentation).

  ## Parameters

    * `model_spec` - Model specification in various formats
    * `input` - A single input, or a list of inputs to embed one by one
    * `opts` - Additional options (keyword list)

  ## Options

    * `:dimensions` - Number of dimensions for embeddings
    * `:encoding_format` - Format for encoding ("float" or "base64")
    * `:user` - User identifier for tracking
    * `:provider_options` - Provider-specific options
    * `:return_usage` - When `true`, returns `%{embedding: vectors, usage: map}` (default: `false`)
    * `:total_timeout` - Optional whole-call deadline in milliseconds, including retries

  ## Examples

      # Single text input
      {:ok, embedding} = ReqLLM.Embedding.embed("openai:text-embedding-3-small", "Hello world")
      #=> {:ok, [0.1, -0.2, 0.3, ...]}

      # Multiple text inputs
      {:ok, embeddings} = ReqLLM.Embedding.embed(
        "openai:text-embedding-3-small",
        ["Hello", "World"]
      )
      #=> {:ok, [[0.1, -0.2, ...], [0.3, 0.4, ...]]}

      # With usage data
      {:ok, %{embedding: vectors, usage: usage}} = ReqLLM.Embedding.embed(
        "openai:text-embedding-3-small",
        "Hello world",
        return_usage: true
      )
      Map.has_key?(usage, :total_cost)
      #=> true

  """
  @spec embed(
          ReqLLM.model_input(),
          input_part() | [input()],
          keyword()
        ) :: {:ok, [float()] | [[float()]] | map()} | {:error, term()}
  def embed(model_spec, input, opts \\ [])

  def embed(model_spec, text, opts) when is_binary(text) or is_struct(text, ContentPart) do
    opts = ReqLLM.ModelInput.merge_tuple_defaults(model_spec, :embedding, opts)
    {return_usage, request_opts} = Keyword.pop(opts, :return_usage, false)
    deadline = ReqLLM.TimeoutBudget.deadline(request_opts)

    with {:ok, planning_input} <- resolve_planning_input(model_spec, text, request_opts),
         model = planning_input.model,
         :ok <- validate_input(text),
         {:ok, provider_module} <- Adapter.resolve(model, :embedding),
         :ok <- validate_input_support(provider_module, model, text),
         {:ok, provider_opts} <-
           ReqLLM.Provider.Options.normalize_namespaced_provider_options(
             provider_module,
             :embedding,
             model,
             request_opts
           ),
         {:ok, plan} <-
           RequestPlan.from_input(
             %{planning_input | options: provider_opts},
             provider_module,
             :req
           ),
         {:ok, request} <- Runtime.prepare(plan, text) do
      Runtime.execute_prepared(request, deadline, fn
        %Req.Response{status: status} = response when status in 200..299 ->
          with {:ok, embedding} <- extract_single_embedding(response.body),
               :ok <-
                 validate_single_embedding_dimensions(embedding, requested_dimensions(request)) do
            if return_usage do
              {:ok, %{embedding: embedding, usage: extract_usage(response)}}
            else
              {:ok, embedding}
            end
          end

        %Req.Response{} = response ->
          http_error(response)
      end)
    end
  end

  def embed(model_spec, texts, opts) when is_list(texts) do
    opts = ReqLLM.ModelInput.merge_tuple_defaults(model_spec, :embedding, opts)
    {return_usage, request_opts} = Keyword.pop(opts, :return_usage, false)
    deadline = ReqLLM.TimeoutBudget.deadline(request_opts)

    with {:ok, planning_input} <- resolve_planning_input(model_spec, texts, request_opts),
         model = planning_input.model,
         :ok <- validate_input(texts),
         {:ok, provider_module} <- Adapter.resolve(model, :embedding),
         :ok <- validate_input_support(provider_module, model, texts),
         {:ok, provider_opts} <-
           ReqLLM.Provider.Options.normalize_namespaced_provider_options(
             provider_module,
             :embedding,
             model,
             request_opts
           ),
         {:ok, plan} <-
           RequestPlan.from_input(
             %{planning_input | options: provider_opts},
             provider_module,
             :req
           ),
         {:ok, request} <- Runtime.prepare(plan, texts) do
      Runtime.execute_prepared(request, deadline, fn
        %Req.Response{status: status} = response when status in 200..299 ->
          with {:ok, embeddings} <- extract_multiple_embeddings(response.body),
               :ok <-
                 validate_multiple_embedding_dimensions(embeddings, requested_dimensions(request)) do
            if return_usage do
              {:ok, %{embedding: embeddings, usage: extract_usage(response)}}
            else
              {:ok, embeddings}
            end
          end

        %Req.Response{} = response ->
          http_error(response)
      end)
    end
  end

  defp http_error(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "HTTP #{status}: Request failed",
       status: status,
       response_body: body
     )}
  end

  defp validate_input("") do
    {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: "text: cannot be empty")}
  end

  defp validate_input(text) when is_binary(text) do
    :ok
  end

  defp validate_input(%ContentPart{} = part), do: validate_input_part(part)

  defp validate_input([]) do
    {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: "texts: cannot be empty")}
  end

  defp validate_input(texts) when is_list(texts) do
    if multimodal_input?(texts), do: validate_all(texts, &validate_input_item/1), else: :ok
  end

  defp validate_input_item(text) when is_binary(text), do: :ok
  defp validate_input_item(%ContentPart{} = part), do: validate_input_part(part)

  defp validate_input_item([]),
    do: invalid_input("inputs: an input made of parts needs at least one part")

  defp validate_input_item(parts) when is_list(parts),
    do: validate_all(parts, &validate_input_part/1)

  defp validate_input_item(other) do
    invalid_input(
      "inputs: expected a string, a ContentPart or a list of them, got: #{inspect(other, limit: 5)}"
    )
  end

  defp validate_input_part(text) when is_binary(text), do: :ok

  defp validate_input_part(%ContentPart{type: type}) when type in @embeddable_part_types,
    do: :ok

  defp validate_input_part(%ContentPart{type: type}),
    do: invalid_input("inputs: a #{inspect(type)} content part cannot be embedded")

  defp validate_input_part(other) do
    invalid_input("inputs: expected a string or a ContentPart, got: #{inspect(other, limit: 5)}")
  end

  defp validate_all(items, validate) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case validate.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp invalid_input(message) do
    {:error, ReqLLM.Error.Invalid.Parameter.exception(parameter: message)}
  end

  # Content parts, and lists of strings and content parts nested in a batch
  # (inputs made of several parts), need a model whose provider reports
  # multimodal embeddings. Other nested lists, such as OpenAI's token IDs, go
  # to the provider as before.
  defp multimodal_input?(%ContentPart{}), do: true

  defp multimodal_input?(input) when is_list(input),
    do: Enum.any?(input, &(is_struct(&1, ContentPart) or multi_part_input?(&1)))

  defp multimodal_input?(_input), do: false

  defp multi_part_input?([]), do: true

  defp multi_part_input?(parts) when is_list(parts),
    do: Enum.any?(parts, &(is_binary(&1) or is_struct(&1, ContentPart)))

  defp multi_part_input?(_item), do: false

  defp validate_input_support(provider_module, model, input) do
    if multimodal_input?(input) and not multimodal_embedding?(provider_module, model) do
      invalid_input(
        "model: #{LLMDB.Model.spec(model)} does not support ContentPart embedding inputs or inputs made of several parts"
      )
    else
      :ok
    end
  end

  defp multimodal_embedding?(provider_module, model) do
    function_exported?(provider_module, :multimodal_embedding?, 1) and
      provider_module.multimodal_embedding?(model)
  end

  defp extract_single_embedding(%{"data" => [%{"embedding" => embedding}]}) do
    {:ok, embedding}
  end

  defp extract_single_embedding(response) do
    {:error,
     ReqLLM.Error.API.Response.exception(
       reason: "Invalid embedding response format",
       response_body: response
     )}
  end

  defp extract_multiple_embeddings(%{"data" => data}) when is_list(data) do
    embeddings =
      data
      |> Enum.sort_by(& &1["index"])
      |> Enum.map(& &1["embedding"])

    {:ok, embeddings}
  end

  defp extract_multiple_embeddings(response) do
    {:error,
     ReqLLM.Error.API.Response.exception(
       reason: "Invalid embedding response format",
       response_body: response
     )}
  end

  defp requested_dimensions(%Req.Request{} = request) do
    provider_opts = request.options[:provider_options] || []
    provider_opts[:dimensions] || request.options[:dimensions]
  end

  defp validate_single_embedding_dimensions(_embedding, nil), do: :ok

  defp validate_single_embedding_dimensions(embedding, expected) when is_list(embedding) do
    validate_embedding_dimensions(length(embedding), expected)
  end

  defp validate_single_embedding_dimensions(_embedding, _expected), do: :ok

  defp validate_multiple_embedding_dimensions(_embeddings, nil), do: :ok

  defp validate_multiple_embedding_dimensions(embeddings, expected) do
    embeddings
    |> Enum.find_value(fn embedding ->
      if is_list(embedding) and length(embedding) != expected, do: length(embedding)
    end)
    |> case do
      nil -> :ok
      actual -> validate_embedding_dimensions(actual, expected)
    end
  end

  defp validate_embedding_dimensions(expected, expected), do: :ok

  defp validate_embedding_dimensions(actual, expected) do
    {:error,
     ReqLLM.Error.API.Response.exception(
       reason: "Embedding dimension mismatch: expected #{expected}, got #{actual}",
       response_body: %{actual_dimensions: actual, expected_dimensions: expected}
     )}
  end

  defp extract_usage(%Req.Response{private: private}) do
    case get_in(private, [:req_llm, :usage]) do
      %{tokens: tokens} = usage_meta when is_map(tokens) ->
        usage_meta
        |> Map.take([:input_cost, :output_cost, :reasoning_cost, :total_cost])
        |> Enum.reduce(tokens, fn
          {_key, nil}, acc -> acc
          {key, value}, acc -> Map.put(acc, key, value)
        end)

      usage when is_map(usage) ->
        usage

      _ ->
        nil
    end
  end
end
