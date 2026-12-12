defmodule ReqLLM.Providers.Zai.Shared do
  @moduledoc false

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Provider.Defaults
  alias ReqLLM.Provider.ObjectExtraction
  alias ReqLLM.Provider.Utils

  @spec provider_schema() :: keyword()
  def provider_schema do
    [
      thinking: [
        type: :map,
        doc:
          "Control thinking/reasoning mode. Set to %{type: \"disabled\"} to disable " <>
            "or %{type: \"enabled\"} to enable."
      ]
    ]
  end

  @spec prepare_request(module(), atom(), term(), term(), keyword()) ::
          {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_request(provider_module, operation, model_spec, input, opts) do
    default_timeout = default_receive_timeout(input, opts)

    opts =
      opts
      |> maybe_put_default_base_url(provider_module)
      |> Keyword.put_new(:receive_timeout, default_timeout)

    with {:ok, %Request{} = request} <-
           Defaults.prepare_request(provider_module, operation, model_spec, input, opts) do
      timeout = Request.get_option(request, :receive_timeout, default_timeout)

      updated_request =
        if is_nil(Request.get_option(request, :pool_timeout)) do
          Request.put_option(request, :pool_timeout, timeout)
        else
          request
        end

      {:ok, updated_request}
    end
  end

  @spec translate_options(atom(), LLMDB.Model.t(), keyword()) :: {keyword(), [String.t()]}
  def translate_options(_operation, _model, opts) do
    {translate_tool_choice(opts), []}
  end

  @spec build_body(atom(), LLMDB.Model.t(), term(), keyword()) :: map()
  def build_body(:embedding, %LLMDB.Model{} = model, input, opts) do
    encode_embedding_body(model, input, opts)
  end

  def build_body(_operation, %LLMDB.Model{} = model, input, opts) do
    encode_zai_chat_body(model, input, opts)
  end

  @spec decode_response(Request.t(), HTTPResponse.t(), atom()) ::
          {:ok, term()} | {:error, Exception.t()}
  def decode_response(
        %Request{} = req,
        %HTTPResponse{status: status} = resp,
        provider_id
      )
      when status in 200..299 do
    operation = Request.get_private(req, :operation) || Request.get_option(req, :operation)

    if operation == :embedding do
      {:ok, parsed_body_map(resp.body)}
    else
      decode_chat_response(req, resp, operation, provider_id)
    end
  end

  def decode_response(%Request{} = req, %HTTPResponse{} = resp, _provider_id) do
    Defaults.default_decode_response(req, resp)
  end

  @spec extract_usage(term(), LLMDB.Model.t() | nil) :: {:ok, map()} | {:error, term()}
  def extract_usage(%{"usage" => usage, "choices" => choices}, _model) do
    has_reasoning_content =
      Enum.any?(choices, fn choice ->
        case get_in(choice, ["message", "reasoning_content"]) do
          content when is_binary(content) and content != "" -> true
          _other -> false
        end
      end)

    completion_tokens = Map.get(usage, "completion_tokens", 0)
    prompt_tokens = Map.get(usage, "prompt_tokens", 0)
    total_tokens = Map.get(usage, "total_tokens", 0)

    cached_tokens =
      get_in(usage, ["prompt_tokens_details", "cached_tokens"]) ||
        Map.get(usage, "cached_tokens", 0)

    normalized_usage = %{
      input_tokens: prompt_tokens,
      output_tokens: completion_tokens,
      total_tokens: total_tokens,
      cached_tokens: cached_tokens,
      reasoning_tokens: if(has_reasoning_content, do: completion_tokens, else: 0)
    }

    {:ok, normalized_usage}
  end

  def extract_usage(%{"usage" => usage}, _model), do: {:ok, usage}
  def extract_usage(_body, _model), do: {:error, :no_usage}

  defp decode_chat_response(req, resp, operation, provider_id) do
    model =
      Request.get_private(req, :model) ||
        Request.get_private(req, :req_llm_model) ||
        %LLMDB.Model{id: Request.get_option(req, :model) || "unknown", provider: provider_id}

    body = parsed_body_map(resp.body)

    with {:ok, response} <- Defaults.decode_response_body_openai_format(body, model) do
      case extract_usage(body, model) do
        {:ok, normalized_usage} ->
          updated_response = %{response | usage: normalized_usage}

          final_response =
            case operation do
              :object -> extract_and_set_object(updated_response, req)
              _other -> updated_response
            end

          {:ok, merge_response_with_context(req, final_response)}

        {:error, _reason} ->
          {:ok, merge_response_with_context(req, response)}
      end
    end
  end

  defp maybe_put_default_base_url(opts, provider_module) do
    if base_url_configured?(provider_module.provider_id(), opts) do
      opts
    else
      Keyword.put(opts, :base_url, provider_module.default_base_url())
    end
  end

  defp default_receive_timeout(input, opts) do
    context =
      case input do
        %ReqLLM.Context{} = ctx -> ctx
        _other -> Keyword.get(opts, :context)
      end

    if is_map(context) and Map.get(context, :__thinking_mode__, false) do
      Application.get_env(:req_llm, :thinking_timeout, 300_000)
    else
      Application.get_env(:req_llm, :receive_timeout, 120_000)
    end
  end

  defp translate_tool_choice(opts) do
    case Keyword.get(opts, :tool_choice) do
      %{name: _name, type: _type} ->
        Keyword.put(opts, :tool_choice, "auto")

      %{type: "function", function: %{name: _name}} ->
        Keyword.put(opts, :tool_choice, "auto")

      _other ->
        opts
    end
  end

  defp base_url_configured?(provider_id, opts) do
    Keyword.has_key?(opts, :base_url) or
      Application.get_env(:req_llm, provider_id, []) |> Keyword.has_key?(:base_url)
  end

  defp parsed_body_map(body) do
    case Utils.ensure_parsed_body(body) do
      parsed when is_map(parsed) -> parsed
      _other -> %{}
    end
  end

  defp merge_response_with_context(req, response) do
    context = Request.get_private(req, :context) || Request.get_option(req, :context)

    case context do
      %ReqLLM.Context{messages: existing_messages} = ctx when is_list(existing_messages) ->
        new_message = response.message
        updated_context = %{ctx | messages: existing_messages ++ [new_message]}
        %{response | context: updated_context}

      _other ->
        response
    end
  end

  defp extract_and_set_object(response, req) do
    opts = Request.get_private(req, :options) || Map.to_list(req.options)
    provider_opts = opts[:provider_options] || []
    response_format = opts[:response_format] || provider_opts[:response_format]

    extracted_object =
      case response_format do
        %{type: "json_schema"} ->
          extract_from_json_schema_content(response, opts)

        %{"type" => "json_schema"} ->
          extract_from_json_schema_content(response, opts)

        _other ->
          ObjectExtraction.tool_call_object(response, opts, pick: :first)
      end

    %{response | object: extracted_object}
  end

  defp extract_from_json_schema_content(response, opts) do
    %ReqLLM.Message{content: content_parts} = response.message

    text_content =
      Enum.find_value(content_parts, fn
        %ReqLLM.Message.ContentPart{type: :text, text: text} when is_binary(text) -> text
        _other -> nil
      end)

    case text_content do
      nil ->
        nil

      json_string ->
        case ReqLLM.JSON.decode(json_string, opts) do
          {:ok, parsed_object} -> parsed_object
          {:error, _reason} -> nil
        end
    end
  end

  defp encode_zai_chat_body(%LLMDB.Model{} = model, input, opts) do
    model_name = model.provider_model_id || model.id

    context_data =
      case input || opts[:context] do
        %ReqLLM.Context{} = ctx ->
          encode_context_to_zai_format(ctx, model_name)

        _other ->
          %{messages: opts[:messages] || []}
      end

    body =
      %{model: model_name}
      |> Map.merge(context_data)
      |> add_basic_options(opts)
      |> Utils.maybe_put(:stream, opts[:stream])
      |> maybe_put_stream_options(opts[:stream])
      |> Utils.maybe_put(:max_tokens, opts[:max_tokens])
      |> maybe_put_tools(opts[:tools], opts[:tool_choice])

    provider_opts = opts[:provider_options] || []
    response_format = opts[:response_format] || provider_opts[:response_format]
    thinking = opts[:thinking] || provider_opts[:thinking]

    body
    |> maybe_put_map(:response_format, response_format)
    |> maybe_put_map(:thinking, thinking)
  end

  defp maybe_put_stream_options(body, true) do
    Map.put(body, :stream_options, %{include_usage: true})
  end

  defp maybe_put_stream_options(body, _stream), do: body

  defp maybe_put_tools(body, tools, tool_choice) when is_list(tools) and tools != [] do
    updated = Map.put(body, :tools, Enum.map(tools, &ReqLLM.Tool.to_schema(&1, :openai)))

    case tool_choice do
      nil -> updated
      choice -> Map.put(updated, :tool_choice, choice)
    end
  end

  defp maybe_put_tools(body, _tools, _tool_choice), do: body

  defp maybe_put_map(body, key, value) when is_map(value), do: Map.put(body, key, value)
  defp maybe_put_map(body, _key, _value), do: body

  defp encode_context_to_zai_format(%ReqLLM.Context{} = context, _model_name) do
    messages = ReqLLM.Context.to_list(context)

    %{
      messages: Enum.map(messages, &encode_zai_message/1)
    }
  end

  defp encode_zai_message(%ReqLLM.Message{
         role: r,
         content: c,
         tool_calls: tc,
         tool_call_id: tcid,
         name: name
       }) do
    {tool_call_parts, other_content} =
      c
      |> normalize_content_parts()
      |> Enum.split_with(&(content_part_type(&1) == :tool_call))

    encoded_content = encode_zai_content(other_content)

    base_message = %{
      role: to_string(r),
      content: encoded_content
    }

    base_message =
      tool_call_parts
      |> Enum.map(&encode_zai_tool_call/1)
      |> Enum.reject(&is_nil/1)
      |> case do
        [] -> base_message
        calls -> Map.put(base_message, :tool_calls, calls)
      end

    base_message =
      case tc do
        nil -> base_message
        [] -> base_message
        calls -> Map.put(base_message, :tool_calls, calls)
      end

    base_message
    |> maybe_add_field(:tool_call_id, tcid)
    |> maybe_add_field(:name, name)
  end

  defp maybe_add_field(message, _key, nil), do: message
  defp maybe_add_field(message, key, value), do: Map.put(message, key, value)

  defp normalize_content_parts(content) when is_list(content), do: content

  defp normalize_content_parts(content) when is_binary(content),
    do: [%{type: :text, text: content}]

  defp normalize_content_parts(_content), do: []

  defp content_part_type(%ReqLLM.Message.ContentPart{type: type}), do: type
  defp content_part_type(%{type: type}) when is_atom(type), do: type
  defp content_part_type(%{"type" => type}) when is_binary(type), do: normalize_content_type(type)
  defp content_part_type(_part), do: nil

  defp normalize_content_type("text"), do: :text
  defp normalize_content_type("thinking"), do: :thinking
  defp normalize_content_type("tool_call"), do: :tool_call
  defp normalize_content_type("image"), do: :image
  defp normalize_content_type("image_url"), do: :image_url
  defp normalize_content_type(_type), do: nil

  defp encode_zai_tool_call(part) when is_map(part) do
    id = fetch_first(part, [:tool_call_id, "tool_call_id", :id, "id"])
    name = fetch_first(part, [:tool_name, "tool_name", :name, "name"])
    input = fetch_first(part, [:input, "input", :arguments, "arguments"])

    if is_binary(id) and is_binary(name) do
      %{
        id: id,
        type: "function",
        function: %{
          name: name,
          arguments: encode_tool_call_arguments(input)
        }
      }
    else
      nil
    end
  end

  defp encode_zai_tool_call(_part), do: nil

  defp encode_tool_call_arguments(arguments) when is_binary(arguments), do: arguments
  defp encode_tool_call_arguments(arguments), do: Jason.encode!(arguments)

  defp fetch_first(map, keys) do
    Enum.find_value(keys, fn key -> Map.get(map, key) end)
  end

  defp encode_zai_content(content) when is_list(content) do
    content
    |> Enum.map(&encode_zai_content_part/1)
    |> maybe_flatten_single_text()
  end

  defp maybe_flatten_single_text([%{type: "text", text: text}]), do: text

  defp maybe_flatten_single_text(content) do
    filtered = Enum.reject(content, &is_nil/1)

    case filtered do
      [%{type: "text", text: text}] -> text
      _other -> filtered
    end
  end

  defp encode_zai_content_part(%ReqLLM.Message.ContentPart{type: :text, text: text})
       when is_binary(text) do
    %{type: "text", text: text}
  end

  defp encode_zai_content_part(%{type: :text, text: text}) when is_binary(text) do
    %{type: "text", text: text}
  end

  defp encode_zai_content_part(%{"type" => "text", "text" => text}) when is_binary(text) do
    %{type: "text", text: text}
  end

  defp encode_zai_content_part(%ReqLLM.Message.ContentPart{type: :thinking}), do: nil
  defp encode_zai_content_part(%{type: :thinking}), do: nil
  defp encode_zai_content_part(%{"type" => "thinking"}), do: nil

  defp encode_zai_content_part(%ReqLLM.Message.ContentPart{type: :tool_call}), do: nil
  defp encode_zai_content_part(%{type: :tool_call}), do: nil
  defp encode_zai_content_part(%{"type" => "tool_call"}), do: nil

  defp encode_zai_content_part(%ReqLLM.Message.ContentPart{
         type: :image,
         data: data,
         media_type: media_type
       }) do
    base64 = Base.encode64(data)

    %{
      type: "image_url",
      image_url: %{
        url: "data:#{media_type};base64,#{base64}"
      }
    }
  end

  defp encode_zai_content_part(%ReqLLM.Message.ContentPart{type: :image_url, url: url}) do
    %{type: "image_url", image_url: %{url: url}}
  end

  defp encode_zai_content_part(%{type: :image_url, url: url}) when is_binary(url) do
    %{type: "image_url", image_url: %{url: url}}
  end

  defp encode_zai_content_part(%{"type" => "image_url", "url" => url}) when is_binary(url) do
    %{type: "image_url", image_url: %{url: url}}
  end

  defp encode_zai_content_part(%{"type" => "image_url", "image_url" => %{"url" => url}})
       when is_binary(url) do
    %{type: "image_url", image_url: %{url: url}}
  end

  defp encode_zai_content_part(_part), do: nil

  defp encode_embedding_body(%LLMDB.Model{} = model, input, opts) do
    provider_opts = opts[:provider_options] || []

    %{model: model.provider_model_id || model.id, input: input || opts[:text]}
    |> Utils.maybe_put(:user, opts[:user])
    |> Utils.maybe_put(:dimensions, opts[:dimensions] || provider_opts[:dimensions])
    |> Utils.maybe_put(
      :encoding_format,
      opts[:encoding_format] || provider_opts[:encoding_format]
    )
  end

  defp add_basic_options(body, request_options) do
    body_options = [
      :temperature,
      :top_p,
      :frequency_penalty,
      :presence_penalty,
      :user,
      :seed,
      :stop
    ]

    Enum.reduce(body_options, body, fn key, acc ->
      Utils.maybe_put(acc, key, request_options[key])
    end)
  end
end
