defmodule ReqLLM.Provider.OpenAICompatReasoning do
  @moduledoc false

  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Response

  @deepseek_tool_call_regex ~r/<｜tool▁call▁begin｜>([^<]+)<｜tool▁sep｜>({[^}]+})<｜tool▁call▁end｜>/
  @deepseek_tool_calls_block_regex ~r/<｜tool▁calls▁begin｜>.*<｜tool▁calls▁end｜>/s
  @deepseek_tool_call_block_regex ~r/<｜tool▁call▁begin｜>.*?<｜tool▁call▁end｜>/s

  @spec translate_effort(keyword()) :: keyword()
  def translate_effort(opts) do
    {effort, opts} = Keyword.pop(opts, :reasoning_effort)
    opts = Keyword.delete(opts, :reasoning_token_budget)

    case effort do
      value when value in [nil, :default] ->
        opts

      value when value in [:none, :minimal, :low, :medium, :high, :xhigh] ->
        Keyword.put(opts, :reasoning_effort, Atom.to_string(value))

      other ->
        Keyword.put(opts, :reasoning_effort, other)
    end
  end

  @spec extract_deepseek_tool_calls(term()) :: {:ok, map()} | :no_tool_calls
  def extract_deepseek_tool_calls(%{"choices" => [first_choice | rest]} = body) do
    case first_choice do
      %{"message" => %{"reasoning" => reasoning} = message} when is_binary(reasoning) ->
        case parse_deepseek_tool_calls(reasoning) do
          [] ->
            :no_tool_calls

          tool_calls ->
            updated_message =
              message
              |> Map.put("tool_calls", tool_calls)
              |> Map.update("content", "", fn content ->
                if content == "", do: clean_reasoning_text(reasoning), else: content
              end)

            updated_choice = Map.put(first_choice, "message", updated_message)
            {:ok, Map.put(body, "choices", [updated_choice | rest])}
        end

      _other ->
        :no_tool_calls
    end
  end

  def extract_deepseek_tool_calls(_body), do: :no_tool_calls

  @spec apply_deepseek_tool_calls(term()) :: term()
  def apply_deepseek_tool_calls(body) do
    case extract_deepseek_tool_calls(body) do
      {:ok, updated_body} -> updated_body
      :no_tool_calls -> body
    end
  end

  @spec extract_reasoning_details(term(), keyword()) :: list() | nil
  def extract_reasoning_details(body, opts \\ [])

  def extract_reasoning_details(
        %{"choices" => [%{"message" => %{"reasoning_details" => details}} | _]},
        opts
      )
      when is_list(details) do
    require_maps? = Keyword.get(opts, :require_maps, true)

    if not require_maps? or Enum.all?(details, &is_map/1) do
      case Keyword.get(opts, :normalize) do
        nil ->
          details

        normalize_fn when is_function(normalize_fn, 2) ->
          details
          |> Enum.with_index()
          |> Enum.map(fn {raw, index} -> normalize_fn.(raw, index) end)
      end
    end
  end

  def extract_reasoning_details(_body, _opts), do: nil

  @spec strip_from_context(term()) :: term()
  def strip_from_context(%Context{} = context) do
    stripped_messages =
      context
      |> Context.to_list()
      |> Enum.map(fn
        %Message{} = message -> %{message | reasoning_details: nil}
        message -> message
      end)

    %{context | messages: stripped_messages}
  end

  def strip_from_context(other), do: other

  @spec strip_from_opts(keyword()) :: keyword()
  def strip_from_opts(opts) when is_list(opts) do
    case Keyword.fetch(opts, :context) do
      {:ok, %Context{} = context} ->
        Keyword.put(opts, :context, strip_from_context(context))

      _other ->
        opts
    end
  end

  @spec encode_in_messages(map(), term(), (term() -> term())) :: map()
  def encode_in_messages(body, %Context{} = context, encode_detail_fn)
      when is_map(body) and is_function(encode_detail_fn, 1) do
    update_messages(body, Context.to_list(context), &encode_message(&1, &2, encode_detail_fn))
  end

  def encode_in_messages(body, _context, _encode_detail_fn), do: body

  @spec attach_to_response(term(), list() | nil, keyword()) :: term()
  def attach_to_response(response, details, opts \\ [])

  def attach_to_response(response, nil, _opts), do: response

  def attach_to_response(%Response{message: nil} = response, _details, _opts), do: response

  def attach_to_response(%Response{message: message} = response, details, opts)
      when is_list(details) do
    if Keyword.get(opts, :ignore_empty, false) and details == [] do
      response
    else
      updated_message = Map.put(message, :reasoning_details, details)
      updated_context = attach_to_context(response.context, updated_message, details, opts)
      %{response | message: updated_message, context: updated_context}
    end
  end

  def attach_to_response(response, _details, _opts), do: response

  @spec attach_to_context(term(), Message.t(), list(), keyword()) :: term()
  def attach_to_context(context, message, details, opts \\ [])

  def attach_to_context(%Context{} = context, %Message{} = message, details, opts) do
    messages = Context.to_list(context)

    case messages do
      [] ->
        if Keyword.get(opts, :insert_when_empty, true) do
          %{context | messages: [message]}
        else
          context
        end

      _ ->
        {init, [last]} = Enum.split(messages, -1)

        if is_struct(last, Message) and last.role == message.role do
          %{context | messages: init ++ [Map.put(last, :reasoning_details, details)]}
        else
          context
        end
    end
  end

  def attach_to_context(context, _message, _details, _opts), do: context

  defp parse_deepseek_tool_calls(reasoning) do
    @deepseek_tool_call_regex
    |> Regex.scan(reasoning, capture: :all_but_first)
    |> Enum.with_index()
    |> Enum.map(fn {[name, args_json], index} ->
      %{
        "id" => "call_#{index}",
        "type" => "function",
        "function" => %{
          "name" => name,
          "arguments" => args_json
        }
      }
    end)
  end

  defp clean_reasoning_text(reasoning) do
    reasoning
    |> String.replace(@deepseek_tool_calls_block_regex, "")
    |> String.replace(@deepseek_tool_call_block_regex, "")
    |> String.trim()
  end

  @spec update_messages(map(), list(), (term(), term() -> term())) :: map()
  def update_messages(body, context, fun) do
    case body do
      %{messages: messages} when is_list(messages) ->
        %{body | messages: aligned_messages(messages, context, fun)}

      %{"messages" => messages} when is_list(messages) ->
        %{body | "messages" => aligned_messages(messages, context, fun)}

      _ ->
        body
    end
  end

  defp aligned_messages(messages, context, fun) when length(messages) == length(context),
    do: Enum.zip_with(messages, context, fun)

  defp aligned_messages(messages, _, _), do: messages

  defp encode_message(encoded_message, %Message{reasoning_details: details}, encode_detail_fn)
       when is_list(details) and details != [] do
    encoded_details =
      details
      |> Enum.map(encode_detail_fn)
      |> Enum.reject(&is_nil/1)

    put_encoded_reasoning_details(encoded_message, encoded_details)
  end

  defp encode_message(encoded_message, _context_message, _encode_detail_fn), do: encoded_message

  defp put_encoded_reasoning_details(message, []) when is_map(message) do
    message
    |> Map.delete(:reasoning_details)
    |> Map.delete("reasoning_details")
  end

  defp put_encoded_reasoning_details(%{} = message, details) do
    cond do
      Map.has_key?(message, :role) -> Map.put(message, :reasoning_details, details)
      Map.has_key?(message, "role") -> Map.put(message, "reasoning_details", details)
      true -> Map.put(message, :reasoning_details, details)
    end
  end
end
