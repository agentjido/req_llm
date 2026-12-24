defmodule Plumbline.Api.StreamingTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Streaming do
    @function start_stream: 3
    @spec start_stream(module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.StreamResponse.t()}
  end

  public_api ReqLLM.Streaming.FinchClient do
    @function start_stream: 5
    @spec start_stream(module(), LLMDB.Model.t(), ReqLLM.Context.t(), keyword(), pid(), atom()) ::
            {:error, term()} | {:ok, pid(), ReqLLM.Streaming.Fixtures.HTTPContext.t(), any()}
  end

  public_api ReqLLM.Streaming.Fixtures.HTTPContext do
    @spec from_finch_request(Finch.Request.t()) :: t()
    @spec new(
            String.t(),
            :delete | :get | :head | :options | :patch | :post | :put | :unknown,
            map()
          ) ::
            t()
    @spec update_response(t(), integer(), map()) :: t()
    @struct method: :optional,
            req_headers: :optional,
            resp_headers: :optional,
            status: :optional,
            url: :optional
    @type t() :: %ReqLLM.Streaming.Fixtures.HTTPContext{
            method: :delete | :get | :head | :options | :patch | :post | :put | :unknown,
            req_headers: map(),
            resp_headers: map() | nil,
            status: integer() | nil,
            url: String.t()
          }
  end

  public_api ReqLLM.Streaming.Retry do
    @function stream: 5
    @spec stream(Finch.Request.t(), atom(), callback_acc(), callback(), keyword(), stream_fun()) ::
            {:error, term(), callback_acc()} | {:ok, callback_acc()}
    @type callback() :: (term(), callback_acc() -> callback_acc())
    @type callback_acc() :: term()
    @type stream_fun() :: (Finch.Request.t(),
                           atom(),
                           term(),
                           (term(), term() -> term()),
                           keyword() ->
                             {:error, term(), term()} | {:ok, term()})
  end

  public_api ReqLLM.Streaming.SSE do
    @spec accumulate_and_parse(binary(), binary() | parser_state()) :: {[map()], parser_state()}
    @spec flush(parser_state() | term()) :: {[map()], parser_state() | term()}
    @spec parse_sse_binary(binary()) :: [map()]
    @spec parse_sse_stream(Enumerable.t()) :: Enumerable.t()
    @spec process_sse_event(map()) :: map() | nil
    @type parser_state() ::
            %ServerSentEvents.Parser{event: term(), key: term(), phase: term(), value: term()}
            | nil
  end
end
