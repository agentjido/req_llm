defmodule ReqLLM.HTTP.Test do
  @moduledoc """
  Async-safe, zero-dependency HTTP stubbing and expectation harness for `ReqLLM.HTTP.Client`.

  Backed by a named `GenServer` and ETS tables with `$callers`, `$ancestors`, and explicit
  `allow/3` ownership resolution. Stubs and expectations are automatically isolated per test
  process under `async: true` and cleaned up when owning processes exit.
  """

  use GenServer

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response

  @entries_table :req_llm_http_test_entries
  @allowances_table :req_llm_http_test_allowances

  @typedoc "Arbitrary stub or mock identifier."
  @type name() :: term()

  @typedoc "HTTP header list."
  @type headers() :: [{String.t(), String.t()}]

  @typedoc "SSE response tuple consumed by `stream/4` and `request/2`."
  @type sse_response() :: {:sse, non_neg_integer(), headers(), Enumerable.t() | binary()}

  @typedoc "Supported return values from a stub or expectation callback."
  @type stub_result() ::
          {:ok, Response.t()}
          | Response.t()
          | sse_response()
          | {:error, term()}
          | Exception.t()

  @typedoc "1-arity request handler callback."
  @type handler() :: (Request.t() -> stub_result())

  @typedoc "Finch-compatible streaming event passed to `stream/4` callbacks."
  @type stream_event() ::
          {:status, non_neg_integer()}
          | {:headers, headers()}
          | {:data, binary()}
          | {:trailers, headers()}

  defmodule State do
    @moduledoc false
    defstruct monitors: %{}, manual_hooks: %{}
  end

  @doc """
  Starts the `ReqLLM.HTTP.Test` ownership server and named ETS tables.

  Idempotent: returns `{:ok, existing_pid}` if already started.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) when is_list(opts) do
    case GenServer.start_link(__MODULE__, opts, name: __MODULE__) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  @doc false
  @spec entries_table() :: atom()
  def entries_table, do: @entries_table

  @doc false
  @spec allowances_table() :: atom()
  def allowances_table, do: @allowances_table

  @doc """
  Registers a 1-arity request stub under `name` for the calling test process.

  Stubs handle an unlimited number of requests and act as the fallback after any
  registered `expect/3` handlers for `name` have been consumed.
  """
  @spec stub(name(), handler()) :: :ok
  def stub(name, fun) when is_function(fun, 1) do
    GenServer.call(__MODULE__, {:stub, self(), name, fun})
  end

  @doc """
  Queues `count` ordered request expectations under `name` for the calling test process.

  Expectations are consumed in FIFO order before falling back to any `stub/2` configured
  for `name`. If all expectations are consumed and no `stub/2` exists, any additional
  request raises `ExUnit.AssertionError`.
  """
  @spec expect(name(), handler()) :: :ok
  @spec expect(name(), pos_integer(), handler()) :: :ok
  def expect(name, count \\ 1, fun)
      when is_integer(count) and count > 0 and is_function(fun, 1) do
    GenServer.call(__MODULE__, {:expect, self(), name, count, fun})
  end

  @doc """
  Allows `allowed_pid` (or a 0-arity PID resolver function) to use stubs and expectations
  owned by `owner_pid` under `name`.
  """
  @spec allow(name(), pid(), pid() | (-> pid() | nil)) :: :ok
  def allow(name, owner_pid, allowed_pid)
      when is_pid(owner_pid) and (is_pid(allowed_pid) or is_function(allowed_pid, 0)) do
    GenServer.call(__MODULE__, {:allow, name, owner_pid, allowed_pid})
  end

  @doc """
  Verifies that all expectations registered by the calling process (for `name`, or `:all`)
  have been satisfied. Raises `ExUnit.AssertionError` if pending expectations remain.
  """
  @spec verify!() :: :ok
  @spec verify!(name()) :: :ok
  def verify!(name \\ :all) do
    verify_owner!(self(), normalize_scope(name))
  end

  @doc """
  Registers an `ExUnit.Callbacks.on_exit/2` hook verifying that expectations owned by
  the calling test process were satisfied before the test exited.

  Can be called directly (`ReqLLM.HTTP.Test.verify_on_exit!()` or `verify_on_exit!(MyStub)`)
  or used as an ExUnit setup callback (`setup {ReqLLM.HTTP.Test, :verify_on_exit!}`).
  """
  @spec verify_on_exit!() :: :ok
  @spec verify_on_exit!(term()) :: :ok
  def verify_on_exit!(name_or_context \\ :all) do
    owner_pid = self()
    scope = normalize_on_exit_scope(name_or_context)
    :ok = GenServer.call(__MODULE__, {:register_on_exit, owner_pid, scope})

    ExUnit.Callbacks.on_exit({__MODULE__, scope}, fn ->
      run_on_exit_verification(owner_pid, scope)
    end)
  end

  @doc """
  Builds a JSON buffered response tuple `{:ok, %ReqLLM.HTTP.Response{}}`.

  Supports `json(data)`, `json(status, data)`, `json(data, headers)`, `json(data, status)`,
  and `json(status, data, headers)`.
  """
  @spec json(term()) :: {:ok, Response.t()}
  def json(data) do
    build_json_response(200, data, [])
  end

  @spec json(term(), term()) :: {:ok, Response.t()}
  def json(status, data) when is_integer(status) and status >= 100 do
    build_json_response(status, data, [])
  end

  def json(data, headers) when is_list(headers) do
    build_json_response(200, data, headers)
  end

  def json(data, status) when is_integer(status) and status >= 100 do
    build_json_response(status, data, [])
  end

  @spec json(term(), term(), headers()) :: {:ok, Response.t()}
  def json(status, data, headers)
      when is_integer(status) and status >= 100 and is_list(headers) do
    build_json_response(status, data, headers)
  end

  def json(data, status, headers)
      when not is_integer(data) and is_integer(status) and status >= 100 and is_list(headers) do
    build_json_response(status, data, headers)
  end

  @doc """
  Builds a plain-text buffered response tuple `{:ok, %ReqLLM.HTTP.Response{}}`.

  Supports `text(body)`, `text(status, body)`, `text(body, headers)`, `text(body, status)`,
  and `text(status, body, headers)`.
  """
  @spec text(iodata()) :: {:ok, Response.t()}
  def text(body) when is_binary(body) or is_list(body) do
    build_text_response(200, body, [])
  end

  @spec text(non_neg_integer() | iodata(), iodata() | headers() | non_neg_integer()) ::
          {:ok, Response.t()}
  def text(status, body)
      when is_integer(status) and status >= 100 and (is_binary(body) or is_list(body)) do
    build_text_response(status, body, [])
  end

  def text(body, headers)
      when (is_binary(body) or is_list(body)) and is_list(headers) do
    build_text_response(200, body, headers)
  end

  def text(body, status)
      when (is_binary(body) or is_list(body)) and is_integer(status) and status >= 100 do
    build_text_response(status, body, [])
  end

  @spec text(non_neg_integer() | iodata(), iodata() | non_neg_integer(), headers()) ::
          {:ok, Response.t()}
  def text(status, body, headers)
      when is_integer(status) and status >= 100 and (is_binary(body) or is_list(body)) and
             is_list(headers) do
    build_text_response(status, body, headers)
  end

  def text(body, status, headers)
      when (is_binary(body) or is_list(body)) and is_integer(status) and status >= 100 and
             is_list(headers) do
    build_text_response(status, body, headers)
  end

  @doc """
  Builds a binary response tuple `{:ok, %ReqLLM.HTTP.Response{}}` with an explicit content type.
  """
  @spec binary(iodata(), String.t()) :: {:ok, Response.t()}
  def binary(body, content_type)
      when (is_binary(body) or is_list(body)) and is_binary(content_type) do
    build_binary_response(200, body, content_type, [])
  end

  @spec binary(non_neg_integer() | iodata(), iodata() | String.t(), String.t() | headers()) ::
          {:ok, Response.t()}
  def binary(status, body, content_type)
      when is_integer(status) and status >= 100 and (is_binary(body) or is_list(body)) and
             is_binary(content_type) do
    build_binary_response(status, body, content_type, [])
  end

  def binary(body, content_type, headers)
      when (is_binary(body) or is_list(body)) and is_binary(content_type) and is_list(headers) do
    build_binary_response(200, body, content_type, headers)
  end

  @spec binary(non_neg_integer(), iodata(), String.t(), headers()) :: {:ok, Response.t()}
  def binary(status, body, content_type, headers)
      when is_integer(status) and status >= 100 and (is_binary(body) or is_list(body)) and
             is_binary(content_type) and is_list(headers) do
    build_binary_response(status, body, content_type, headers)
  end

  @doc """
  Builds a streaming SSE response tuple `{:sse, status, headers, chunks}`.
  """
  @spec sse(Enumerable.t() | binary()) :: sse_response()
  @spec sse(Enumerable.t() | binary(), non_neg_integer()) :: sse_response()
  @spec sse(Enumerable.t() | binary(), non_neg_integer(), headers()) :: sse_response()
  def sse(chunks, status \\ 200, headers \\ [])
      when is_integer(status) and status >= 100 and is_list(headers) do
    {:sse, status, put_default_content_type(headers, "text/event-stream"), chunks}
  end

  @doc """
  Builds a simulated Mint transport error `{:error, %Mint.TransportError{reason: reason}}`.
  """
  @spec transport_error(term()) :: {:error, Mint.TransportError.t()}
  def transport_error(reason) do
    {:error, %Mint.TransportError{reason: reason}}
  end

  @doc """
  Executes a buffered request against the stub or expectation registered under `name`.
  """
  @spec request(Request.t(), name()) :: {:ok, Response.t()} | {:error, term()}
  def request(%Request{} = req, name) do
    handler = checkout_handler!(req, name)

    case handler.(req) do
      {:ok, %Response{} = response} ->
        {:ok, response}

      %Response{} = response ->
        {:ok, response}

      {:sse, status, headers, chunks} ->
        body =
          chunks
          |> normalize_chunks()
          |> Enum.map(&encode_chunk/1)
          |> IO.iodata_to_binary()

        {:ok, Response.new(status: status, headers: headers, body: body, raw_body: body)}

      {:error, reason} ->
        {:error, reason}

      %{__exception__: true} = exception ->
        {:error, exception}

      other ->
        message =
          "invalid response from ReqLLM.HTTP.Test handler for #{inspect(name)}: " <>
            inspect(other)

        raise ArgumentError, message
    end
  end

  @doc """
  Executes a streaming request against the stub or expectation registered under `name`.
  """
  @spec stream(Request.t(), name(), acc, (stream_event(), acc -> acc)) ::
          {:ok, acc} | {:error, term()}
        when acc: var
  def stream(%Request{} = req, name, acc, fun) when is_function(fun, 2) do
    handler = checkout_handler!(req, name)

    case handler.(req) do
      {:sse, status, headers, chunks} ->
        acc = fun.({:status, status}, acc)
        acc = fun.({:headers, headers}, acc)

        final_acc =
          chunks
          |> normalize_chunks()
          |> Enum.reduce(acc, fn chunk, current_acc ->
            fun.({:data, encode_chunk(chunk)}, current_acc)
          end)

        {:ok, final_acc}

      {:ok, %Response{} = response} ->
        deliver_buffered_as_stream(response, acc, fun)

      %Response{} = response ->
        deliver_buffered_as_stream(response, acc, fun)

      {:error, reason} ->
        {:error, reason}

      %{__exception__: true} = exception ->
        {:error, exception}

      other ->
        message =
          "invalid stream response from ReqLLM.HTTP.Test handler for #{inspect(name)}: " <>
            inspect(other)

        raise ArgumentError, message
    end
  end

  @impl true
  def init(_opts) do
    ensure_table(@entries_table)
    ensure_table(@allowances_table)
    {:ok, %State{}}
  end

  @impl true
  def handle_call({:stub, owner_pid, name, fun}, _from, state) do
    state = ensure_monitored(state, owner_pid)

    updated =
      case :ets.lookup(@entries_table, {owner_pid, name}) do
        [{{^owner_pid, ^name}, entry}] ->
          %{entry | stub: fun}

        [] ->
          %{stub: fun, expectations: [], had_expectations?: false}
      end

    :ets.insert(@entries_table, {{owner_pid, name}, updated})
    {:reply, :ok, state}
  end

  def handle_call({:expect, owner_pid, name, count, fun}, _from, state) do
    state = ensure_monitored(state, owner_pid)
    added = List.duplicate(fun, count)

    updated =
      case :ets.lookup(@entries_table, {owner_pid, name}) do
        [{{^owner_pid, ^name}, entry}] ->
          %{entry | expectations: entry.expectations ++ added, had_expectations?: true}

        [] ->
          %{stub: nil, expectations: added, had_expectations?: true}
      end

    :ets.insert(@entries_table, {{owner_pid, name}, updated})
    {:reply, :ok, state}
  end

  def handle_call({:allow, name, owner_pid, allowed_pid}, _from, state)
      when is_pid(allowed_pid) do
    ultimate_owner = resolve_allowed_owner(owner_pid, name)

    state =
      state
      |> ensure_monitored(ultimate_owner)
      |> ensure_monitored(allowed_pid)

    :ets.insert(@allowances_table, {{allowed_pid, name}, ultimate_owner})
    {:reply, :ok, state}
  end

  def handle_call({:allow, name, owner_pid, allowed_fun}, _from, state)
      when is_function(allowed_fun, 0) do
    ultimate_owner = resolve_allowed_owner(owner_pid, name)
    state = ensure_monitored(state, ultimate_owner)
    :ets.insert(@allowances_table, {{:lazy, make_ref()}, name, ultimate_owner, allowed_fun})
    {:reply, :ok, state}
  end

  def handle_call({:checkout, name, callers}, _from, state) do
    state = materialize_lazy_allowances(state, name)

    case find_owner(callers, name) do
      {:ok, owner_pid} ->
        reply = pop_or_fetch_handler(owner_pid, name)
        {:reply, reply, state}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:pending_expectations, owner_pid, scope}, _from, state) do
    {:reply, collect_pending_expectations(owner_pid, scope), state}
  end

  def handle_call({:register_on_exit, owner_pid, scope}, _from, state) do
    state = ensure_monitored(state, owner_pid)

    hooks =
      state.manual_hooks
      |> Map.get(owner_pid, MapSet.new())
      |> MapSet.put(scope)

    {:reply, :ok, %{state | manual_hooks: Map.put(state.manual_hooks, owner_pid, hooks)}}
  end

  def handle_call({:complete_on_exit, owner_pid, scope}, _from, state) do
    remaining =
      state.manual_hooks
      |> Map.get(owner_pid, MapSet.new())
      |> MapSet.delete(scope)

    if MapSet.size(remaining) == 0 do
      state = %{state | manual_hooks: Map.delete(state.manual_hooks, owner_pid)}
      {:reply, :ok, cleanup_pid(state, owner_pid)}
    else
      {:reply, :ok, %{state | manual_hooks: Map.put(state.manual_hooks, owner_pid, remaining)}}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    if Map.has_key?(state.manual_hooks, pid) do
      {:noreply, %{state | monitors: Map.delete(state.monitors, pid)}}
    else
      {:noreply, cleanup_pid(state, pid)}
    end
  end

  defp ensure_table(table) do
    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:set, :protected, :named_table, read_concurrency: true])
    end

    :ok
  end

  defp ensure_monitored(%State{monitors: monitors} = state, pid) do
    if Map.has_key?(monitors, pid) do
      state
    else
      ref = Process.monitor(pid)
      %{state | monitors: Map.put(monitors, pid, ref)}
    end
  end

  defp cleanup_pid(%State{monitors: monitors} = state, pid) do
    {maybe_ref, remaining_monitors} = Map.pop(monitors, pid)

    if is_reference(maybe_ref) do
      Process.demonitor(maybe_ref, [:flush])
    end

    :ets.match_delete(@entries_table, {{pid, :_}, :_})
    :ets.match_delete(@allowances_table, {{pid, :_}, :_})
    :ets.match_delete(@allowances_table, {:_, pid})
    :ets.match_delete(@allowances_table, {{:lazy, :_}, :_, pid, :_})

    %{state | monitors: remaining_monitors}
  end

  defp resolve_allowed_owner(owner_pid, name) do
    case :ets.lookup(@allowances_table, {owner_pid, name}) do
      [{{^owner_pid, ^name}, ultimate_owner}] -> ultimate_owner
      [] -> owner_pid
    end
  end

  defp materialize_lazy_allowances(state, name) do
    lazy_entries = :ets.match_object(@allowances_table, {{:lazy, :_}, name, :_, :_})

    Enum.reduce(lazy_entries, state, fn {{:lazy, _ref} = key, ^name, owner_pid, fun}, acc ->
      case safe_invoke_lazy_pid(fun) do
        pid when is_pid(pid) ->
          :ets.delete(@allowances_table, key)
          :ets.insert(@allowances_table, {{pid, name}, owner_pid})
          ensure_monitored(acc, pid)

        _other ->
          acc
      end
    end)
  end

  defp safe_invoke_lazy_pid(fun) do
    fun.()
  rescue
    _exception -> nil
  catch
    _kind, _reason -> nil
  end

  defp find_owner(callers, name) do
    Enum.find_value(callers, :error, fn candidate ->
      case :ets.lookup(@entries_table, {candidate, name}) do
        [{{^candidate, ^name}, _entry}] ->
          {:ok, candidate}

        [] ->
          lookup_allowed_owner(candidate, name)
      end
    end)
  end

  defp lookup_allowed_owner(candidate, name) do
    case :ets.lookup(@allowances_table, {candidate, name}) do
      [{{^candidate, ^name}, owner_pid}] -> {:ok, owner_pid}
      [] -> nil
    end
  end

  defp pop_or_fetch_handler(owner_pid, name) do
    case :ets.lookup(@entries_table, {owner_pid, name}) do
      [{{^owner_pid, ^name}, %{expectations: [fun | rest]} = entry}] ->
        :ets.insert(@entries_table, {{owner_pid, name}, %{entry | expectations: rest}})
        {:ok, fun}

      [{{^owner_pid, ^name}, %{stub: fun}}] when is_function(fun, 1) ->
        {:ok, fun}

      [{{^owner_pid, ^name}, %{had_expectations?: true}}] ->
        {:error, {:exhausted_expectations, owner_pid}}

      _other ->
        {:error, :not_found}
    end
  end

  defp collect_pending_expectations(owner_pid, :all) do
    @entries_table
    |> :ets.match_object({{owner_pid, :_}, :_})
    |> Enum.flat_map(fn {{^owner_pid, name}, %{expectations: expectations}} ->
      case expectations do
        [] -> []
        list -> [{name, length(list)}]
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
  end

  defp collect_pending_expectations(owner_pid, {:name, name}) do
    case :ets.lookup(@entries_table, {owner_pid, name}) do
      [{{^owner_pid, ^name}, %{expectations: [_ | _] = expectations}}] ->
        [{name, length(expectations)}]

      _other ->
        []
    end
  end

  defp checkout_handler!(%Request{} = req, name) do
    callers = caller_pids()

    case GenServer.call(__MODULE__, {:checkout, name, callers}) do
      {:ok, handler} ->
        handler

      {:error, {:exhausted_expectations, owner_pid}} ->
        message =
          "unexpected extra HTTP request for #{inspect(name)} owned by #{inspect(owner_pid)} " <>
            "(#{format_request(req)}); all expected calls were already consumed " <>
            "and no stub is configured"

        raise ExUnit.AssertionError, message: message

      {:error, :not_found} ->
        message =
          "no ReqLLM.HTTP.Test mock or stub found for #{inspect(name)} in process " <>
            "#{inspect(self())} (#{format_request(req)}, callers: #{inspect(callers)})"

        raise ExUnit.AssertionError, message: message
    end
  end

  defp verify_owner!(owner_pid, scope) do
    case GenServer.call(__MODULE__, {:pending_expectations, owner_pid, scope}) do
      [] ->
        :ok

      pending ->
        details =
          Enum.map_join(pending, "\n", fn {name, count} ->
            "  * expected #{inspect(name)} to be called #{count} more #{pluralize_times(count)}"
          end)

        message =
          "ReqLLM.HTTP.Test expectation verification failed for #{inspect(owner_pid)}:\n" <>
            details

        raise ExUnit.AssertionError, message: message
    end
  end

  defp run_on_exit_verification(owner_pid, scope) do
    verify_owner!(owner_pid, scope)
  after
    GenServer.call(__MODULE__, {:complete_on_exit, owner_pid, scope})
  end

  defp normalize_scope(:all), do: :all
  defp normalize_scope(name), do: {:name, name}

  defp normalize_on_exit_scope(:all), do: :all
  defp normalize_on_exit_scope(context) when is_map(context), do: :all
  defp normalize_on_exit_scope(name), do: {:name, name}

  defp pluralize_times(1), do: "time"
  defp pluralize_times(_count), do: "times"

  defp caller_pids do
    raw =
      [self()] ++
        List.wrap(Process.get(:"$callers")) ++
        List.wrap(Process.get(:"$ancestors"))

    raw
    |> Enum.map(&resolve_process_pid/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp resolve_process_pid(pid) when is_pid(pid), do: pid
  defp resolve_process_pid(name) when is_atom(name), do: Process.whereis(name)
  defp resolve_process_pid(_other), do: nil

  defp build_json_response(status, data, headers) do
    encoded = Jason.encode!(data)

    response =
      Response.new(
        status: status,
        headers: put_default_content_type(headers, "application/json"),
        body: encoded,
        raw_body: encoded
      )

    {:ok, response}
  end

  defp build_text_response(status, body, headers) do
    encoded = IO.iodata_to_binary(body)

    response =
      Response.new(
        status: status,
        headers: put_default_content_type(headers, "text/plain"),
        body: encoded,
        raw_body: encoded
      )

    {:ok, response}
  end

  defp build_binary_response(status, body, content_type, headers) do
    encoded = IO.iodata_to_binary(body)

    response =
      Response.new(
        status: status,
        headers: put_default_content_type(headers, content_type),
        body: encoded,
        raw_body: encoded
      )

    {:ok, response}
  end

  defp put_default_content_type(headers, content_type) do
    normalized =
      Enum.map(headers, fn {key, value} ->
        {String.downcase(to_string(key)), to_string(value)}
      end)

    has_content_type? =
      Enum.any?(normalized, fn {key, _value} ->
        key == "content-type"
      end)

    if has_content_type? do
      normalized
    else
      [{"content-type", content_type} | normalized]
    end
  end

  defp deliver_buffered_as_stream(
         %Response{status: status, headers: headers, body: body} = resp,
         acc,
         fun
       ) do
    acc = fun.({:status, status}, acc)
    acc = fun.({:headers, headers}, acc)
    acc = maybe_deliver_body_chunk(body, acc, fun)
    acc = maybe_deliver_trailers(resp.trailers, acc, fun)
    {:ok, acc}
  end

  defp maybe_deliver_body_chunk(body, acc, fun) when is_binary(body) and body != "" do
    fun.({:data, body}, acc)
  end

  defp maybe_deliver_body_chunk(body, acc, fun) when is_map(body) or is_list(body) do
    fun.({:data, Jason.encode!(body)}, acc)
  end

  defp maybe_deliver_body_chunk(_body, acc, _fun), do: acc

  defp maybe_deliver_trailers([_ | _] = trailers, acc, fun) do
    fun.({:trailers, trailers}, acc)
  end

  defp maybe_deliver_trailers(_trailers, acc, _fun), do: acc

  defp normalize_chunks(chunk) when is_binary(chunk), do: [chunk]
  defp normalize_chunks(chunks), do: chunks

  defp encode_chunk(chunk) when is_binary(chunk), do: chunk
  defp encode_chunk(chunk) when is_list(chunk), do: IO.iodata_to_binary(chunk)
  defp encode_chunk(chunk) when is_map(chunk), do: "data: " <> Jason.encode!(chunk) <> "\n\n"

  defp format_request(%Request{method: method, base_url: base_url, url: url}) do
    method_label =
      method
      |> to_string()
      |> String.upcase()

    target =
      case {base_url, url} do
        {nil, nil} -> "<no-url>"
        {nil, u} -> to_string(u)
        {b, nil} -> to_string(b)
        {b, u} -> to_string(b) <> to_string(u)
      end

    "#{method_label} #{target}"
  end
end
