defmodule ReqLLM.OperationDefinition do
  @moduledoc false

  @categories ~w(text embedding image speech transcription rerank ocr video evaluate all)a

  @definitions [
    chat: %{
      category: :text,
      options: :generation,
      provider_options: :generation,
      dispatch: :provider_dispatch
    },
    object: %{
      category: :text,
      options: :generation,
      provider_options: :generation,
      dispatch: :provider_dispatch
    },
    embedding: %{
      category: :embedding,
      options: :embedding,
      provider_options: {:options, [:return_usage]},
      dispatch: :provider
    },
    image: %{
      category: :image,
      options: :image,
      provider_options: {:options, []},
      dispatch: :provider
    },
    speech: %{
      category: :speech,
      options: :speech,
      provider_options: :generation,
      dispatch: :provider
    },
    transcription: %{
      category: :transcription,
      options: :transcription,
      provider_options: :generation,
      dispatch: :provider_dispatch
    },
    rerank: %{
      category: :rerank,
      options: :rerank,
      provider_options: {:options, []},
      dispatch: :provider_dispatch
    },
    ocr: %{category: :ocr, options: :ocr, provider_options: :generation, dispatch: :provider},
    video: %{
      category: :video,
      options: :video,
      provider_options: {:options, []},
      dispatch: :provider
    },
    video_query: %{
      category: :video,
      options: nil,
      provider_options: :generation,
      dispatch: :provider
    },
    video_upload: %{
      category: :video,
      options: nil,
      provider_options: :generation,
      dispatch: :provider
    },
    video_retrieve: %{
      category: :video,
      options: nil,
      provider_options: :generation,
      dispatch: :provider
    },
    compact: %{
      category: :text,
      options: :compact,
      provider_options: :generation,
      dispatch: :provider
    },
    evaluate: %{
      category: :evaluate,
      options: :evaluate,
      provider_options: :generation,
      dispatch: :provider_dispatch
    }
  ]

  for {operation, %{category: category}} <- @definitions, category not in @categories do
    raise ArgumentError,
          "operation #{inspect(operation)} maps to unknown category #{inspect(category)}"
  end

  @doc """
  Model categories used by catalog classification, compatibility coverage and
  scenario routing, in their reporting order. These are not execution atoms:
  `:text` covers `:chat`, `:object` and `:compact`, `:video` covers video
  submission, polling, upload and retrieval, and `:all` has no execution atom.
  """
  @spec categories() :: [atom()]
  def categories, do: @categories

  @doc """
  Execution operation atoms that callers pass to provider callbacks and
  request plans. Stream plans also accept atoms outside this list.
  """
  @spec operations() :: [atom()]
  def operations, do: Keyword.keys(@definitions)

  @doc """
  Returns the model category for an execution operation.
  """
  @spec category(atom()) :: atom()
  def category(operation), do: Keyword.fetch!(@definitions, operation).category

  @doc """
  Execution operations whose tuple model defaults are validated against the
  operation's option schema. The video polling, upload and retrieval atoms
  have no option schema.
  """
  @spec tuple_option_operations() :: [atom()]
  def tuple_option_operations do
    for {operation, %{options: options}} <- @definitions, options, do: operation
  end

  @doc """
  Returns the option schema family of an execution operation, resolved by
  `ReqLLM.OperationDefinition.Schemas.fetch/1`.
  """
  @spec options(atom()) :: atom() | nil
  def options(operation), do: Keyword.fetch!(@definitions, operation).options

  @doc """
  Returns the base schema for provider option processing: the generation
  schema family, or the operation's own option schema family with the keys
  the provider layer drops. Atoms outside the execution operations use the
  generation schema.
  """
  @spec provider_options(atom()) :: :generation | {atom(), [atom()]}
  def provider_options(operation) do
    case Keyword.fetch(@definitions, operation) do
      {:ok, %{provider_options: {:options, dropped}, options: options}} -> {options, dropped}
      {:ok, %{provider_options: :generation}} -> :generation
      :error -> :generation
    end
  end

  @doc """
  Execution operations that resolve through `ReqLLM.ProviderDispatch`, which
  adds the catalog gateway fallback and evaluation's adapter resolution.
  Every other atom uses the provider registry lookup.
  """
  @spec provider_dispatch_operations() :: [atom()]
  def provider_dispatch_operations do
    for {operation, %{dispatch: :provider_dispatch}} <- @definitions, do: operation
  end
end
