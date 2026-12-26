defmodule ReqLLM.Evaluation do
  @moduledoc """
  Evaluates one text, JSON-compatible, or context state against named questions.

  This is a model call, not a test run. Providers handle their own request and
  answer formats. An evaluation model does not need to support chat generation.
  """

  alias ReqLLM.Evaluation.AnswerValidation
  alias ReqLLM.Provider.Adapter
  alias ReqLLM.RequestPlan
  alias ReqLLM.Response
  alias ReqLLM.Runtime

  @type state :: String.t() | map() | list() | ReqLLM.Context.t()

  @keyword_options Zoi.array(Zoi.tuple({Zoi.atom(), Zoi.any()}))

  @options_schema Zoi.keyword(
                    [
                      api_key: Zoi.string(),
                      base_url: Zoi.string(),
                      evaluate_path: Zoi.string(),
                      receive_timeout: Zoi.integer() |> Zoi.positive(),
                      total_timeout:
                        Zoi.union([Zoi.integer() |> Zoi.positive(), Zoi.literal(:infinity)]),
                      max_retries: Zoi.integer() |> Zoi.min(0),
                      answer_validation: Zoi.enum([:strict]),
                      provider_options:
                        Zoi.union([Zoi.map(Zoi.any(), Zoi.any()), @keyword_options]),
                      req_http_options: @keyword_options,
                      fixture: Zoi.union([Zoi.string(), Zoi.tuple({Zoi.atom(), Zoi.string()})]),
                      telemetry: Zoi.union([Zoi.map(Zoi.any(), Zoi.any()), @keyword_options])
                    ],
                    unrecognized_keys: :error
                  )

  @doc """
  Evaluates one state against a map of named questions.

      questions = %{
        department: %{
          type: :choice,
          instructions: "Which team should handle this?",
          criteria: %{billing: "Billing and refunds", support: "Other requests"}
        },
        urgent: %{type: :boolean, instructions: "Is this urgent?"}
      }

      {:ok, result} = ReqLLM.evaluate("typesafe:jev-latest", "Please refund me", questions)
      result.object["department"]["choice"]
      result.object["urgent"]["probability"]

  Choice and score answers may include probabilities and confidence. Providers
  may support more question types. OpenRouter evaluations accept routing preferences
  such as `provider_options: [openrouter_provider: %{zdr: true}]`. Eligible OpenAI
  models use the Decisions API. They support boolean, choice, and score questions;
  `provider_options: [openai: [safety_identifier: "tenant-123"]]` adds the optional
  safety identifier. OpenAI refusals stay in the result as `%{"type" => "refusal"}`.
  The OpenAI Decisions protocol also accepts a `ReqLLM.Context` state of system, user, and
  assistant text, with images in user messages:

      context =
        ReqLLM.Context.new([
          ReqLLM.Context.user([
            ReqLLM.Message.ContentPart.text("Inspect the product in this photo."),
            ReqLLM.Message.ContentPart.image(png_bytes, "image/png")
          ])
        ])

      ReqLLM.evaluate("openai:gpt-6-luna", context, questions)

  Google Gemini Decisions supports boolean, choice, and score questions, plus a
  single user message containing text, images, audio, video, or PDF files in a
  `ReqLLM.Context`. It does not accept conversation history or tool messages.
  Plain map and list states are serialized as JSON text. Gemini Decisions runs
  on the Gemini API (`google:`) and on Vertex AI (`google_vertex:`), whose
  `region` must be `global`, `us` or `eu`.

  TypeSafe accepts a `ReqLLM.Context` state too, with PNG and JPEG images in user
  messages; it sends them as request assets and turns on TypeSafe's image input.
  Other providers accept only text or JSON state. Azure Microsoft Decision
  models use a Foundry resource root as `base_url` and
  `provider_options: [azure: [deployment: "my-decision-deployment"]]` to select
  the deployment. They support boolean, choice, and score questions.
  The response stores named answers in `object` with string keys.
  `provider_meta.raw_response` keeps the original provider data.

  Pass `answer_validation: :strict` on TypeSafe System One or OpenRouter
  Decisions to validate known answers against the submitted questions.
  """
  @spec evaluate(ReqLLM.model_input(), state(), map(), keyword()) ::
          {:ok, Response.t()} | {:error, term()}
  def evaluate(model_spec, state, questions, opts \\ [])

  def evaluate(model_spec, state, questions, opts) when is_list(opts) do
    opts = ReqLLM.ModelInput.merge_tuple_defaults(model_spec, :evaluate, opts)

    with :ok <- validate_state(state),
         :ok <- validate_questions(questions),
         :ok <- validate_json(json_input(state, questions)),
         {:ok, opts} <- validate_options(opts),
         {:ok, model} <- resolve_model(model_spec),
         :ok <- AnswerValidation.validate_protocol(model, opts[:answer_validation]),
         {:ok, provider} <- Adapter.resolve(model, :evaluate, opts),
         :ok <- validate_state_support(model, state),
         {:ok, plan} <- RequestPlan.buffered(model, :evaluate, provider, opts),
         {:ok, request} <- Runtime.prepare(plan, %{state: state, questions: questions}) do
      request
      |> AnswerValidation.attach(plan.options[:answer_validation], questions)
      |> Runtime.execute_prepared(ReqLLM.TimeoutBudget.deadline(plan.options), &result/1)
    end
  end

  def evaluate(_model_spec, _state, _questions, opts) do
    {:error, invalid_parameter("opts must be a keyword list, got: #{inspect(opts)}")}
  end

  @doc """
  Lists model specs that `evaluate/4` can call with an installed adapter.

  Models need an explicitly supported evaluation execution contract and either
  a registered provider declaring compatible decision protocols or executable
  catalog gateway metadata. Discovery does not require credentials.
  """
  @spec models() :: [String.t()]
  def models do
    catalog_specs =
      LLMDB.candidates(require: [evaluate: true])
      |> Enum.filter(fn spec ->
        case LLMDB.Spec.resolve(spec) do
          {:ok, {_provider, _id, model}} -> callable?(model)
          _ -> false
        end
      end)
      |> Enum.map(fn {provider, id} -> "#{provider}:#{id}" end)

    catalog_specs
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Same as `evaluate/4`, but raises on error.
  """
  @spec evaluate!(ReqLLM.model_input(), state(), map(), keyword()) ::
          Response.t() | no_return()
  def evaluate!(model_spec, state, questions, opts \\ []) do
    case evaluate(model_spec, state, questions, opts) do
      {:ok, response} -> response
      {:error, error} -> ReqLLM.Error.raise!(error)
    end
  end

  @doc false
  @spec schema() :: Zoi.schema()
  def schema, do: @options_schema

  defp resolve_model(model_spec) when is_binary(model_spec) do
    case LLMDB.Spec.resolve(model_spec) do
      {:ok, {_provider, _id, model}} ->
        ReqLLM.model(model)

      _ ->
        case LLMDB.Spec.parse_spec(model_spec) do
          {:ok, {provider, id}} -> unavailable_model(provider, id)
          _ -> {:error, unknown_model(model_spec)}
        end
    end
  end

  defp resolve_model({provider, id, _opts}) when is_atom(provider) and is_binary(id) do
    resolve_model({provider, id})
  end

  defp resolve_model({provider, id} = spec) when is_atom(provider) and is_binary(id) do
    case LLMDB.Spec.resolve(spec) do
      {:ok, {_provider, _id, model}} -> ReqLLM.model(model)
      _ -> unavailable_model(provider, id)
    end
  end

  defp resolve_model(model_spec) do
    with {:ok, model} <- ReqLLM.model(model_spec) do
      case LLMDB.Spec.resolve({model.provider, model.id}) do
        {:ok, {_provider, _id, catalog_model}} ->
          ReqLLM.model(catalog_model)

        _ ->
          case base_catalog_model(model.provider, model.id) do
            {:ok, catalog_model} ->
              {:error, unavailable_catalog_error(catalog_model)}

            :error ->
              if explicit_inline_evaluation?(model_spec) do
                {:ok, model}
              else
                {:error, unknown_model("#{model.provider}:#{model.id}")}
              end
          end
      end
    end
  end

  defp unavailable_model(provider, id) do
    case base_catalog_model(provider, id) do
      {:ok, model} ->
        {:error, unavailable_catalog_error(model)}

      :error ->
        {:error, unknown_model("#{provider}:#{id}")}
    end
  end

  defp base_catalog_model(provider, id) do
    LLMDB.Catalog.ensure_loaded!()

    case LLMDB.Catalog.snapshot() do
      %{base_models: models} when is_list(models) ->
        case Enum.find(models, &(&1.provider == provider and &1.id == id)) do
          nil -> :error
          model -> {:ok, model}
        end

      _ ->
        :error
    end
  end

  defp unavailable_catalog_error(model) do
    if model.catalog_only == true and not callable?(model) do
      invalid_parameter(
        "Catalog-only evaluation model #{LLMDB.Model.spec(model)} has no ReqLLM evaluation adapter"
      )
    else
      case validate_support(model) do
        :ok ->
          invalid_parameter(
            "Evaluation model #{LLMDB.Model.spec(model)} is unavailable under the current catalog filter"
          )

        {:error, error} ->
          error
      end
    end
  end

  defp explicit_inline_evaluation?(spec) when is_map(spec) do
    capabilities = field(spec, :capabilities)
    execution = field(field(spec, :execution), :evaluate)

    field(capabilities, :evaluate) == true and
      field(execution, :supported) == true and
      is_binary(field(execution, :family)) and
      is_binary(field(execution, :wire_protocol)) and
      is_binary(field(execution, :path)) and
      is_binary(field(execution, :provider_model_id))
  end

  defp explicit_inline_evaluation?(_), do: false

  defp field(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, to_string(key))
  defp field(_, _), do: nil

  defp validate_support(model) do
    case Adapter.resolve(model, :evaluate) do
      {:ok, _provider} -> :ok
      {:error, _} = error -> error
    end
  end

  defp callable?(model) do
    match?({:ok, _provider}, Adapter.resolve(model, :evaluate))
  end

  defp unknown_model(spec) do
    invalid_parameter(
      "Unknown evaluation model spec #{inspect(spec)}. Use a catalog spec from ReqLLM.evaluation_models/0 or a full inline model spec with evaluation capability and execution metadata"
    )
  end

  defp validate_state(%ReqLLM.Context{messages: messages}) when is_list(messages) do
    parts = for %{content: content} when is_list(content) <- messages, part <- content, do: part

    if Enum.all?(parts, &encodable_part?/1),
      do: :ok,
      else:
        {:error,
         invalid_parameter("context text, URLs, file IDs, and media types must be valid UTF-8")}
  end

  defp validate_state(state) when is_binary(state) or is_map(state) or is_list(state), do: :ok

  defp validate_state(_),
    do: {:error, invalid_parameter("state must be text, JSON data, or a ReqLLM.Context")}

  defp encodable_part?(%ReqLLM.Message.ContentPart{} = part) do
    [part.text, part.url, part.file_id, part.media_type]
    |> Enum.filter(&is_binary/1)
    |> Enum.all?(&String.valid?/1)
  end

  defp encodable_part?(_part), do: true

  defp json_input(%ReqLLM.Context{}, questions), do: %{questions: questions}
  defp json_input(state, questions), do: %{state: state, questions: questions}

  defp validate_state_support(model, %ReqLLM.Context{}) do
    if ReqLLM.Evaluation.Execution.context_supported?(model) do
      :ok
    else
      {:error,
       invalid_parameter(
         "#{LLMDB.Model.spec(model)} accepts text or JSON state; ReqLLM.Context state requires OpenAI Decisions, Google Gemini Decisions, or TypeSafe"
       )}
    end
  end

  defp validate_state_support(_model, _state), do: :ok

  defp validate_questions(questions) when is_map(questions) and map_size(questions) > 0 do
    cond do
      not Enum.all?(questions, &valid_question_entry?/1) ->
        {:error, invalid_parameter("questions must map names to question maps")}

      MapSet.size(MapSet.new(Map.keys(questions), &to_string/1)) != map_size(questions) ->
        {:error, invalid_parameter("question name collision after string normalization")}

      true ->
        :ok
    end
  end

  defp validate_questions(_),
    do: {:error, invalid_parameter("questions must be a non-empty map")}

  defp valid_question_entry?({id, question}),
    do: (is_atom(id) or is_binary(id)) and is_map(question)

  defp validate_json(value) do
    case Jason.encode(value) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, invalid_parameter("state and questions must be JSON data")}
    end
  end

  defp validate_options(opts) do
    cond do
      not Keyword.keyword?(opts) ->
        {:error, invalid_parameter("opts must be a keyword list")}

      length(opts) != length(Enum.uniq_by(opts, &elem(&1, 0))) ->
        {:error, invalid_parameter("opts must not contain duplicate keys")}

      true ->
        case Zoi.parse(@options_schema, opts) do
          {:ok, valid_opts} -> {:ok, valid_opts}
          {:error, errors} -> {:error, invalid_parameter(format_zoi_errors(errors))}
        end
    end
  end

  defp format_zoi_errors(errors) do
    Enum.map_join(errors, ", ", fn %Zoi.Error{path: path, message: message} ->
      case path do
        [] -> message
        _ -> "#{Enum.map_join(path, ".", &to_string/1)}: #{message}"
      end
    end)
  end

  defp result(%Req.Response{status: status, body: %Response{} = body})
       when status in 200..299,
       do: {:ok, body}

  defp result(%Req.Response{status: status, body: body}) do
    {:error,
     ReqLLM.Error.API.Request.exception(
       reason: "Evaluation request failed",
       status: status,
       response_body: body
     )}
  end

  defp invalid_parameter(message),
    do: ReqLLM.Error.Invalid.Parameter.exception(parameter: message)
end
