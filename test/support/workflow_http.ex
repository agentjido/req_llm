defmodule ReqLLM.Test.WorkflowHTTP do
  @moduledoc """
  Zero-Req HTTP request builder for workflow unit tests backed by `ReqLLM.HTTP.Test`.
  """

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.HTTP.Test, as: HTTPTest

  @type result ::
          HTTPTest.stub_result()
          | (Request.t() -> HTTPTest.stub_result() | {Request.t(), term()})

  @doc """
  Builds a `%ReqLLM.HTTP.Request{}` backed by an isolated `ReqLLM.HTTP.Test` stub
  returning `result` (or invoking `result.(request)` when given a 1-arity callback).
  """
  @spec request(result(), keyword()) :: Request.t()
  def request(result, opts \\ []) when is_list(opts) do
    stub_name = {__MODULE__, make_ref()}
    :ok = HTTPTest.stub(stub_name, &dispatch(result, &1))

    {extra_private, rest_opts} = Keyword.pop(opts, :private, %{})
    private = Map.merge(%{__MODULE__ => result}, Map.new(extra_private))

    [url: "https://workflow.example", retry: false, adapter: {HTTPTest, stub_name}]
    |> Keyword.merge(rest_opts)
    |> Keyword.put(:private, private)
    |> Request.new()
  end

  @doc """
  Executes the configured workflow stub stored on `request`.
  """
  @spec run(Request.t()) :: HTTPTest.stub_result()
  def run(%Request{} = request) do
    result = Request.get_private(request, __MODULE__)
    dispatch(result, request)
  end

  defp dispatch(callback, %Request{} = request) when is_function(callback, 1) do
    normalize_result(callback.(request))
  end

  defp dispatch(result, _request), do: normalize_result(result)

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
