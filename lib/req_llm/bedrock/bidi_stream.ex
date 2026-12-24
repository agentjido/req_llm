defmodule ReqLLM.Bedrock.BidiStream do
  @moduledoc """
  Low-level client for AWS Bedrock `InvokeModelWithBidirectionalStream`
  (e.g. Amazon Nova Sonic speech-to-speech).

  Bidirectional streaming is HTTP/2 full-duplex: the client opens one request,
  streams SigV4 event-signed messages over time, and concurrently reads response
  event-stream messages back. This mirrors the shape of `ReqLLM.OpenAI.Realtime`
  (`connect`, `send_event`, `next_event`, `close`) but uses an internal Mint HTTP/2
  transport, since the WebSockex-based `WebSocketSession` cannot do HTTP/2.

  Each outbound event is framed as an AWS event-stream message whose payload is
  `{"bytes": "<base64 of the event JSON>"}` (the `BidirectionalInputPayloadPart`
  blob), wrapped in an outer signed message carrying `:date` and
  `:chunk-signature`, chained from the initial request's seed signature. Signing
  uses `AWSAuth.EventStream`. Inbound messages are decoded with the existing
  `ReqLLM.Providers.AmazonBedrock.AWSEventStream` parser.

  Reads and writes are independent: `next_event/2` parks asynchronously without
  blocking the session, so one process can stream audio via `send_event/2` while
  another consumes responses.
  """

  use GenServer

  alias ReqLLM.Providers.AmazonBedrock.AWSAuthAdapter
  alias ReqLLM.Providers.AmazonBedrock.AWSEventStream
  alias ReqLLM.Streaming.HTTP2DuplexSession, as: Session

  defstruct [
    :session,
    :secret_key,
    :region,
    :service,
    :prior_signature,
    buffer: <<>>,
    queue: :queue.new(),
    waiting: [],
    status: :open
  ]

  @type waiter :: %{
          from: GenServer.from(),
          monitor: reference(),
          timer: reference() | nil
        }

  @type status :: :open | :closed | {:error, term()}

  @type t :: %__MODULE__{
          session: Session.t() | nil,
          secret_key: String.t() | nil,
          region: String.t() | nil,
          service: String.t() | nil,
          prior_signature: String.t() | nil,
          buffer: binary(),
          queue: :queue.queue(map()),
          waiting: [waiter()],
          status: status()
        }

  defmodule Conn do
    @moduledoc "Handle to a running bidirectional Bedrock session."
    @enforce_keys [:pid, :model_id]
    defstruct [:pid, :model_id]
    @type t :: %__MODULE__{pid: pid(), model_id: String.t()}
  end

  @doc """
  Opens a bidirectional stream to `model_id` (e.g. `"amazon.nova-2-sonic-v1:0"`).

  Options:
    * `:credentials` - an `%AWSAuth.Credentials{}` (defaults to `AWSAuth.Credentials.from_env/0`)
    * `:region` - overrides the region from the credentials
    * `:connect_timeout` - ms to wait for the HTTP/2 request to open (default 15s)
  """
  @spec connect(String.t(), keyword()) :: {:ok, Conn.t()} | {:error, term()}
  def connect(model_id, opts \\ []) when is_binary(model_id) do
    AWSAuthAdapter.ensure_available!()

    with {:ok, pid} <- GenServer.start_link(__MODULE__, {model_id, opts}),
         :ok <- GenServer.call(pid, :await_connected, Keyword.get(opts, :connect_timeout, 15_000)) do
      {:ok, %Conn{pid: pid, model_id: model_id}}
    end
  end

  @doc "Encode, sign, and send one model input event (a JSON-serializable map)."
  @spec send_event(Conn.t(), map()) :: :ok | {:error, term()}
  def send_event(%Conn{pid: pid}, event) when is_map(event),
    do: GenServer.call(pid, {:send_event, event})

  @doc """
  Pull the next decoded inbound event. Returns `:halt` once the stream ends.

  The timeout can be a non-negative number of milliseconds or `:infinity`.
  A finite wait that expires returns `{:error, %ReqLLM.Error.API.Timeout{}}`.
  Later events remain available to the next caller.
  """
  @spec next_event(Conn.t(), timeout()) :: {:ok, map()} | :halt | {:error, term()}
  def next_event(%Conn{pid: pid}, timeout \\ 30_000),
    do: GenServer.call(pid, {:next_event, timeout}, :infinity)

  @doc "Signal end of the outbound stream (half-close the request body)."
  @spec done_sending(Conn.t()) :: :ok | {:error, term()}
  def done_sending(%Conn{pid: pid}), do: GenServer.call(pid, :done_sending)

  @doc "Transport status + HTTP response status (for diagnostics)."
  @spec info(Conn.t()) :: map()
  def info(%Conn{pid: pid}), do: GenServer.call(pid, :info)

  @spec close(Conn.t()) :: :ok
  def close(%Conn{pid: pid}), do: GenServer.call(pid, :close)

  # --- GenServer ---

  @impl GenServer
  @spec init({String.t(), keyword()}) :: {:ok, t()} | {:stop, term()}
  def init({model_id, opts}) do
    creds = Keyword.get(opts, :credentials) || AWSAuthAdapter.from_env()
    region = (opts[:region] || Map.get(creds, :region) || "us-east-1") |> String.downcase()
    service = "bedrock"
    host = "bedrock-runtime.#{region}.amazonaws.com"
    path = "/model/#{model_id}/invoke-with-bidirectional-stream"
    url = "https://#{host}#{path}"

    {headers, seed_sig} = sign_seed(creds, region, service, host, url)

    case Session.start_link("POST", url, headers, self()) do
      {:ok, session} ->
        {:ok,
         %__MODULE__{
           session: session,
           secret_key: Map.get(creds, :secret_access_key),
           region: region,
           service: service,
           prior_signature: seed_sig
         }}

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl GenServer
  @spec handle_call(term(), GenServer.from(), t()) ::
          {:reply, term(), t()} | {:noreply, t()} | {:stop, :normal, :ok, t()}
  def handle_call(:await_connected, _from, state),
    do: {:reply, Session.await_connected(state.session), state}

  def handle_call({:send_event, event}, _from, state) do
    {frame, sig} = build_signed_frame(state, event)

    case Session.send_data(state.session, frame) do
      :ok -> {:reply, :ok, %{state | prior_signature: sig}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:next_event, timeout}, from, state) do
    case :queue.out(state.queue) do
      {{:value, event}, queue} ->
        {:reply, {:ok, event}, %{state | queue: queue}}

      {:empty, _} ->
        case state.status do
          :closed -> {:reply, :halt, state}
          {:error, reason} -> {:reply, {:error, reason}, state}
          :open -> {:noreply, %{state | waiting: state.waiting ++ [new_waiter(from, timeout)]}}
        end
    end
  end

  def handle_call(:done_sending, _from, state),
    do: {:reply, Session.done_sending(state.session), state}

  def handle_call(:info, _from, state), do: {:reply, Session.info(state.session), state}

  def handle_call(:close, _from, state) do
    Session.close(state.session)
    {:stop, :normal, :ok, finish(state, :closed)}
  end

  # Inbound data pushed from the transport — decode and dispatch (never blocks sends).
  @impl GenServer
  @spec handle_info(term(), t()) :: {:noreply, t()}
  def handle_info({:http2_duplex, _pid, {:data, chunk}}, state) do
    {events, rest} = decode_inbound(state.buffer <> chunk)
    {:noreply, Enum.reduce(events, %{state | buffer: rest}, &dispatch(&2, &1))}
  end

  def handle_info({:http2_duplex, _pid, {:done, _status, _headers}}, state),
    do: {:noreply, finish(state, :closed)}

  def handle_info({:http2_duplex, _pid, {:error, reason}}, state),
    do: {:noreply, finish(state, {:error, reason})}

  def handle_info({:waiter_timeout, monitor, timeout}, state) do
    {expired, remaining} = Enum.split_with(state.waiting, &(&1.monitor == monitor))

    Enum.each(expired, fn waiter ->
      reply_waiter(
        waiter,
        {:error, ReqLLM.Error.API.Timeout.exception(kind: :receive, timeout: timeout)}
      )
    end)

    {:noreply, %{state | waiting: remaining}}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    {removed, remaining} = Enum.split_with(state.waiting, &(&1.monitor == monitor))
    Enum.each(removed, &cancel_waiter/1)
    {:noreply, %{state | waiting: remaining}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Hand a decoded event to a parked next_event caller, else queue it.
  defp dispatch(%{waiting: [waiter | rest]} = state, event) do
    cancel_waiter(waiter)
    state = %{state | waiting: rest}

    if Process.alive?(elem(waiter.from, 0)) do
      GenServer.reply(waiter.from, {:ok, event})
      state
    else
      dispatch(state, event)
    end
  end

  defp dispatch(state, event), do: %{state | queue: :queue.in(event, state.queue)}

  defp finish(state, status) do
    reply = if status == :closed, do: :halt, else: status
    Enum.each(state.waiting, &reply_waiter(&1, reply))
    %{state | waiting: [], status: status}
  end

  defp new_waiter(from, timeout) do
    monitor = Process.monitor(elem(from, 0))
    %{from: from, monitor: monitor, timer: waiter_timer(timeout, monitor)}
  end

  defp waiter_timer(:infinity, _monitor), do: nil

  defp waiter_timer(timeout, monitor),
    do: Process.send_after(self(), {:waiter_timeout, monitor, timeout}, timeout)

  defp cancel_waiter(waiter) do
    if waiter.timer, do: Process.cancel_timer(waiter.timer, async: true, info: false)
    Process.demonitor(waiter.monitor, [:flush])
  end

  defp reply_waiter(waiter, reply) do
    cancel_waiter(waiter)
    GenServer.reply(waiter.from, reply)
  end

  # --- AWS event-stream encoding (request side) ---

  # Two-layer signing: the inner application message (chunk headers + payload) is
  # wrapped in an outer signed message (:date + :chunk-signature), chained from
  # the prior signature. Returns {outer_frame, hex_signature}.
  defp build_signed_frame(state, event) do
    creds =
      AWSAuthAdapter.credentials_struct(secret_access_key: state.secret_key, region: state.region)

    AWSAuthAdapter.event_stream_sign_message(
      creds,
      state.service,
      state.prior_signature,
      build_inner(event),
      DateTime.utc_now()
    )
  end

  @doc false
  # Decode any complete inbound event-stream messages from `buffer`, returning
  # {decoded_events, remaining_buffer}. Exposed for testing.
  @spec decode_inbound(binary()) :: {[map()], binary()}
  def decode_inbound(buffer) do
    case AWSEventStream.parse_binary(buffer) do
      {:ok, events, tail} -> {events, tail}
      {:incomplete, data} -> {[], data}
      {:error, _reason} -> {[], buffer}
    end
  end

  @doc false
  # Inner application message: the Bedrock input chunk (union member "chunk").
  # The event JSON is the `bytes` blob of BidirectionalInputPayloadPart; under the
  # application/json payload codec that serializes as {"bytes": "<base64>"}.
  # Exposed for testing.
  @spec build_inner(map()) :: binary()
  def build_inner(event) do
    headers =
      AWSAuthAdapter.event_stream_encode_string_header(":content-type", "application/json") <>
        AWSAuthAdapter.event_stream_encode_string_header(":event-type", "chunk") <>
        AWSAuthAdapter.event_stream_encode_string_header(":message-type", "event")

    payload = Jason.encode!(%{"bytes" => Base.encode64(Jason.encode!(event))})
    AWSAuthAdapter.event_stream_encode_message(headers, payload)
  end

  @doc false
  # Seed signature: sign the initial request with the streaming-events content
  # hash; the resulting Authorization signature seeds the per-event chain. The
  # region is passed explicitly so the seed scope matches the host and the
  # per-event signatures even when it overrides the credential's region.
  # Returns {request_headers, seed_signature_hex}. Exposed for testing.
  @spec sign_seed(AWSAuthAdapter.credentials(), String.t(), String.t(), String.t(), String.t()) ::
          {[{String.t(), String.t()}], String.t()}
  def sign_seed(creds, region, service, host, url) do
    signed =
      AWSAuthAdapter.sign_authorization_header(
        creds,
        "POST",
        url,
        service,
        headers: %{"host" => host},
        payload: :streaming_events,
        region: region,
        return_format: :map
      )

    [_, sig] = Regex.run(~r/Signature=([0-9a-f]+)/, signed["authorization"])

    headers =
      signed
      |> Map.merge(%{
        "content-type" => "application/vnd.amazon.eventstream",
        "x-amzn-bedrock-accept" => "application/vnd.amazon.eventstream"
      })
      |> Enum.to_list()

    {headers, sig}
  end
end
