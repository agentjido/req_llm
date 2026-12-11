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
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.ModelOperation
  alias ReqLLM.Operation
  alias ReqLLM.Provider.Options
  alias ReqLLM.Runtime

  @embeddable_part_types [:text, :image, :image_url, :video_url, :file]

  @typedoc "One part of an embedding input."
  @type input_part :: String.t() | ContentPart.t()

  @typedoc "One embedding input: a single part, or several parts embedded as one vector."
  @type input :: input_part() | [input_part()]

  @base_schema NimbleOptions.new!(
                 [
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
                   ]
                 ] ++
                   Options.common_operation_options(
                     exclude: [:receive_timeout, :max_retries, :on_unsupported]
                   ) ++
                   [
                     return_usage: [
                       type: :boolean,
                       default: false,
                       doc:
                         "When true, returns %{embedding: vectors, usage: usage_map} instead of just vectors"
                     ]
                   ]
               )

  @doc """
  Returns the list of supported embedding model specifications.

  ## Examples

      ReqLLM.Embedding.supported_models()
      #=> ["openai:text-embedding-3-small", "openai:text-embedding-3-large", "openai:text-embedding-ada-002", "google:gemini-embedding-001"]

  """
  @spec supported_models() :: [String.t()]
  def supported_models, do: ModelOperation.supported_models(:embedding)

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
  def validate_model(model_spec), do: ModelOperation.validate_model(model_spec, :embedding)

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
    do_embed(model_spec, text, opts, :single)
  end

  def embed(model_spec, texts, opts) when is_list(texts) do
    do_embed(model_spec, texts, opts, :batch)
  end

  defp do_embed(model_spec, input, opts, mode) do
    opts = ReqLLM.ModelInput.merge_tuple_defaults(model_spec, :embedding, opts)
    {return_usage, request_opts} = Keyword.pop(opts, :return_usage, false)
    deadline = ReqLLM.TimeoutBudget.deadline(request_opts)

    with {:ok, planning_input, provider_module} <-
           Operation.resolve(:embedding, model_spec, input, request_opts,
             validate_model: :embedding
           ),
         :ok <- validate_input(input),
         :ok <- validate_input_support(provider_module, planning_input.model, input),
         {:ok, request} <- Operation.prepare_plan(planning_input, provider_module) do
      policy =
        Operation.result_policy(
          on_success: &handle_embedding_success(&1, request, mode, return_usage)
        )

      Runtime.execute_prepared(request, deadline, policy)
    end
  end

  defp handle_embedding_success(response, request, mode, return_usage) do
    with {:ok, result} <- extract_embeddings(response.body, mode),
         :ok <- validate_dimensions(result, requested_dimensions(request), mode) do
      if return_usage do
        {:ok, %{embedding: result, usage: extract_usage(response)}}
      else
        {:ok, result}
      end
    end
  end

  defp extract_embeddings(body, :single), do: extract_single_embedding(body)
  defp extract_embeddings(body, :batch), do: extract_multiple_embeddings(body)

  defp validate_dimensions(embedding, expected, :single),
    do: validate_single_embedding_dimensions(embedding, expected)

  defp validate_dimensions(embeddings, expected, :batch),
    do: validate_multiple_embedding_dimensions(embeddings, expected)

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

  defp requested_dimensions(%Request{} = request) do
    private_opts = Request.get_private(request, :options) || []

    provider_opts =
      opt_value(request.options, :provider_options) ||
        opt_value(private_opts, :provider_options)

    opt_value(provider_opts, :dimensions) ||
      opt_value(request.options, :dimensions) ||
      opt_value(private_opts, :dimensions)
  end

  defp opt_value(opts, key) when is_map(opts), do: Map.get(opts, key)

  defp opt_value(opts, key) when is_list(opts) do
    if Keyword.keyword?(opts), do: Keyword.get(opts, key)
  end

  defp opt_value(_opts, _key), do: nil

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

  defp extract_usage(%HTTPResponse{private: private}) do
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
