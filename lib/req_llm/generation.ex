defmodule ReqLLM.Generation do
  @moduledoc """
  Text generation functionality for ReqLLM.

  This module provides the core text generation capabilities including:
  - Text generation with full response metadata
  - Text streaming with metadata
  - Usage and cost extraction utilities

  All functions follow Vercel AI SDK patterns and return structured responses
  with proper error handling.
  """

  alias ReqLLM.Context
  alias ReqLLM.HTTP.Request
  alias ReqLLM.Operation
  alias ReqLLM.RequestPlan
  alias ReqLLM.Response
  alias ReqLLM.Runtime

  @doc """
  Returns the base generation options schema.

  This schema delegates to ReqLLM.Provider.Options.generation_schema/0 which is
  the canonical runtime options schema. Provider-specific options should be
  validated separately by each provider via Provider.Options.process/4.

  For the complete schema including provider extensions, use:
      Provider.Options.compose_schema(Provider.Options.generation_schema(), provider_mod)
  """
  @spec schema :: NimbleOptions.t()
  def schema do
    ReqLLM.Provider.Options.generation_schema()
  end

  @doc """
  Generates text using an AI model with full response metadata.

  Returns a canonical ReqLLM.Response which includes usage data, context, and metadata.
  For simple text-only results, use `generate_text!/3`.

  ## Parameters

    * `model_spec` - Model specification in various formats
    * `messages` - Text prompt or list of messages
    * `opts` - Additional options (keyword list)

  ## Options

    * `:temperature` - Control randomness in responses (0.0 to 2.0)
    * `:max_tokens` - Limit the length of the response
    * `:top_p` - Nucleus sampling parameter
    * `:presence_penalty` - Penalize new tokens based on presence
    * `:frequency_penalty` - Penalize new tokens based on frequency
    * `:tools` - List of tool definitions
    * `:tool_choice` - Tool choice strategy
    * `:output` - A `ReqLLM.Output` descriptor; omitted and `ReqLLM.Output.text/0`
      preserve plain-text behavior, while structured descriptors reuse the existing
      provider-native or tool-fallback object path
    * `:output_validation` - Final validation policy: `:compatible`, `:warn`, or
      `:strict`; omitted calls preserve current V1 behavior
    * `:output_repair` - Optional one-argument local repair callback invoked at
      most once after an invalid complete structured output
    * `:system_prompt` - System prompt to prepend
    * `:receive_timeout` - Provider-transport inactivity timeout in milliseconds
    * `:total_timeout` - Optional whole-call deadline in milliseconds, including retries
    * `:stream_idle_timeout` - Optional semantic-progress timeout for streaming calls
    * `:provider_options` - Provider-specific options
    * `:routing_context` - Opaque application data for a `ReqLLM.Router`
      callback. It must be a map. ReqLLM passes it unchanged to the router and
      does not send it to the selected provider

  ## Examples

      {:ok, response} = ReqLLM.Generation.generate_text("anthropic:claude-3-sonnet", "Hello world")
      ReqLLM.Response.text(response)
      #=> "Hello! How can I assist you today?"

      # Access usage metadata
      ReqLLM.Response.usage(response)
      #=> %{input_tokens: 10, output_tokens: 8}

      output = ReqLLM.Output.object([name: [type: :string, required: true]])
      {:ok, response} = ReqLLM.Generation.generate_text(model, "Generate a person", output: output)
      ReqLLM.Response.output(response, output)
      #=> %{"name" => "Ada"}

  """

  @spec generate_text(
          ReqLLM.generation_model_input(),
          Context.prompt(),
          keyword()
        ) :: {:ok, Response.t()} | {:error, term()}
  def generate_text(model_spec, messages, opts \\ []) do
    text(:buffered, model_spec, messages, opts)
  end

  defp text(mode, model, messages, opts) do
    opts = ReqLLM.Model.Input.merge_tuple_defaults(model, :chat, opts)

    if output_options_present?(opts) do
      with {:ok, contract, config, opts} <- prepare_output(opts) do
        case contract.operation do
          :chat ->
            model
            |> text_response(messages, opts, mode)
            |> finish_output(mode, contract, config)

          :object ->
            object_response(mode, model, messages, opts, {:output, contract}, config)
        end
      end
    else
      text_response(model, messages, opts, mode)
    end
  end

  defp finish_output(result, :stream, contract, config),
    do: ReqLLM.Output.Validation.attach_stream_result(result, contract, config)

  defp finish_output(result, :buffered, contract, config),
    do: ReqLLM.Output.Validation.finalize_result(result, contract, config)

  defp text_response(model_input, messages, opts, mode) do
    with {:ok, %{input: context} = input, provider} <-
           prepare_generation_input(model_input, :chat, messages, opts, mode) do
      case ReqLLM.Cache.fetch(input.model, :chat, context, input.options) do
        {:hit, response, _ref} when mode == :stream ->
          {:ok, ReqLLM.Cache.stream_response(response, input.model, context)}

        {:hit, response, _ref} ->
          {:ok, response}

        {:miss, _ref} when mode == :stream ->
          execute_planned_stream(
            %{input | options: ReqLLM.Cache.request_opts(input.options)},
            provider
          )

        {:miss, ref} ->
          execute_planned_generation(input, provider, fn response ->
            {:ok, ReqLLM.Cache.store(ref, response, input.options)}
          end)
      end
    end
  end

  @doc """
  Generates text using an AI model, returning only the text content.

  This is a convenience function that extracts just the text from the response.
  For access to usage metadata and other response data, use `generate_text/3`.
  Raises on error. This function remains a text-only convenience; use
  `generate_text/3` and `ReqLLM.Response.output/2` for structured descriptors.

  ## Parameters

  Same as `generate_text/3`.

  ## Examples

      ReqLLM.Generation.generate_text!("anthropic:claude-3-sonnet", "Hello world")
      #=> "Hello! How can I assist you today?"

  """
  @spec generate_text!(
          ReqLLM.generation_model_input(),
          Context.prompt(),
          keyword()
        ) :: String.t() | no_return()
  def generate_text!(model_spec, messages, opts \\ []) do
    case generate_text(model_spec, messages, opts) do
      {:ok, response} -> Response.text(response)
      {:error, error} -> raise error
    end
  end

  @doc """
  Streams text generation using an AI model with full response metadata.

  Returns a `ReqLLM.StreamResponse` containing usage metadata and the chunk stream.

  When `:output` is structured, the stream retains the existing object-stream
  representation. Partial content and tool-call argument chunks are transport
  fragments, not final-schema validation results. Materialize the stream once
  with `ReqLLM.StreamResponse.to_response/1`, then call
  `ReqLLM.Response.output/2` with the same descriptor. An explicit
  `:output_validation` policy is enforced by `to_response/1` or
  `ReqLLM.StreamResponse.process_stream/2` after the complete value exists.

  ## Parameters

  Same as `generate_text/3`.

  ## Examples

      {:ok, response} = ReqLLM.Generation.stream_text("anthropic:claude-3-sonnet", "Tell me a story")
      ReqLLM.StreamResponse.tokens(response) |> Enum.each(&IO.write/1)

      # Access usage metadata after streaming
      ReqLLM.Response.usage(response)
      #=> %{input_tokens: 15, output_tokens: 42}

  """
  @spec stream_text(
          ReqLLM.generation_model_input(),
          Context.prompt(),
          keyword()
        ) :: {:ok, ReqLLM.StreamResponse.t()} | {:error, term()}
  def stream_text(model_spec, messages, opts \\ []) do
    text(:stream, model_spec, messages, opts)
  end

  @doc """
  Generates structured data using an AI model with schema validation.

  Returns a canonical ReqLLM.Response which includes the generated object, usage data,
  context, and metadata. For simple object-only results, use `generate_object!/4`.

  ## Parameters

    * `model_spec` - Model specification in various formats
    * `messages` - Text prompt or list of messages
    * `schema` - Schema definition for structured output (keyword list) or Zoi schema
    * `opts` - Additional options (keyword list)

  ## Options

    * `:temperature` - Control randomness in responses (0.0 to 2.0)
    * `:max_tokens` - Limit the length of the response
    * `:top_p` - Nucleus sampling parameter
    * `:presence_penalty` - Penalize new tokens based on presence
    * `:frequency_penalty` - Penalize new tokens based on frequency
    * `:system_prompt` - System prompt to prepend
    * `:receive_timeout` - Provider-transport inactivity timeout in milliseconds
    * `:total_timeout` - Optional whole-call deadline in milliseconds, including retries
    * `:stream_idle_timeout` - Optional semantic-progress timeout for streaming calls
    * `:provider_options` - Provider-specific options
    * `:routing_context` - Opaque application data for a `ReqLLM.Router`
      callback. It must be a map. ReqLLM passes it unchanged to the router and
      does not send it to the selected provider
    * `:output_validation` - Final validation policy: `:compatible`, `:warn`, or
      `:strict`; omitted calls preserve current V1 behavior
    * `:output_repair` - Optional one-argument local repair callback invoked at
      most once after an invalid complete object

  ## Examples

      {:ok, response} = ReqLLM.Generation.generate_object("anthropic:claude-3-sonnet", "Generate a person", person_schema)
      ReqLLM.Response.object(response)
      #=> %{name: "Alice Smith", age: 30, occupation: "Engineer"}

      # Access usage metadata
      ReqLLM.Response.usage(response)
      #=> %{input_tokens: 25, output_tokens: 15}

  """
  @spec generate_object(
          ReqLLM.generation_model_input(),
          Context.prompt(),
          keyword() | map() | Zoi.Type.t(),
          keyword()
        ) :: {:ok, Response.t()} | {:error, term()}
  def generate_object(model_spec, messages, object_schema, opts \\ []) do
    object(:buffered, model_spec, messages, object_schema, opts)
  end

  defp object(mode, model_spec, messages, schema, opts) do
    opts =
      model_spec
      |> ReqLLM.Model.Input.merge_tuple_defaults(:object, opts)
      |> Keyword.delete(:output)

    with {:ok, config, opts} <- ReqLLM.Output.Validation.take_runtime_options(opts) do
      object_response(mode, model_spec, messages, opts, {:schema, schema}, config)
    end
  end

  defp object_response(mode, model, messages, opts, source, config) do
    with {:ok, input, provider} <-
           prepare_generation_input(model, :object, messages, opts, mode),
         {:ok, schema} <- compile_schema_source(source, input.options) do
      descriptor =
        case source do
          {:schema, raw} -> ReqLLM.Output.object(raw)
          {:output, output} -> output.descriptor
        end

      contract = ReqLLM.Output.Validation.validation_contract(descriptor, schema)

      input
      |> execute_object(mode, provider, schema)
      |> finish_output(mode, contract, config)
    end
  end

  defp execute_object(input, :stream, provider, schema) do
    opts =
      input.options
      |> Keyword.put(:stream, true)
      |> Keyword.put_new(:operation, :object)
      |> Keyword.put(:compiled_schema, schema)

    execute_planned_stream(%{input | options: opts}, provider)
  end

  defp execute_object(
         %{model: model, input: context, options: opts} = input,
         :buffered,
         provider,
         schema
       ) do
    compiled_opts = Keyword.put(opts, :compiled_schema, schema)

    case ReqLLM.Cache.fetch(model, :object, context, opts, schema.schema) do
      {:hit, response, _cache_ref} ->
        {:ok, response}

      {:miss, cache_ref} ->
        %{input | options: compiled_opts}
        |> execute_planned_generation(
          provider,
          fn decoded_response ->
            response =
              if ReqLLM.ModelHelpers.json_strict?(model) do
                decoded_response
              else
                coerce_object_types(decoded_response, schema.schema)
              end

            {:ok, ReqLLM.Cache.store(cache_ref, response, compiled_opts)}
          end
        )
    end
  end

  defp compile_schema_source({:schema, schema}, _opts), do: ReqLLM.Schema.compile(schema)

  defp compile_schema_source({:output, %{compiled_schema: compiled_schema}}, opts) do
    if opts[:tools] in [nil, []] do
      {:ok, compiled_schema}
    else
      {:ok, Map.put(compiled_schema, :allow_tool_calls, true)}
    end
  end

  @doc """
  Generates structured data using an AI model, returning only the object content.

  This is a convenience function that extracts just the object from the response.
  For access to usage metadata and other response data, use `generate_object/4`.
  Raises on error.

  ## Parameters

  Same as `generate_object/4`.

  ## Examples

      ReqLLM.Generation.generate_object!("anthropic:claude-3-sonnet", "Generate a person", person_schema)
      #=> %{name: "Alice Smith", age: 30, occupation: "Engineer"}

  """
  @spec generate_object!(
          String.t() | {atom(), keyword()} | struct(),
          Context.prompt(),
          keyword() | map() | Zoi.Type.t(),
          keyword()
        ) :: map() | no_return()
  def generate_object!(model_spec, messages, object_schema, opts \\ []) do
    case generate_object(model_spec, messages, object_schema, opts) do
      {:ok, response} -> Response.object(response)
      {:error, error} -> raise error
    end
  end

  # Coerces object types to match schema for models that don't strictly follow schemas
  # Uses JSV validation but keeps the coerced result instead of discarding it
  defp coerce_object_types(%Response{object: object} = response, schema)
       when not is_nil(object) do
    case coerce_with_schema(object, schema) do
      {:ok, coerced} -> %{response | object: coerced}
      {:error, _} -> response
    end
  end

  defp coerce_object_types(response, _schema), do: response

  defp execute_planned_generation(
         %RequestPlan.Input{} = planning_input,
         provider_module,
         success_policy
       ) do
    request_opts = ReqLLM.Cache.request_opts(planning_input.options)
    deadline = ReqLLM.TimeoutBudget.deadline(request_opts)
    plan_opts = Keyword.delete(request_opts, :pricing_context)

    case Operation.prepare_plan(%{planning_input | options: plan_opts}, provider_module) do
      {:ok, request} ->
        policy = Operation.result_policy(on_success: &success_policy.(&1.body))

        request
        |> Request.put_private(:req_llm_pricing_context, request_opts[:pricing_context])
        |> Runtime.execute_prepared(deadline, policy)

      {:error, _reason} = error ->
        error
    end
  end

  defp prepare_output(opts) do
    {output, opts} = Keyword.pop(opts, :output)

    with {:ok, runtime_config, opts} <- ReqLLM.Output.Validation.take_runtime_options(opts),
         {:ok, descriptor} <- ReqLLM.Output.normalize(output),
         {:ok, contract} <- ReqLLM.Output.compile(descriptor),
         :ok <- ReqLLM.Output.Validation.validate_runtime_config(contract, runtime_config) do
      {:ok, contract, runtime_config, opts}
    end
  end

  defp output_options_present?(opts) do
    Keyword.has_key?(opts, :output) or
      Keyword.has_key?(opts, :output_validation) or
      Keyword.has_key?(opts, :output_repair)
  end

  defp prepare_generation_input(model_input, operation, messages, opts, mode) do
    dispatch_opts = if mode == :stream, do: [stream: true], else: []

    with {:ok, planning_input, provider_module} <-
           Operation.resolve(operation, model_input, messages, opts, dispatch_opts: dispatch_opts),
         {:ok, context} <- generation_context(planning_input),
         :ok <-
           ReqLLM.ProviderFileReference.validate_context(context, planning_input.model.provider) do
      {:ok, %{planning_input | input: context}, provider_module}
    end
  end

  defp generation_context(%RequestPlan.Input{router: nil, input: input, options: opts}),
    do: Context.normalize(input, opts)

  defp generation_context(%RequestPlan.Input{input: %Context{} = context}), do: {:ok, context}

  defp coerce_with_schema(data, schema) do
    json_schema = ReqLLM.Schema.to_json(schema)
    built_schema = JSV.build!(json_schema)

    case JSV.validate(data, built_schema) do
      {:ok, validated_data} ->
        {:ok, validated_data}

      {:error, %JSV.ValidationError{errors: errors}} ->
        type_errors = extract_type_errors(errors)
        coerced_data = apply_type_coercion(data, type_errors, json_schema)

        case JSV.validate(coerced_data, built_schema) do
          {:ok, validated_data} -> {:ok, validated_data}
          {:error, _} -> {:ok, coerced_data}
        end
    end
  rescue
    _ -> {:error, :coercion_failed}
  end

  # Extract type mismatch errors from JSV validation errors
  defp extract_type_errors(errors) do
    errors
    |> Enum.filter(fn error -> error.kind == :type end)
    |> Enum.map(fn error ->
      path = error.data_path
      expected_type = Keyword.get(error.args, :type)
      {path, expected_type}
    end)
  end

  # Apply type coercion to specific fields based on type errors
  defp apply_type_coercion(data, type_errors, _schema) when is_map(data) do
    Enum.reduce(type_errors, data, fn {path, expected_type}, acc ->
      coerce_field(acc, path, expected_type)
    end)
  end

  # Coerce a specific field at the given path
  defp coerce_field(data, [field | rest], expected_type) when is_map(data) do
    case Map.get(data, field) do
      nil ->
        data

      value when rest == [] ->
        Map.put(data, field, coerce_value(value, expected_type))

      value when is_map(value) ->
        Map.put(data, field, coerce_field(value, rest, expected_type))

      _ ->
        data
    end
  end

  defp coerce_field(data, [], _expected_type), do: data

  # Coerce individual values based on expected type
  defp coerce_value(value, :integer) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> value
    end
  end

  defp coerce_value(value, :number) when is_binary(value) do
    case Float.parse(value) do
      {float, ""} -> float
      _ -> value
    end
  end

  defp coerce_value(value, :boolean) when is_binary(value) do
    case String.downcase(value) do
      "true" -> true
      "false" -> false
      _ -> value
    end
  end

  defp coerce_value(value, _type), do: value

  @doc """
  Streams structured data generation using an AI model with schema validation.

  Returns a `ReqLLM.StreamResponse` that provides both real-time structured data streaming
  and concurrent metadata collection. Uses the same Finch-based streaming infrastructure
  as `stream_text/3` with connection pooling and configurable checkout timeouts.

  ## Parameters

    * `model_spec` - Model specification in various formats
    * `messages` - Text prompt or list of messages
    * `schema` - Schema definition for structured output (keyword list) or Zoi schema
    * `opts` - Additional options (keyword list)

  ## Options

  Same as `generate_object/4`.

  ## Returns

    * `{:ok, stream_response}` - StreamResponse with object stream and metadata task
    * `{:error, reason}` - Request failed or invalid parameters

  ## Examples

      # Stream structured data generation
      {:ok, response} = ReqLLM.Generation.stream_object("anthropic:claude-3-sonnet", "Generate a person", person_schema)

      # Process structured chunks as they arrive
      response.stream
      |> Stream.filter(&(&1.type in [:content, :tool_call]))
      |> Stream.each(&IO.inspect/1)
      |> Stream.run()

      # Concurrent metadata collection
      usage = ReqLLM.StreamResponse.usage(response)
      #=> %{input_tokens: 25, output_tokens: 15, total_cost: 0.045}

  ## Structure Notes

  Object streaming may include both content chunks (partial JSON) and tool_call chunks
  depending on the provider's structured output implementation. Use appropriate filtering
  based on your needs.

  """
  @spec stream_object(
          ReqLLM.generation_model_input(),
          Context.prompt(),
          keyword() | Zoi.Type.t(),
          keyword()
        ) :: {:ok, ReqLLM.StreamResponse.t()} | {:error, term()}
  def stream_object(model_spec, messages, object_schema, opts \\ []) do
    object(:stream, model_spec, messages, object_schema, opts)
  end

  defp execute_planned_stream(%RequestPlan.Input{} = planning_input, provider_module) do
    case RequestPlan.from_input(planning_input, provider_module, :stream) do
      {:ok, plan} -> Runtime.execute_stream(plan, planning_input.input)
      {:error, _reason} = error -> error
    end
  end
end
