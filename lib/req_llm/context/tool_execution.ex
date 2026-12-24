defmodule ReqLLM.Context.ToolExecution do
  @moduledoc false

  alias ReqLLM.Context
  alias ReqLLM.ToolResult

  @spec execute_tool_call(ReqLLM.ToolCall.t() | map(), [ReqLLM.Tool.t()]) :: ReqLLM.Message.t()
  def execute_tool_call(tool_call, available_tools) do
    {name, id} = extract_tool_call_info(tool_call)

    case find_and_execute_tool(tool_call, available_tools) do
      {:ok, result} ->
        Context.tool_result_message(name, id, result)

      {:error, %ToolResult{} = result} ->
        result_message = Context.tool_result_message(name, id, result)

        %{
          result_message
          | metadata: Map.put(result_message.metadata, :is_error, true)
        }

      {:error, error} ->
        error_result = %{error: tool_error_message(error)}
        Context.tool_result_message(name, id, error_result, %{is_error: true})
    end
  end

  defp tool_error_message(%{state: :unknown, name: name}), do: "Tool #{name} not found"

  defp tool_error_message(%{state: state, error: nil})
       when state in [:provider_executed, :provider_native],
       do: "Tool call is #{state} and cannot be executed locally"

  defp tool_error_message(%{state: state, error: error}) when state in [:invalid, :unknown],
    do: tool_error_message(error)

  defp tool_error_message(error) when is_exception(error), do: Exception.message(error)

  defp tool_error_message(error) do
    case String.Chars.impl_for(error) do
      nil -> inspect(error)
      _impl -> to_string(error)
    end
  end

  defp extract_tool_call_info(%ReqLLM.ToolCall{id: id, function: %{name: name}}), do: {name, id}
  defp extract_tool_call_info(%{name: name, id: id}), do: {name, id}

  defp find_and_execute_tool(
         %ReqLLM.ToolCall{} = tool_call,
         available_tools
       ) do
    ReqLLM.ToolCall.execute(tool_call, available_tools)
  end

  defp find_and_execute_tool(
         %{id: id, name: name, arguments: args, metadata: metadata},
         available_tools
       )
       when is_map(metadata) do
    arguments = if is_binary(args), do: args, else: Jason.encode!(args)

    id
    |> ReqLLM.ToolCall.new(name, arguments)
    |> ReqLLM.ToolCall.put_metadata(metadata)
    |> ReqLLM.ToolCall.execute(available_tools)
  end

  defp find_and_execute_tool(%{name: name, arguments: args}, available_tools) do
    execute_tool_by_name(name, args, available_tools)
  end

  defp execute_tool_by_name(name, args, available_tools) do
    case Enum.find(available_tools, fn tool -> tool.name == name end) do
      nil ->
        {:error, "Tool #{name} not found"}

      tool ->
        ReqLLM.Tool.execute(tool, args)
    end
  end
end
