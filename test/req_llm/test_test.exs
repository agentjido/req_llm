defmodule ReqLLM.TestTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.{Client, Request}
  alias ReqLLM.Test

  @moduletag contract: :public_api
  @url "http://127.0.0.1:1"

  test "a retry consumes the next response and captures both attempts" do
    adapter =
      Test.sequence([Test.response(status: 503), Test.response(body: "ok")]) |> Test.capture()

    assert {:ok, %{status: 200, body: "ok"}} =
             Client.request(
               url: @url,
               adapter: adapter,
               max_retries: 1,
               retry_delay: fn _ -> 0 end
             )

    for _ <- 1..2, do: assert_receive({:req_llm_request, %Request{}})
    refute_received {:req_llm_request, _}
  end

  test "independent sequences share their state only with tasks that receive the adapter" do
    for _ <- 1..2 do
      adapter =
        Test.sequence([Test.error(:closed), Test.response(status: 204)]) |> Test.capture(self())

      assert {:error, :closed} = Task.async(fn -> adapter.(:first) end) |> Task.await()
      assert_receive {:req_llm_request, :first}
      assert {:ok, %{status: 204}} = adapter.(:next)
      assert_received {:req_llm_request, :next}
      assert_raise RuntimeError, "ReqLLM.Test sequence exhausted", fn -> adapter.(:extra) end
      assert_received {:req_llm_request, :extra}
    end
  end

  test "streams preserve headers and distinguish errors before and after data" do
    adapter =
      Test.sequence([
        Test.stream([{:error, :closed}]),
        Test.stream(["partial", {:error, :reset}, "ignored"], headers: [], status: 206),
        Test.stream([])
      ])

    emit = fn event, state -> state ++ [event] end

    assert {:error, :closed,
            [{:status, 200}, {:headers, [{"content-type", "text/event-stream"}]}]} =
             adapter.(:request, [], emit)

    assert {:error, :reset, [{:status, 206}, {:headers, []}, {:data, "partial"}]} =
             adapter.(:request, [], emit)

    assert {:ok, [{:status, 200}, {:headers, _}]} = adapter.(:request, [], emit)

    assert_raise RuntimeError, "ReqLLM.Test sequence exhausted", fn ->
      adapter.(:request, [], emit)
    end
  end

  test "a stream does not retry after the first data event" do
    adapter = Test.stream(["one", {:error, :closed}]) |> Test.capture()

    assert {:error, _} =
             Client.stream([url: @url, adapter: adapter, max_retries: 2], [], fn
               {:data, chunk}, acc ->
                 send(self(), {:data, chunk})
                 acc

               _, acc ->
                 acc
             end)

    assert_received {:req_llm_request, _}
    assert_received {:data, "one"}
    refute_received {:req_llm_request, _}
  end

  test "wrong adapter modes, modules and return values fail without exposing private data" do
    for adapter <- [Test.stream([]), {__MODULE__, "private"}, fn _ -> {:legacy, "private"} end] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               Client.request(url: @url, adapter: adapter, max_retries: 0)

      assert message =~ ":adapter"
      refute message =~ "private"
    end

    for adapter <- [
          Test.error(:closed),
          {__MODULE__, "private"},
          fn _, _, _ -> {:ok, "private"} end
        ] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
               Client.stream([url: @url, adapter: adapter, max_retries: 0], [], fn _, acc ->
                 acc
               end)

      assert message =~ ":adapter"
      refute message =~ "private"
    end
  end

  test "empty and mixed sequences and invalid stream options fail during setup" do
    for adapters <- [[], [:bad], [Test.error(:closed), Test.stream([])]] do
      assert_raise ArgumentError, fn -> Test.sequence(adapters) end
    end

    assert_raise ArgumentError, fn -> Test.stream([], invalid: true) end
  end
end
