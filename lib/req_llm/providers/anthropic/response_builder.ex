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
      {:ok,
       response |> ensure_non_empty_content() |> keep_content_blocks(blocks, response.message)}
    end
  end

  @doc false
  @spec build_buffered_response([ReqLLM.StreamChunk.t()], map(), keyword()) ::
          {:ok, ReqLLM.Response.t()} | {:error, term()}
  def build_buffered_response(chunks, metadata, opts) do
    {blocks, chunks} = take_content_blocks(chunks)

    with {:ok, response} <- DefaultBuilder.build_buffered_response(chunks, metadata, opts) do
      {:ok,
       response
       |> preserve_empty_message(chunks, opts)
       |> keep_content_blocks(blocks, response.message)}
    end
  end

  # Keep wire order for unedited messages that contain signed or redacted thinking.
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

  defp keep_content_blocks(%{message: %ReqLLM.Message{} = message} = response, blocks, original)
       when is_list(blocks) do
    metadata =
      (message.metadata || %{})
      |> Map.put(:anthropic_content_blocks, blocks)
      |> Map.put(
        :anthropic_content_snapshot,
        Map.take(message, [:content, :reasoning_details, :tool_calls])
      )

    kept = %{message | metadata: metadata}
    %{response | message: kept, context: replace_message(response.context, original, kept)}
  end

  defp keep_content_blocks(response, _blocks, _original), do: response

  # `Context.merge_response/3` appended the message to the context before it got the blocks.
  defp replace_message(%ReqLLM.Context{} = context, old, new) do
    messages = ReqLLM.Context.to_list(context)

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
