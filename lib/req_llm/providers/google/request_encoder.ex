defmodule ReqLLM.Providers.Google.RequestEncoder do
  @moduledoc false

  import ReqLLM.Provider.Utils, only: [maybe_put: 3]

  import ReqLLM.Providers.Google.MessageEncoder,
    only: [
      encode_context_messages_for_gemini: 2,
      split_messages_for_gemini: 2,
      split_messages_for_gemini: 3
    ]

  import ReqLLM.Providers.Google.ModelSupport, only: [gemini_3_or_later?: 1, imagen_model_id?: 1]
  import ReqLLM.Providers.Google.Options, only: [validate_gemini_options!: 3]
  import ReqLLM.Providers.Google.Schema, only: [put_schema_for_model: 3]

  @spec build_body(atom(), LLMDB.Model.t() | String.t() | nil, term(), keyword() | map()) :: map()
  def build_body(operation, model, input, opts) do
    opts_list = normalize_opts_list(opts)
    opts_map = build_opts_map(opts_list)
    model_name = extract_model_name(model)
    effective_operation = operation || :chat

    validate_gemini_options!(effective_operation, model_name, opts_list)

    case effective_operation do
      :embedding ->
        encode_embedding_body(model_name, input, opts_map)

      :image ->
        encode_image_body(model_name, input, opts_map)

      :object ->
        encode_object_body(model_name, input, opts_map)

      _other ->
        encode_chat_body(model, model_name, input, opts_map)
    end
  end

  defp encode_image_body(model_name, input, opts) do
    if imagen_model_id?(model_name) do
      encode_imagen_image_body(input, opts)
    else
      encode_gemini_image_body(model_name, input, opts)
    end
  end

  defp encode_gemini_image_body(model_name, input, opts) do
    {system_instruction, contents} =
      case resolve_context(input, opts) do
        %ReqLLM.Context{} = ctx ->
          messages = encode_context_messages_for_gemini(ctx, model_name)
          split_messages_for_gemini(messages, model_name)

        _other ->
          split_messages_for_gemini(opts[:messages] || [], model_name)
      end

    generation_config =
      %{}
      |> maybe_put_google_aspect_ratio(opts[:aspect_ratio])
      |> maybe_put_google_response_modalities(opts[:response_modalities])
      |> maybe_put(:candidateCount, image_candidate_count(opts))
      |> maybe_add_thinking_config(
        opts[:google_thinking_budget],
        opts[:google_thinking_level]
      )

    generation_config = if generation_config != %{}, do: generation_config

    %{}
    |> maybe_put(:systemInstruction, system_instruction)
    |> Map.put(:contents, contents)
    |> maybe_put(:generationConfig, generation_config)
  end

  defp encode_imagen_image_body(input, opts) do
    prompt = imagen_prompt(resolve_context(input, opts))

    if prompt == "" do
      raise ReqLLM.Error.Invalid.Parameter.exception(
              parameter: "Google Imagen models require a text prompt"
            )
    end

    parameters =
      %{}
      |> maybe_put(:sampleCount, image_candidate_count(opts))
      |> maybe_put(:aspectRatio, opts[:aspect_ratio])
      |> maybe_put(:sampleImageSize, imagen_sample_image_size(opts[:size]))
      |> maybe_put(:outputOptions, imagen_output_options(opts[:output_format]))

    %{}
    |> Map.put(:instances, [%{prompt: prompt}])
    |> maybe_put(:parameters, if(parameters == %{}, do: nil, else: parameters))
  end

  defp image_candidate_count(opts) when is_map(opts) do
    if Map.get(opts, :image_n_provided, false) and Map.has_key?(opts, :n) do
      Map.get(opts, :n)
    end
  end

  defp imagen_prompt(%ReqLLM.Context{} = context) do
    messages = ReqLLM.Context.to_list(context)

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

  defp encode_chat_body(model, model_name, input, opts) do
    grounding_tools = build_grounding_tools(opts[:google_grounding])
    url_context_tools = build_url_context_tools(opts[:google_url_context])
    builtin_tools = grounding_tools ++ url_context_tools
    tool_config = build_google_tool_config(opts[:tool_choice])

    tools_data =
      case opts[:tools] do
        tools when is_list(tools) and tools != [] ->
          user_tools = [
            %{functionDeclarations: Enum.map(tools, &ReqLLM.Tool.to_schema(&1, :google))}
          ]

          tool_config =
            if grounding_tools != [] and
                 gemini_3_or_later?(opts[:model_struct] || model || model_name) do
              enable_server_tool_history(tool_config)
            else
              tool_config
            end

          %{tools: builtin_tools ++ user_tools}
          |> maybe_put(:toolConfig, tool_config)

        _other ->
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
      case resolve_context(input, opts) do
        %ReqLLM.Context{} = ctx ->
          messages = encode_context_messages_for_gemini(ctx, model_name)
          split_messages_for_gemini(messages, model_name, replay_function_history?)

        _other ->
          messages = opts[:messages] || []
          split_messages_for_gemini(messages, model_name, replay_function_history?)
      end

    generation_config =
      %{}
      |> maybe_put(:temperature, opts[:temperature])
      |> maybe_put(:maxOutputTokens, opts[:max_tokens])
      |> maybe_put(:topP, opts[:top_p])
      |> maybe_put(:topK, opts[:top_k])
      |> maybe_put(:candidateCount, candidate_count(model_name, opts))
      |> maybe_add_thinking_config(
        opts[:google_thinking_budget],
        opts[:google_thinking_level],
        Map.get(opts, :google_include_thoughts, true)
      )

    %{}
    |> maybe_put(:cachedContent, opts[:cached_content])
    |> maybe_put(:systemInstruction, system_instruction)
    |> Map.put(:contents, contents)
    |> Map.merge(tools_data)
    |> maybe_put(:generationConfig, generation_config)
    |> maybe_put(:safetySettings, opts[:google_safety_settings])
    |> maybe_put(:labels, opts[:labels])
  end

  defp encode_embedding_body(model_name, input, opts) do
    text = input || opts[:text]
    model_id = opts[:id] || model_name

    build_embedding_body = fn t ->
      %{
        model: "models/#{model_id}",
        content: %{parts: [%{text: t}]}
      }
      |> maybe_put(:outputDimensionality, opts[:dimensions])
      |> maybe_put(:taskType, opts[:task_type])
    end

    case text do
      texts when is_list(texts) ->
        requests = Enum.map(texts, build_embedding_body)
        %{requests: requests}

      single_text when is_binary(single_text) ->
        build_embedding_body.(single_text)
    end
  end

  defp encode_object_body(model_name, input, opts) do
    {system_instruction, contents} =
      case resolve_context(input, opts) do
        %ReqLLM.Context{} = ctx ->
          messages = encode_context_messages_for_gemini(ctx, model_name)
          split_messages_for_gemini(messages, model_name)

        _other ->
          split_messages_for_gemini(opts[:messages] || [], model_name)
      end

    compiled_schema = Map.get(opts, :compiled_schema)

    if !compiled_schema do
      raise ArgumentError, "Missing :compiled_schema in request options for :object operation"
    end

    generation_config =
      %{responseMimeType: "application/json"}
      |> maybe_put(:candidateCount, candidate_count(model_name, %{}))
      |> maybe_put(:temperature, opts[:temperature])
      |> maybe_put(:maxOutputTokens, opts[:max_tokens])
      |> maybe_put(:topP, opts[:top_p])
      |> maybe_put(:topK, opts[:top_k])
      |> maybe_add_thinking_config(
        opts[:google_thinking_budget],
        opts[:google_thinking_level],
        false
      )
      |> put_schema_for_model(model_name, compiled_schema)

    %{}
    |> maybe_put(:cachedContent, opts[:cached_content])
    |> maybe_put(:systemInstruction, system_instruction)
    |> Map.put(:contents, contents)
    |> Map.merge(gemini_3_object_tools(model_name, opts))
    |> maybe_put(:generationConfig, generation_config)
    |> maybe_put(:safetySettings, opts[:google_safety_settings])
    |> maybe_put(:labels, opts[:labels])
  end

  defp gemini_3_object_tools(model_name, opts) do
    tools = opts[:tools]

    if gemini_3_or_later?(model_name) and is_list(tools) and tools != [] do
      %{
        tools: [
          %{functionDeclarations: Enum.map(tools, &ReqLLM.Tool.to_schema(&1, :google))}
        ]
      }
      |> maybe_put(:toolConfig, build_google_tool_config(opts[:tool_choice]))
    else
      %{}
    end
  end

  defp candidate_count(model, opts) do
    if gemini_3_or_later?(model), do: nil, else: opts[:google_candidate_count] || 1
  end

  defp enable_server_tool_history(%{functionCallingConfig: %{mode: "NONE"}} = tool_config),
    do: tool_config

  defp enable_server_tool_history(%{functionCallingConfig: %{mode: "AUTO"}}) do
    %{includeServerSideToolInvocations: true, functionCallingConfig: %{mode: "VALIDATED"}}
  end

  defp enable_server_tool_history(tool_config) do
    Map.put(tool_config || %{}, :includeServerSideToolInvocations, true)
  end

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

  defp normalize_opts_list(opts) when is_list(opts), do: opts
  defp normalize_opts_list(opts) when is_map(opts), do: Enum.to_list(opts)
  defp normalize_opts_list(_other), do: []

  defp build_opts_map(opts_list) do
    top_level = Map.new(opts_list)

    case Map.get(top_level, :provider_options) do
      provider_opts when is_list(provider_opts) ->
        Map.merge(Map.new(provider_opts), top_level)

      provider_opts when is_map(provider_opts) ->
        Map.merge(provider_opts, top_level)

      _other ->
        top_level
    end
  end

  defp extract_model_name(%LLMDB.Model{id: id}), do: id
  defp extract_model_name(name) when is_binary(name), do: name
  defp extract_model_name(_other), do: nil

  defp resolve_context(%ReqLLM.Context{} = ctx, _opts), do: ctx
  defp resolve_context(_input, opts), do: opts[:context]
end
