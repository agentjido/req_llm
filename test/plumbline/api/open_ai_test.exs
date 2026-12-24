defmodule Plumbline.Api.OpenAiTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.OpenAI.Realtime do
    @function connect: 0
    @function connect: 1
    @function next_event: 1
    @function project_event: 1
    @function response_create: 1
    @spec close(ReqLLM.OpenAI.Realtime.Session.t()) :: :ok
    @spec connect(ReqLLM.model_input() | String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.OpenAI.Realtime.Session.t()}
    @spec next_event(ReqLLM.OpenAI.Realtime.Session.t(), timeout()) ::
            :halt | {:error, term()} | {:ok, map()}
    @spec next_projected_event(ReqLLM.OpenAI.Realtime.Session.t()) ::
            :halt | {:error, term()} | {:ok, ReqLLM.OpenAI.Realtime.Event.t()}
    @spec next_projected_event(ReqLLM.OpenAI.Realtime.Session.t(), keyword() | timeout()) ::
            :halt | {:error, term()} | {:ok, ReqLLM.OpenAI.Realtime.Event.t()}
    @spec next_projected_event(ReqLLM.OpenAI.Realtime.Session.t(), non_neg_integer(), keyword()) ::
            :halt | {:error, term()} | {:ok, ReqLLM.OpenAI.Realtime.Event.t()}
    @spec project_event(map(), keyword()) :: ReqLLM.OpenAI.Realtime.Event.t()
    @spec response_create(ReqLLM.OpenAI.Realtime.Session.t(), map()) :: :ok | {:error, term()}
    @spec send_event(ReqLLM.OpenAI.Realtime.Session.t(), map()) :: :ok | {:error, term()}
    @spec session_update(ReqLLM.OpenAI.Realtime.Session.t(), map()) :: :ok | {:error, term()}
  end

  public_api ReqLLM.OpenAI.Realtime.Event do
    @spec portable?(t()) :: boolean()
    @spec terminal?(t()) :: boolean()
    @struct native: :required, stream_events: :required, type: :required
    @type t() :: %ReqLLM.OpenAI.Realtime.Event{
            native: map(),
            stream_events: [ReqLLM.StreamEvent.t()],
            type: String.t() | nil
          }
  end

  public_api ReqLLM.OpenAI.Realtime.Session do
    @struct model: :required, pid: :required
    @type t() :: %ReqLLM.OpenAI.Realtime.Session{model: LLMDB.Model.t(), pid: pid()}
  end

  public_api ReqLLM.OpenAI.Responses do
    @function connect: 1
    @function next_event: 1
    @spec close(ReqLLM.OpenAI.Responses.Session.t()) :: :ok
    @spec connect(ReqLLM.model_input(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.OpenAI.Responses.Session.t()}
    @spec next_event(ReqLLM.OpenAI.Responses.Session.t(), timeout()) ::
            :halt | {:error, term()} | {:ok, map()}
    @spec response_create(ReqLLM.OpenAI.Responses.Session.t(), map()) :: :ok | {:error, term()}
    @spec steer(ReqLLM.OpenAI.Responses.Session.t(), String.t(), String.t() | [map()]) ::
            :ok | {:error, term()}
    @spec with_reasoning_effort(ReqLLM.Message.t(), String.t() | atom()) :: ReqLLM.Message.t()
  end

  public_api ReqLLM.OpenAI.Responses.Background do
    @function cancel: 1
    @function retrieve: 1
    @function submit: 2
    @spec cancel(String.t(), keyword()) :: {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec retrieve(String.t(), keyword()) :: {:error, term()} | {:ok, ReqLLM.Response.t()}
    @spec submit(ReqLLM.model_input(), ReqLLM.Context.prompt(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Response.t()}
  end

  public_api ReqLLM.OpenAI.Responses.Session do
    @struct model: :required, pid: :required
    @type t() :: %ReqLLM.OpenAI.Responses.Session{model: LLMDB.Model.t(), pid: pid()}
  end
end
