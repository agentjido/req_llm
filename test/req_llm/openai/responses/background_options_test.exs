defmodule ReqLLM.OpenAI.Responses.BackgroundOptionsTest do
  use ExUnit.Case, async: true

  alias ReqLLM.{Error, Response}
  alias ReqLLM.OpenAI.Responses.Background

  @fixtures Path.expand("../../../support/fixtures/openai/background/responses.json", __DIR__)
  @model "openai:gpt-6.1-terra"
  @opts [api_key: "test-project-key", req_http_options: [plug: {Req.Test, __MODULE__}]]

  setup do
    %{fixture: @fixtures |> File.read!() |> Jason.decode!()}
  end

  describe "submit/3 validation" do
    test "rejects models from other providers" do
      assert {:error, %Error.Invalid.Provider{provider: :anthropic}} =
               Background.submit("anthropic:claude-sonnet-4-5", "Hi", @opts)
    end

    test "rejects an empty continuation ID and invalid background options" do
      assert {:error, %Error.Invalid.Parameter{parameter: message}} =
               Background.submit(
                 @model,
                 "Hi",
                 @opts ++ [background_options: [continuation_id: ""]]
               )

      assert message == "background continuation_id must be nonempty"

      assert {:error, %Error.Invalid.Parameter{parameter: window_message}} =
               Background.submit(
                 @model,
                 "Hi",
                 @opts ++ [background_options: [completion_window: "1h"]]
               )

      assert window_message =~ "completion_window"

      assert {:error, %Error.Invalid.Parameter{parameter: "expected a keyword list of options"}} =
               Background.submit(@model, "Hi", @opts ++ [background_options: [:soonest]])
    end

    test "accepts background options as an atom-keyed map", %{fixture: fixture} do
      Req.Test.expect(__MODULE__, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert Jason.decode!(body)["background_options"] == %{
                 "completion_window" => "2h",
                 "continuation_id" => "batch-7"
               }

        Req.Test.json(conn, fixture["queued"])
      end)

      assert {:ok, %Response{finish_reason: nil}} =
               Background.submit(
                 @model,
                 "Hi",
                 @opts ++
                   [background_options: %{completion_window: "2h", continuation_id: "batch-7"}]
               )
    end
  end

  describe "retrieve/2 and cancel/2" do
    test "reject response IDs that cannot form a safe path before any request" do
      Req.Test.stub(__MODULE__, fn _conn -> flunk("unexpected request") end)

      for id <- ["resp/../files", "", nil, 42] do
        assert {:error, %Error.Invalid.Parameter{parameter: "invalid OpenAI response ID"}} =
                 Background.retrieve(id, @opts)
      end

      assert {:error, %Error.Invalid.Parameter{}} = Background.cancel("resp?x=1", @opts)
    end

    test "rejects options that are not a keyword list" do
      assert {:error, %Error.Invalid.Parameter{parameter: "expected a keyword list of options"}} =
               Background.retrieve("resp_1", [:bad])
    end

    test "accepts Req options as a map", %{fixture: fixture} do
      Req.Test.expect(__MODULE__, &Req.Test.json(&1, fixture["completed"]))

      assert {:ok, %Response{id: "resp_lookup"}} =
               Background.retrieve("resp_lookup",
                 api_key: "test-project-key",
                 req_http_options: %{plug: {Req.Test, __MODULE__}}
               )
    end

    test "prices with the window the response reports over the requested one", %{
      fixture: fixture
    } do
      payload =
        Map.put(fixture["completed"], "background_options", %{"completion_window" => "soonest"})

      Req.Test.expect(__MODULE__, &Req.Test.json(&1, payload))

      assert {:ok, %Response{} = response} =
               Background.retrieve("resp_lookup", @opts ++ [completion_window: "8h"])

      assert response.provider_meta["completion_window"] == "soonest"
      assert_in_delta response.usage.total_cost, 0.00012 / 0.6, 1.0e-10
    end

    test "reports an unknown finish reason for statuses it does not recognise", %{
      fixture: fixture
    } do
      payload = Map.put(fixture["completed"], "status", "requires_review")
      Req.Test.expect(__MODULE__, &Req.Test.json(&1, payload))

      assert {:ok, %Response{finish_reason: :unknown} = response} =
               Background.retrieve("resp_lookup", @opts)

      assert response.provider_meta["status"] == "requires_review"
    end

    test "rejects a lookup whose response belongs to another ID", %{fixture: fixture} do
      Req.Test.expect(__MODULE__, &Req.Test.json(&1, fixture["completed"]))

      assert {:error, %Error.API.Response{reason: "unexpected OpenAI background response"}} =
               Background.retrieve("resp_other", @opts)
    end
  end
end
