defmodule ReqLLM.Providers.Anthropic.ResponseBuilder do
  @moduledoc """
  Anthropic-specific ResponseBuilder implementation.

  Handles Anthropic's specific requirements:
  - Content blocks must be non-empty when tool_calls are present
  - Maps `tool_use` finish reason to `:tool_calls`

  This fixes bug #269 where streaming tool-call-only responses
  produced empty content blocks that Anthropic's API rejected.
  """

  @behaviour ReqLLM.Provider.ResponseBuilder

  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Provider.Defaults.ResponseBuilder, as: DefaultBuilder

  @impl true
  def build_response(chunks, metadata, opts) do
    {blocks, chunks} = take_content_blocks(chunks)

    with {:ok, response} <- DefaultBuilder.build_response(chunks, metadata, opts) do
      {:ok, response |> ensure_non_empty_content() |> keep_content_blocks(blocks)}
    end
  end

  @doc false
  @spec build_buffered_response([ReqLLM.StreamChunk.t()], map(), keyword()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def build_buffered_response(chunks, metadata, opts) do
    {blocks, chunks} = take_content_blocks(chunks)

    with {:ok, response} <- DefaultBuilder.build_buffered_response(chunks, metadata, opts) do
      {:ok, response |> preserve_empty_message(chunks, opts) |> keep_content_blocks(blocks)}
    end
  end

  # The turn's content blocks, in the order the API returned them (`Anthropic.Response` puts them
  # on a meta chunk). They stay on the message, under `:anthropic_content_blocks`, when the turn
  # holds a thinking block (else there is no chunk): `Anthropic.Context` sends such a message back with its blocks as
  # they came, since the API refuses a thinking block that moved. A caller that changes the
  # message's content or tool calls must drop the key, or the old blocks go back.
  defp take_content_blocks(chunks) do
    {meta, rest} =
      Enum.split_with(chunks, fn
        %ReqLLM.StreamChunk{type: :meta, metadata: %{anthropic_content_blocks: _}} -> true
        _chunk -> false
      end)

    case List.last(meta) do
      %ReqLLM.StreamChunk{metadata: %{anthropic_content_blocks: blocks}} -> {blocks, rest}
      nil -> {nil, rest}
    end
  end

  defp keep_content_blocks(%{message: %ReqLLM.Message{} = message} = response, blocks)
       when is_list(blocks) do
    kept = %{
      message
      | metadata: Map.put(message.metadata || %{}, :anthropic_content_blocks, blocks)
    }

    %{response | message: kept, context: replace_message(response.context, message, kept)}
  end

  defp keep_content_blocks(response, _blocks), do: response

  # `Context.merge_response/3` appended the message to the context before it got the blocks.
  defp replace_message(%ReqLLM.Context{messages: messages} = context, old, new) do
    case List.last(messages) do
      ^old -> %{context | messages: List.replace_at(messages, -1, new)}
      _other -> context
    end
  end

  defp replace_message(context, _old, _new), do: context

  defp ensure_non_empty_content(%{message: %{tool_calls: tc, content: []}} = response)
       when is_list(tc) and tc != [] do
    content = [ContentPart.text("")]
    put_in(response.message.content, content)
  end

  defp ensure_non_empty_content(response), do: response

  defp preserve_empty_message(response, chunks, opts) do
    if Enum.any?(chunks, &message_chunk?/1) do
      response
    else
      %{response | message: nil, context: Keyword.fetch!(opts, :context)}
    end
  end

  defp message_chunk?(%ReqLLM.StreamChunk{type: type})
       when type in [:content, :content_part, :thinking, :tool_call],
       do: true

  defp message_chunk?(_chunk), do: false
end
