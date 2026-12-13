defmodule ReqLLM.Provider.ObjectExtraction do
  @moduledoc false

  # Structured object extraction shared by provider decoders.
  #
  # `put_tool_call_object/2` sets `Response.object` from the arguments of the
  # first `structured_output` tool call, decoded with `ReqLLM.JSON.decode/2`
  # and the given options (for example `json_repair: false`). It returns `nil`
  # when no such tool call exists or its arguments do not decode. JSON text
  # content is not read.
  #
  # `tool_call_object/3` and `put_tool_call_object/3` take one named rule for
  # the providers whose extraction differs from that default:
  #
  #   * `pick: :first` (Z.AI) - the arguments of the first tool call of any
  #     name on the message, when they are a string; a message without that
  #     shape gives `nil`.
  #   * `text: :first_text_part` (native Anthropic JSON schema mode) - the
  #     first text part decoded as any JSON value; when there is no text part,
  #     no message, or the text does not decode, the default rule.
  #   * `text: :without_tool_calls` (xAI) - with no tool calls, the first text
  #     part with string text that decodes to a JSON object; with tool calls,
  #     the default rule.

  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response
  alias ReqLLM.ToolCall

  @structured_output_tool "structured_output"

  @type rule :: [pick: :first] | [text: :first_text_part | :without_tool_calls]

  @spec structured_arguments(list() | nil) :: term()
  def structured_arguments(tool_calls) when is_list(tool_calls) do
    Enum.find_value(tool_calls, &extract_structured_output_args/1)
  end

  def structured_arguments(_), do: nil

  defp extract_structured_output_args(%ToolCall{} = tc) do
    if ToolCall.matches_name?(tc, @structured_output_tool) do
      ToolCall.args_map(tc)
    end
  end

  defp extract_structured_output_args(%{name: @structured_output_tool, arguments: args})
       when is_map(args) do
    args
  end

  defp extract_structured_output_args(_), do: nil

  @doc false
  def put_formatted_object(response, opts, format, pick) do
    case format do
      %{type: "json_schema"} -> put_schema_object(response, opts)
      %{"type" => "json_schema"} -> put_schema_object(response, opts)
      _ when pick == :first -> put_tool_call_object(response, opts, pick: :first)
      _ -> put_tool_call_object(response, opts)
    end
  end

  defp put_schema_object(response, opts) do
    %Message{content: parts} = response.message

    text =
      Enum.find_value(parts, fn
        %ContentPart{type: :text, text: text} when is_binary(text) -> text
        _ -> nil
      end)

    object =
      with true <- is_binary(text),
           {:ok, value} <- ReqLLM.JSON.decode(text, opts) do
        value
      else
        _ -> nil
      end

    %{response | object: object}
  end

  @spec put_tool_call_object(Response.t(), keyword() | map()) :: Response.t()
  def put_tool_call_object(response, opts) do
    %{response | object: tool_call_object(response, opts)}
  end

  @spec put_tool_call_object(Response.t(), keyword() | map(), rule()) :: Response.t()
  def put_tool_call_object(response, opts, rule) do
    %{response | object: tool_call_object(response, opts, rule)}
  end

  @spec tool_call_object(Response.t(), keyword() | map()) :: term()
  def tool_call_object(response, opts) do
    response
    |> Response.tool_calls()
    |> ToolCall.find_args(@structured_output_tool, opts)
  end

  @spec tool_call_object(Response.t(), keyword() | map(), rule()) :: term()
  def tool_call_object(response, opts, pick: :first) do
    case response.message do
      %Message{tool_calls: [%ToolCall{function: %{arguments: args_json}} | _]}
      when is_binary(args_json) ->
        case ReqLLM.JSON.decode(args_json, opts) do
          {:ok, args} -> args
          {:error, _} -> nil
        end

      _ ->
        nil
    end
  end

  def tool_call_object(response, opts, text: :first_text_part) do
    case response.message do
      %Message{content: content} ->
        text_content =
          Enum.find(content, fn
            %ContentPart{type: :text} -> true
            _ -> false
          end)

        case text_content do
          %ContentPart{text: text} ->
            case ReqLLM.JSON.decode(text, opts) do
              {:ok, json} -> json
              _ -> tool_call_object(response, opts)
            end

          _ ->
            tool_call_object(response, opts)
        end

      _ ->
        tool_call_object(response, opts)
    end
  end

  def tool_call_object(response, opts, text: :without_tool_calls) do
    case Response.tool_calls(response) do
      [] ->
        json_object_from_text(response, opts)

      tool_calls ->
        ToolCall.find_args(tool_calls, @structured_output_tool, opts)
    end
  end

  defp json_object_from_text(response, opts) do
    %Message{content: content_parts} = response.message

    Enum.find_value(content_parts, fn
      %ContentPart{type: :text, text: text} when is_binary(text) ->
        json_object(text, opts)

      _ ->
        nil
    end)
  end

  @dialyzer {:nowarn_function, json_object: 2}
  @spec json_object(term(), keyword() | map()) :: map() | nil
  defp json_object(text, opts) when is_binary(text) do
    case ReqLLM.JSON.decode(text, opts) do
      {:ok, parsed_object} when is_map(parsed_object) -> parsed_object
      _ -> nil
    end
  end
end
