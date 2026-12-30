defmodule Plumbline.Api.ResponseTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Response do
    @function output_result: 2
    @function unwrap_object: 1
    @spec annotations(t()) :: [term()]
    @spec call_metadata(t()) :: call_metadata()
    @spec channel_items(t(), ReqLLM.Response.OutputItem.channel()) :: [
            ReqLLM.Response.OutputItem.t()
          ]
    @spec channels(t()) :: %{
            required(ReqLLM.Response.OutputItem.channel()) => [ReqLLM.Response.OutputItem.t()]
          }
    @spec classify(t()) :: classify_result()
    @spec decode_object(term(), ReqLLM.model_input(), keyword()) :: {:error, term()} | {:ok, t()}
    @spec decode_object_stream(term(), ReqLLM.model_input(), keyword()) ::
            {:error, term()} | {:ok, t()}
    @spec decode_response(term(), ReqLLM.model_input()) :: {:error, term()} | {:ok, t()}
    @spec files(t()) :: [ReqLLM.Message.ContentPart.t()]
    @spec finish_reason(t()) ::
            :cancelled
            | :content_filter
            | :error
            | :incomplete
            | :length
            | :stop
            | :tool_calls
            | :unknown
            | nil
    @spec generated_media(t()) :: [ReqLLM.Message.ContentPart.t()]
    @spec image(t()) :: ReqLLM.Message.ContentPart.t() | nil
    @spec image_data(t()) :: binary() | nil
    @spec image_url(t()) :: String.t() | nil
    @spec images(t()) :: [ReqLLM.Message.ContentPart.t()]
    @spec join_stream(t()) :: {:error, term()} | {:ok, t()}
    @spec object(t()) :: map() | nil
    @spec object_stream(t()) :: Enumerable.t()
    @spec ok?(t()) :: boolean()
    @spec output(t(), ReqLLM.Output.t()) :: term()
    @spec output_items(t()) :: [ReqLLM.Response.OutputItem.t()]
    @spec output_result(t(), ReqLLM.Output.t(), keyword()) :: ReqLLM.Output.Result.t()
    @spec provider_items(t()) :: [term()]
    @spec reasoning_tokens(t()) :: integer()
    @spec refusals(t()) :: [term()]
    @spec schema() :: Zoi.schema()
    @spec sources(t()) :: [term()]
    @spec text(t()) :: String.t() | nil
    @spec text_stream(t()) :: Enumerable.t()
    @spec thinking(t()) :: String.t() | nil
    @spec tool_calls(t()) :: [ReqLLM.ToolCall.t()]
    @spec unwrap_object(t(), keyword()) :: {:error, term()} | {:ok, list() | map()}
    @spec usage(t()) :: map() | nil
    @struct context: :required,
            error: :optional,
            finish_reason: :optional,
            id: :required,
            message: :optional,
            model: :required,
            object: :optional,
            provider_meta: :optional,
            stream: :optional,
            stream?: :optional,
            usage: :optional
    @type call_metadata() :: %{
            :response_id => String.t(),
            :model => String.t(),
            optional(:finish_reason) => atom(),
            optional(:usage) => map(),
            optional(:request_id) => String.t(),
            optional(:raw_finish_reason) => String.t() | atom(),
            optional(:warnings) => [String.t()],
            optional(:attempts) => non_neg_integer(),
            optional(:timings) => map(),
            optional(:provider_metadata) => map()
          }
    @type classify_result() :: %{
            type: :final_answer | :tool_calls,
            text: String.t(),
            thinking: String.t(),
            tool_calls: [map()],
            finish_reason:
              :cancelled
              | :content_filter
              | :error
              | :incomplete
              | :length
              | :stop
              | :tool_calls
              | :unknown
              | nil
          }
    @type t() :: %ReqLLM.Response{
            context: any(),
            error: any() | nil,
            finish_reason:
              :cancelled
              | :content_filter
              | :error
              | :incomplete
              | :length
              | :stop
              | :tool_calls
              | :unknown
              | nil
              | nil,
            id: binary(),
            message: any() | nil,
            model: binary(),
            object: map() | nil | nil,
            provider_meta: map(),
            stream: any() | nil,
            stream?: boolean(),
            usage: map() | nil | nil
          }
  end

  public_api ReqLLM.Response.OutputItem do
    @spec channel(t()) :: channel()
    @spec channels() :: [channel()]
    @spec schema() :: Zoi.schema()
    @struct data: :optional, metadata: :optional, type: :required
    @type channel() ::
            :annotations
            | :media
            | :message
            | :provider
            | :reasoning
            | :refusals
            | :sources
            | :tools
    @type t() :: %ReqLLM.Response.OutputItem{
            data: any() | nil,
            metadata: map(),
            type:
              :annotation
              | :file
              | :image
              | :image_url
              | :provider_item
              | :refusal
              | :source
              | :text
              | :thinking
              | :tool_call
              | :video_url
          }
  end

  public_api ReqLLM.Response.Stream do
    @spec join(Enumerable.t(), ReqLLM.Response.t()) ::
            {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec summarize(Enumerable.t()) :: summary()
    @type summary() :: %{
            text: String.t(),
            thinking: String.t(),
            content_parts: [ReqLLM.Message.ContentPart.t()],
            tool_calls: [map()],
            finish_reason: atom() | nil,
            usage: map() | nil
          }
  end
end
