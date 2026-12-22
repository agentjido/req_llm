defmodule ReqLLM.Providers.Google.InteractionsAPI.LifecycleFailuresTest do
  use ExUnit.Case, async: true

  import ReqLLM.Test.Google.InteractionsAPIHelpers, only: [inline_json_plug: 1]

  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Providers.Google.InteractionsAPI

  @api_key "test-google-key"

  test "every lifecycle helper rejects an empty interaction id without options" do
    for fun <- [:get, :cancel, :delete, :wait, :stream] do
      assert {:error, %Parameter{parameter: parameter}} = apply(InteractionsAPI, fun, [""])
      assert parameter =~ "interaction_id must be a non-empty string"
    end
  end

  describe "HTTP failures" do
    test "cancel/2 reports the first message of an errors list" do
      opts =
        opts(fn _ ->
          {409, %{"errors" => [%{"message" => "Interaction already finished"}]}}
        end)

      assert {:error, %ResponseError{status: 409, reason: "Interaction already finished"}} =
               InteractionsAPI.cancel("int_done", opts)
    end

    test "delete/2 falls back to a generic reason when the body has no message" do
      opts = opts(fn _ -> {403, %{"detail" => "nope"}} end)

      assert {:error, %ResponseError{status: 403, reason: "Failed to delete interaction"} = error} =
               InteractionsAPI.delete("int_1", opts)

      assert error.response_body == %{"detail" => "nope"}
    end

    test "get/2 and cancel/2 reject a successful response that is not a JSON object" do
      opts = opts(fn _ -> {200, ["not", "an", "object"]} end)

      for fun <- [:get, :cancel] do
        assert {:error, %ResponseError{status: 200, reason: reason}} =
                 apply(InteractionsAPI, fun, ["int_1", opts])

        assert reason == "Unexpected non-JSON-object response from Google Interactions API"
      end
    end

    test "wait/2 stops at the first non-transient error" do
      counter = :counters.new(1, [])

      opts =
        opts(fn _ ->
          :counters.add(counter, 1, 1)
          {400, %{"error" => %{"message" => "Bad interaction"}}}
        end)

      assert {:error, %ResponseError{status: 400, reason: "Bad interaction"}} =
               InteractionsAPI.wait("int_1", opts ++ [poll_interval: 1, timeout: 1_000])

      assert :counters.get(counter, 1) == 1
    end

    test "wait/2 retries transport errors before returning the completed interaction" do
      counter = :counters.new(1, [])

      plug = fn conn ->
        :counters.add(counter, 1, 1)

        if :counters.get(counter, 1) == 1 do
          Req.Test.transport_error(conn, :closed)
        else
          Req.Test.json(conn, %{"id" => "int_1", "status" => "completed", "steps" => []})
        end
      end

      opts = [api_key: @api_key, req_http_options: [plug: plug, retry: false]]

      assert {:ok, response} =
               InteractionsAPI.wait("int_1", opts ++ [poll_interval: 1, timeout: 1_000])

      assert response.finish_reason == :stop
      assert :counters.get(counter, 1) == 2
    end
  end

  describe "model resolution" do
    test "agent lifecycle calls resolve the agent as the response model" do
      parent = self()

      opts =
        opts(fn %{conn: conn} ->
          send(parent, {:path, conn.request_path})
          {200, %{"id" => "int_1", "status" => "completed", "steps" => []}}
        end)

      assert {:ok, response} =
               InteractionsAPI.get("int_1", opts ++ [agent: "deep-research-pro"])

      assert_received {:path, "/v1beta/interactions/int_1"}
      assert response.model == "deep-research-pro"
    end

    test "a model map is resolved before the request" do
      opts = opts(fn _ -> {200, %{"id" => "int_1", "status" => "completed", "steps" => []}} end)

      assert {:ok, response} =
               InteractionsAPI.get(
                 "int_1",
                 opts ++ [model: %{provider: :google, id: "gemini-4-hydrogen"}]
               )

      assert response.model == "gemini-4-hydrogen"
    end
  end

  defp opts(responder) do
    [api_key: @api_key, req_http_options: [plug: inline_json_plug(responder), retry: false]]
  end
end
