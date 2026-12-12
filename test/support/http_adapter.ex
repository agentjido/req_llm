defmodule ReqLLM.Test.HTTPAdapter do
  @moduledoc """
  Zero-Req test adapter wrapper over `ReqLLM.HTTP.Test` and `ReqLLM.HTTP.Request`.

  Registers an isolated `ReqLLM.HTTP.Test` stub per invocation so callers can pass
  `http_options: ReqLLM.Test.HTTPAdapter.options(callback)` or attach directly to a
  `%ReqLLM.HTTP.Request{}` via `attach/2`.
  """

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.HTTP.Test, as: HTTPTest

  @type callback :: (Request.t() -> HTTPTest.stub_result() | {Request.t(), term()})

  @doc """
  Registers `callback` on an isolated `ReqLLM.HTTP.Test` stub and returns
  `[adapter: {ReqLLM.HTTP.Test, stub_name}]` for `:http_options`.
  """
  @spec options(callback()) :: keyword()
  def options(callback) when is_function(callback, 1) do
    stub_name = {__MODULE__, make_ref()}
    :ok = HTTPTest.stub(stub_name, &invoke_callback(callback, &1))
    [adapter: {HTTPTest, stub_name}]
  end

  @doc "Return a fixed response through an isolated HTTP stub."
  @spec response_options(integer(), term()) :: keyword()
  def response_options(status, body) do
    options(fn _request -> {:ok, Response.new(status: status, body: body)} end)
  end

  @doc """
  Attaches `callback` as the `:adapter` option on `request` via `ReqLLM.HTTP.Test`.
  """
  @spec attach(Request.t(), callback()) :: Request.t()
  def attach(%Request{} = request, callback) when is_function(callback, 1) do
    [adapter: adapter] = options(callback)

    request
    |> Request.put_private(__MODULE__, callback)
    |> Request.merge_options(adapter: adapter)
  end

  @doc """
  Invokes the callback attached to `request`, normalizing its result for `ReqLLM.HTTP.Test`.
  """
  @spec run(Request.t()) :: HTTPTest.stub_result()
  def run(%Request{} = request) do
    callback = Request.get_private(request, __MODULE__)
    invoke_callback(callback, request)
  end

  defp invoke_callback(callback, %Request{} = request) do
    normalize_result(callback.(request))
  end

  defp normalize_result({:ok, %Response{} = response}), do: {:ok, response}
  defp normalize_result(%Response{} = response), do: {:ok, response}
  defp normalize_result({:sse, _status, _headers, _chunks} = sse), do: sse
  defp normalize_result({:error, _reason} = error), do: error
  defp normalize_result(%{__exception__: true} = exception), do: {:error, exception}
  defp normalize_result({%Request{}, %Response{} = response}), do: {:ok, response}
  defp normalize_result({%Request{}, %{__exception__: true} = exception}), do: {:error, exception}
  defp normalize_result({%Request{}, {:error, reason}}), do: {:error, reason}
  defp normalize_result({%Request{}, other}), do: {:error, other}
  defp normalize_result(other), do: other
end
