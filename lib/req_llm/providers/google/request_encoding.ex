defmodule ReqLLM.Providers.Google.RequestEncoding do
  @moduledoc false

  alias ReqLLM.Providers.Google.MessageEncoding
  alias ReqLLM.Providers.Google.ModelCapabilities

  import ReqLLM.Provider.Utils,
    only: [maybe_put: 3]

  @spec encode_image_body(Req.Request.t()) :: map()
  def encode_image_body(request) do
    if imagen_model_id?(request.options[:model]) do
      encode_imagen_image_body(request)
    else
      encode_gemini_image_body(request)
    end
  end

  defp encode_gemini_image_body(request) do
    model_name = request.options[:model]

    {system_instruction, contents} =
      case request.options[:context] do
        %ReqLLM.Context{} = ctx ->
          messages = MessageEncoding.encode_context_messages_for_gemini(ctx, model_name)
          MessageEncoding.split_messages_for_gemini(messages, model_name)

        _ ->
          MessageEncoding.split_messages_for_gemini(request.options[:messages] || [], model_name)
      end

    # Note: We intentionally keep the role field in contents.
    # Experiments show that including "role": "user" improves multi-image
    # generation success rate (70% vs 50% for well-phrased prompts).

    generation_config =
      %{}
      |> maybe_put_google_aspect_ratio(request.options[:aspect_ratio])
      |> maybe_put_google_response_modalities(request.options[:response_modalities])
      |> maybe_put(:candidateCount, image_candidate_count(request.options))
      |> maybe_add_thinking_config(
        request.options[:google_thinking_budget],
        request.options[:google_thinking_level]
      )

    generation_config = if generation_config != %{}, do: generation_config

    %{}
    |> maybe_put(:systemInstruction, system_instruction)
    |> Map.put(:contents, contents)
    |> maybe_put(:generationConfig, generation_config)
  end

  defp encode_imagen_image_body(request) do
    prompt = imagen_prompt(request.options[:context])

    if prompt == "" do
      raise ReqLLM.Error.Invalid.Parameter.exception(
              parameter: "Google Imagen models require a text prompt"
            )
    end

    parameters =
      %{}
      |> maybe_put(:sampleCount, image_candidate_count(request.options))
      |> maybe_put(:aspectRatio, request.options[:aspect_ratio])
      |> maybe_put(:sampleImageSize, imagen_sample_image_size(request.options[:size]))
      |> maybe_put(:outputOptions, imagen_output_options(request.options[:output_format]))

    %{}
    |> Map.put(:instances, [%{prompt: prompt}])
    |> maybe_put(:parameters, if(parameters == %{}, do: nil, else: parameters))
  end

  defp image_candidate_count(opts) when is_list(opts) do
    if Keyword.get(opts, :image_n_provided, false) do
      case Keyword.fetch(opts, :n) do
        {:ok, value} -> value
        :error -> nil
      end
    end
  end

  defp image_candidate_count(opts) when is_map(opts) do
    if Map.get(opts, :image_n_provided, false) and Map.has_key?(opts, :n) do
      Map.get(opts, :n)
    end
  end

  defp image_candidate_count(_), do: nil

  defp imagen_prompt(%ReqLLM.Context{messages: messages}) do
    messages
    |> Enum.map(&imagen_message_prompt/1)
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
    |> String.trim()
  end

  defp imagen_prompt(_), do: ""

  defp imagen_message_prompt(%ReqLLM.Message{role: role, content: content}) do
    prompt =
      content
      |> List.wrap()
      |> Enum.map(&imagen_content_prompt/1)
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("\n")
      |> String.trim()

    case {role, prompt} do
      {_, ""} -> nil
      {:user, prompt} -> prompt
      {role, prompt} -> "#{role}: #{prompt}"
    end
  end

  defp imagen_message_prompt(_), do: nil

  defp imagen_content_prompt(%ReqLLM.Message.ContentPart{type: :text, text: text})
       when is_binary(text),
       do: text

  defp imagen_content_prompt(%{type: :text, text: text}) when is_binary(text), do: text
  defp imagen_content_prompt(text) when is_binary(text), do: text
  defp imagen_content_prompt(_), do: nil

  defp imagen_output_options(nil), do: nil

  defp imagen_output_options(output_format) do
    %{mimeType: google_image_mime_type(output_format)}
  end

  defp imagen_sample_image_size({w, h}) when is_integer(w) and is_integer(h) do
    imagen_sample_image_size("#{w}x#{h}")
  end

  defp imagen_sample_image_size(size) when is_binary(size) do
    case String.downcase(size) do
      "1024x1024" -> "1K"
      "2048x2048" -> "2K"
      _ -> nil
    end
  end

  defp imagen_sample_image_size(_), do: nil

  defp google_image_mime_type(:png), do: "image/png"
  defp google_image_mime_type(:jpeg), do: "image/jpeg"
  defp google_image_mime_type(:webp), do: "image/webp"
  defp google_image_mime_type(format) when is_binary(format), do: format
  defp google_image_mime_type(_), do: "image/png"

  defp maybe_put_google_aspect_ratio(config, nil), do: config

  defp maybe_put_google_aspect_ratio(config, ratio) when is_binary(ratio) do
    Map.put(
      config,
      "imageConfig",
      Map.put(Map.get(config, "imageConfig", %{}), "aspectRatio", ratio)
    )
  end

  defp maybe_put_google_aspect_ratio(config, _), do: config

  defp maybe_put_google_response_modalities(config, nil), do: config

  defp maybe_put_google_response_modalities(config, modalities) when is_list(modalities) do
    Map.put(config, "responseModalities", modalities)
  end

  defp maybe_put_google_response_modalities(config, _), do: config

  @spec encode_chat_body(Req.Request.t()) :: map()
  def encode_chat_body(request) do
    model_name = request.options[:model]

    grounding_tools = build_grounding_tools(request.options[:google_grounding])
    url_context_tools = build_url_context_tools(request.options[:google_url_context])
    builtin_tools = grounding_tools ++ url_context_tools
    tool_config = build_google_tool_config(request.options[:tool_choice])

    tools_data =
      case request.options[:tools] do
        tools when is_list(tools) and tools != [] ->
          user_tools = [
            %{functionDeclarations: Enum.map(tools, &ReqLLM.Tool.to_schema(&1, :google))}
          ]

          tool_config =
            if grounding_tools != [] and
                 ModelCapabilities.gemini_3_or_later?(
                   request.options[:model_struct] || model_name
                 ) do
              enable_server_tool_history(tool_config)
            else
              tool_config
            end

          %{tools: builtin_tools ++ user_tools}
          |> maybe_put(:toolConfig, tool_config)

        _ ->
          case builtin_tools do
            [] ->
              %{}

            tools ->
              %{tools: tools}
              |> maybe_put(:toolConfig, tool_config)
          end
      end

    replay_function_history? =
      get_in(tools_data, [:toolConfig, :includeServerSideToolInvocations]) == true

    {system_instruction, contents} =
      case request.options[:context] do
        %ReqLLM.Context{} = ctx ->
          messages = MessageEncoding.encode_context_messages_for_gemini(ctx, model_name)

          MessageEncoding.split_messages_for_gemini(
            messages,
            model_name,
            replay_function_history?
          )

        _ ->
          messages = request.options[:messages] || []

          MessageEncoding.split_messages_for_gemini(
            messages,
            model_name,
            replay_function_history?
          )
      end

    modalities =
      if request.options[:capture_generated_media] == true,
        do: request.options[:response_modalities]

    # Build generationConfig with Gemini-specific parameter names
    generation_config =
      %{}
      |> maybe_put(:temperature, request.options[:temperature])
      |> maybe_put(:maxOutputTokens, request.options[:max_tokens])
      |> maybe_put(:topP, request.options[:top_p])
      |> maybe_put(:topK, request.options[:top_k])
      |> maybe_put(:candidateCount, candidate_count(model_name, request.options))
      |> maybe_put_google_response_modalities(modalities)
      |> maybe_add_thinking_config(
        request.options[:google_thinking_budget],
        request.options[:google_thinking_level],
        Access.get(request.options, :google_include_thoughts, true)
      )

    %{}
    |> maybe_put(:cachedContent, request.options[:cached_content])
    |> maybe_put(:cacheControl, request.options[:google_cache_control])
    |> maybe_put(:systemInstruction, system_instruction)
    |> Map.put(:contents, contents)
    |> Map.merge(tools_data)
    |> maybe_put(:generationConfig, generation_config)
    |> maybe_put(:safetySettings, request.options[:google_safety_settings])
    |> maybe_put(:labels, request.options[:labels])
  end

  @spec encode_embedding_body(Req.Request.t()) :: map()
  def encode_embedding_body(request) do
    text = request.options[:text]
    model_id = request.options[:id] || request.options[:model]

    build_embedding_body = fn t ->
      %{
        model: "models/#{model_id}",
        content: %{parts: [%{text: t}]}
      }
      |> maybe_put(:outputDimensionality, request.options[:dimensions])
      |> maybe_put(:taskType, request.options[:task_type])
    end

    case text do
      texts when is_list(texts) ->
        requests = Enum.map(texts, build_embedding_body)
        %{requests: requests}

      single_text when is_binary(single_text) ->
        build_embedding_body.(single_text)
    end
  end

  @spec encode_object_body(Req.Request.t()) :: map()
  def encode_object_body(request) do
    model_name = request.options[:model]

    {system_instruction, contents} =
      case request.options[:context] do
        %ReqLLM.Context{} = ctx ->
          messages = MessageEncoding.encode_context_messages_for_gemini(ctx, model_name)
          MessageEncoding.split_messages_for_gemini(messages, model_name)

        _ ->
          MessageEncoding.split_messages_for_gemini(request.options[:messages] || [], model_name)
      end

    compiled_schema =
      case request.options do
        opts when is_map(opts) -> Map.get(opts, :compiled_schema)
        opts when is_list(opts) -> Keyword.get(opts, :compiled_schema)
      end

    if !compiled_schema do
      raise ArgumentError, "Missing :compiled_schema in request options for :object operation"
    end

    generation_config =
      %{responseMimeType: "application/json"}
      |> maybe_put(:candidateCount, candidate_count(model_name, []))
      |> maybe_put(:temperature, request.options[:temperature])
      |> maybe_put(:maxOutputTokens, request.options[:max_tokens])
      |> maybe_put(:topP, request.options[:top_p])
      |> maybe_put(:topK, request.options[:top_k])
      |> maybe_add_thinking_config(
        request.options[:google_thinking_budget],
        request.options[:google_thinking_level],
        false
      )
      |> put_schema_for_model(model_name, compiled_schema)

    %{}
    |> maybe_put(:cachedContent, request.options[:cached_content])
    |> maybe_put(:cacheControl, request.options[:google_cache_control])
    |> maybe_put(:systemInstruction, system_instruction)
    |> Map.put(:contents, contents)
    |> Map.merge(gemini_3_object_tools(model_name, request))
    |> maybe_put(:generationConfig, generation_config)
    |> maybe_put(:safetySettings, request.options[:google_safety_settings])
    |> maybe_put(:labels, request.options[:labels])
  end

  defp gemini_3_object_tools(model_name, request) do
    tools = request.options[:tools]

    if ModelCapabilities.gemini_3_or_later?(model_name) and is_list(tools) and tools != [] do
      %{
        tools: [
          %{functionDeclarations: Enum.map(tools, &ReqLLM.Tool.to_schema(&1, :google))}
        ]
      }
      |> maybe_put(:toolConfig, build_google_tool_config(request.options[:tool_choice]))
    else
      %{}
    end
  end

  defp candidate_count(model, opts) do
    if ModelCapabilities.gemini_3_or_later?(model),
      do: nil,
      else: opts[:google_candidate_count] || 1
  end

  defp json_schema_supported?(model_name) when is_binary(model_name) do
    String.starts_with?(model_name, "gemini-2.5-") or model_name == "gemini-2.5" or
      ModelCapabilities.gemini_3_or_later?(model_name)
  end

  defp json_schema_supported?(_), do: false

  defp put_schema_for_model(generation_config, model_name, compiled_schema) do
    json_schema = ReqLLM.Schema.to_json(compiled_schema.schema)

    if json_schema_supported?(model_name) and json_schema?(json_schema) do
      Map.put(generation_config, :responseJsonSchema, json_schema)
    else
      google_schema = convert_to_google_schema(json_schema)
      Map.put(generation_config, :responseSchema, google_schema)
    end
  end

  defp json_schema?(%{"type" => type}) when is_binary(type) do
    type in ["object", "array", "string", "number", "integer", "boolean", "null"]
  end

  defp json_schema?(_), do: false

  defp convert_to_google_schema(schema) when is_map(schema) do
    schema
    |> Map.delete("additionalProperties")
    |> Map.new(fn {key, value} ->
      case key do
        "type" -> {"type", to_google_type(value)}
        "properties" -> {"properties", convert_properties_to_google(value)}
        "items" when is_map(value) -> {"items", convert_to_google_schema(value)}
        "items" when is_list(value) -> raise_unsupported_schema("tuple arrays not supported")
        other -> {other, value}
      end
    end)
    |> maybe_add_property_ordering()
  end

  defp convert_to_google_schema(value), do: value

  defp to_google_type("object"), do: "OBJECT"
  defp to_google_type("array"), do: "ARRAY"
  defp to_google_type("string"), do: "STRING"
  defp to_google_type("integer"), do: "INTEGER"
  defp to_google_type("number"), do: "NUMBER"
  defp to_google_type("boolean"), do: "BOOLEAN"
  defp to_google_type("null"), do: "NULL"
  defp to_google_type(type), do: type

  defp convert_properties_to_google(properties) when is_map(properties) do
    Map.new(properties, fn {key, value} ->
      {key, convert_to_google_schema(value)}
    end)
  end

  defp maybe_add_property_ordering(schema) when is_map(schema) do
    case Map.get(schema, "properties") do
      properties when is_map(properties) and map_size(properties) > 0 ->
        if Map.has_key?(schema, "propertyOrdering") do
          schema
        else
          ordering = Map.keys(properties)
          Map.put(schema, "propertyOrdering", ordering)
        end

      _ ->
        schema
    end
  end

  defp raise_unsupported_schema(message) do
    raise ReqLLM.Error.Invalid.Parameter, parameter: "schema: #{message}"
  end

  defp enable_server_tool_history(%{functionCallingConfig: %{mode: "NONE"}} = tool_config),
    do: tool_config

  defp enable_server_tool_history(%{functionCallingConfig: %{mode: "AUTO"}}) do
    %{includeServerSideToolInvocations: true, functionCallingConfig: %{mode: "VALIDATED"}}
  end

  defp enable_server_tool_history(tool_config) do
    Map.put(tool_config || %{}, :includeServerSideToolInvocations, true)
  end

  # Helper to build Google toolConfig from OpenAI-style tool_choice
  defp build_google_tool_config(nil), do: nil

  defp build_google_tool_config(%{type: "function", function: %{name: name}}) do
    %{
      functionCallingConfig: %{
        mode: "ANY",
        allowedFunctionNames: [name]
      }
    }
  end

  defp build_google_tool_config(:required), do: build_google_tool_config("required")
  defp build_google_tool_config(:auto), do: build_google_tool_config("auto")
  defp build_google_tool_config(:none), do: build_google_tool_config("none")
  defp build_google_tool_config(:validated), do: build_google_tool_config("validated")

  defp build_google_tool_config("required") do
    %{functionCallingConfig: %{mode: "ANY"}}
  end

  defp build_google_tool_config("auto"), do: %{functionCallingConfig: %{mode: "AUTO"}}
  defp build_google_tool_config("none"), do: %{functionCallingConfig: %{mode: "NONE"}}
  defp build_google_tool_config("validated"), do: %{functionCallingConfig: %{mode: "VALIDATED"}}
  defp build_google_tool_config(_), do: nil

  defp build_grounding_tools(nil), do: []
  defp build_grounding_tools(%{enable: true}), do: [%{google_search: %{}}]

  defp build_grounding_tools(%{dynamic_retrieval: config}) when is_map(config) do
    [%{google_search_retrieval: %{dynamic_retrieval_config: config}}]
  end

  defp build_grounding_tools(_), do: []

  defp build_url_context_tools(true), do: [%{url_context: %{}}]
  defp build_url_context_tools(_), do: []

  defp maybe_add_thinking_config(config, budget, level, include_thoughts \\ true) do
    case {budget, level} do
      {b, l} when not is_nil(b) and not is_nil(l) ->
        raise ArgumentError,
              "google_thinking_budget and google_thinking_level cannot be combined in the same request"

      {nil, nil} ->
        config

      {0, nil} ->
        Map.put(config, :thinkingConfig, %{thinkingBudget: 0})

      {budget, nil} when is_integer(budget) and budget > 0 ->
        Map.put(config, :thinkingConfig, %{
          thinkingBudget: budget,
          includeThoughts: include_thoughts
        })

      {nil, level} ->
        Map.put(config, :thinkingConfig, %{
          thinkingLevel: to_string(level),
          includeThoughts: include_thoughts
        })
    end
  end

  @spec imagen_model_id?(term()) :: boolean()
  def imagen_model_id?(id) when is_binary(id), do: String.contains?(id, "imagen")
  def imagen_model_id?(_), do: false
end
