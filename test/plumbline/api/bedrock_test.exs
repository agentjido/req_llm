defmodule Plumbline.Api.BedrockTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Bedrock.BidiStream do
    @function child_spec: 1
    @function connect: 1
    @function next_event: 1
    @spec close(ReqLLM.Bedrock.BidiStream.Conn.t()) :: :ok
    @spec connect(String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Bedrock.BidiStream.Conn.t()}
    @spec done_sending(ReqLLM.Bedrock.BidiStream.Conn.t()) :: :ok | {:error, term()}
    @spec info(ReqLLM.Bedrock.BidiStream.Conn.t()) :: map()
    @spec next_event(ReqLLM.Bedrock.BidiStream.Conn.t(), timeout()) ::
            :halt | {:error, term()} | {:ok, map()}
    @spec send_event(ReqLLM.Bedrock.BidiStream.Conn.t(), map()) :: :ok | {:error, term()}
    @struct buffer: :optional,
            prior_signature: :optional,
            queue: :optional,
            region: :optional,
            secret_key: :optional,
            service: :optional,
            session: :optional,
            status: :optional,
            waiting: :optional
    @type status() :: :closed | :open | {:error, term()}
    @type t() :: %ReqLLM.Bedrock.BidiStream{
            buffer: binary(),
            prior_signature: String.t() | nil,
            queue: :queue.queue(map()),
            region: String.t() | nil,
            secret_key: String.t() | nil,
            service: String.t() | nil,
            session: ReqLLM.Streaming.HTTP2DuplexSession.t() | nil,
            status: status(),
            waiting: [waiter()]
          }
    @type waiter() :: %{from: GenServer.from(), monitor: reference(), timer: nil | reference()}
  end

  public_api ReqLLM.Bedrock.BidiStream.Conn do
    @struct model_id: :required, pid: :required
    @type t() :: %ReqLLM.Bedrock.BidiStream.Conn{model_id: String.t(), pid: pid()}
  end

  public_api ReqLLM.Bedrock.NovaSonic do
    @function audio_turn: 2
    @function next: 1
    @function send_audio: 2
    @function start: 0
    @function start: 1
    @function start_audio: 1
    @spec audio_turn(ReqLLM.Bedrock.NovaSonic.Session.t(), [binary()] | iodata(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Bedrock.NovaSonic.Session.t()}
    @spec close(ReqLLM.Bedrock.NovaSonic.Session.t()) :: :ok
    @spec end_audio(ReqLLM.Bedrock.NovaSonic.Session.t()) ::
            {:error, term()} | {:ok, ReqLLM.Bedrock.NovaSonic.Session.t()}
    @spec finish(ReqLLM.Bedrock.NovaSonic.Session.t()) :: :ok | {:error, term()}
    @spec next(ReqLLM.Bedrock.NovaSonic.Session.t(), non_neg_integer()) ::
            :halt | {:error, term()} | {:ok, map()} | {:ok, {String.t(), map()}}
    @spec send_audio(ReqLLM.Bedrock.NovaSonic.Session.t(), [binary()] | iodata(), keyword()) ::
            :ok | {:error, term()}
    @spec start(String.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Bedrock.NovaSonic.Session.t()}
    @spec start_audio(ReqLLM.Bedrock.NovaSonic.Session.t(), keyword()) ::
            {:error, term()} | {:ok, ReqLLM.Bedrock.NovaSonic.Session.t()}
    @type event() :: %{required(String.t()) => %{required(String.t()) => map()}}
  end

  public_api ReqLLM.Bedrock.NovaSonic.Session do
    @struct audio_content_name: :optional, conn: :required, prompt_name: :required
    @type t() :: %ReqLLM.Bedrock.NovaSonic.Session{
            audio_content_name: String.t() | nil,
            conn: term(),
            prompt_name: String.t()
          }
  end
end
