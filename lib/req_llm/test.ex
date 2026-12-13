defmodule ReqLLM.Test do
  @moduledoc """
  Offline HTTP adapters for application tests. Pass the returned function in
  `http_options: [adapter: adapter]`. No server or global configuration is required.

      adapter = ReqLLM.Test.response(status: 200, body: raw_json)
      opts = [api_key: "offline", http_options: [adapter: ReqLLM.Test.capture(adapter)]]
      {:ok, response} = ReqLLM.generate_text(model, "Hello", opts)
      assert_receive {:req_llm_request, request}

  Captured requests can contain headers, credentials and prompts. Use test data only.
  """

  alias ReqLLM.HTTP.Response

  @type buffered :: (ReqLLM.HTTP.Request.t() -> {:ok, Response.t()} | {:error, term()})
  @type streaming :: (ReqLLM.HTTP.Request.t(), term(), (term(), term() -> term()) ->
                        {:ok, term()} | {:error, term(), term()})
  @type adapter :: buffered() | streaming()

  @doc "Returns a buffered adapter that replies with the given HTTP response."
  @spec response(keyword() | map()) :: buffered()
  def response(attrs) do
    response = Response.new(attrs)
    fn _request -> {:ok, response} end
  end

  @doc "Returns a buffered adapter that fails with the given transport error."
  @spec error(term()) :: buffered()
  def error(reason), do: fn _request -> {:error, reason} end

  @doc """
  Emits raw wire chunks in order. An `{:error, reason}` entry ends the stream.
  The default status is 200 and the default content type is `text/event-stream`.
  """
  @spec stream([binary() | {:error, term()}], keyword()) :: streaming()
  def stream(chunks, opts \\ []) when is_list(chunks) do
    opts = Keyword.validate!(opts, status: 200, headers: [{"content-type", "text/event-stream"}])

    fn _request, state, emit ->
      state = emit.({:status, opts[:status]}, state)
      state = emit.({:headers, opts[:headers]}, state)

      Enum.reduce_while(chunks, {:ok, state}, fn
        {:error, reason}, {:ok, current} ->
          {:halt, {:error, reason, current}}

        chunk, {:ok, current} when is_binary(chunk) ->
          {:cont, {:ok, emit.({:data, chunk}, current)}}
      end)
    end
  end

  @doc "Sends each request to the recipient before the adapter runs. Defaults to the calling process."
  @spec capture(adapter(), pid()) :: adapter()
  def capture(adapter, recipient \\ self()) when is_pid(recipient) do
    wrap(adapter, fn request ->
      send(recipient, {:req_llm_request, request})
      adapter
    end)
  end

  @doc """
  Uses one adapter per attempt, including retries. All adapters must have the
  same arity. Tasks share the order of this sequence. An extra attempt raises.
  """
  @spec sequence([adapter()]) :: adapter()
  def sequence(adapters) do
    unless adapters != [] and
             (Enum.all?(adapters, &is_function(&1, 1)) or Enum.all?(adapters, &is_function(&1, 3))) do
      raise ArgumentError, "provide at least one adapter and use the same arity for all adapters"
    end

    queue = List.to_tuple(adapters)
    counter = :atomics.new(1, [])

    wrap(hd(adapters), fn _ ->
      index = :atomics.add_get(counter, 1, 1)
      if index > tuple_size(queue), do: raise("ReqLLM.Test sequence exhausted")
      elem(queue, index - 1)
    end)
  end

  defp wrap(adapter, next) when is_function(adapter, 1),
    do: fn request -> next.(request).(request) end

  defp wrap(adapter, next) when is_function(adapter, 3),
    do: fn request, state, emit -> next.(request).(request, state, emit) end
end
