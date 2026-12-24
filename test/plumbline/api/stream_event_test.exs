defmodule Plumbline.Api.StreamEventTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.StreamEvent do
    @function new: 1
    @function new: 2
    @spec new(event_type(), term(), map()) :: t()
    @spec output?(t()) :: boolean()
    @spec schema() :: Zoi.schema()
    @spec terminal?(t()) :: boolean()
    @spec types() :: [event_type()]
    @struct data: :optional, metadata: :optional, type: :required
    @type event_type() ::
            :cancelled
            | :error
            | :file
            | :finish
            | :output_item
            | :provider_event
            | :reasoning_delta
            | :source
            | :start
            | :text_delta
            | :tool_call
            | :tool_call_delta
            | :tool_call_start
            | :tool_result
            | :usage
            | :warning
    @type t() :: %ReqLLM.StreamEvent{data: term(), metadata: map(), type: event_type()}
  end
end
