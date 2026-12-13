defmodule Provider.OpenAI.DecisionsAPIUnitTest do
  use ExUnit.Case, async: true

  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Providers.OpenAI
  alias ReqLLM.Providers.OpenAI.DecisionsAPI

  @questions %{
    urgent: %{type: :boolean, instructions: "Is this urgent?"},
    department: %{
      type: :choice,
      instructions: "Which team should handle this?",
      criteria: %{support: "Other requests", billing: "Billing and refunds"}
    },
    severity: %{
      type: :score,
      instructions: "How severe is this?",
      criteria: ["low", "medium", "high"]
    }
  }

  test "uses the Decisions endpoint" do
    assert DecisionsAPI.path() == "/decisions"
  end

  test "compiles stable JSON state and name-sorted questions" do
    first = %{"z" => [%{"b" => 2, "a" => 1}], a: true}
    second = %{"z" => [%{"a" => 1, "b" => 2}], a: true}

    assert {:ok, body, contract} =
             DecisionsAPI.compile_request("gpt-6-luna", first, @questions, "tenant-123")

    assert {:ok, body2, _contract} =
             DecisionsAPI.compile_request("gpt-6-luna", second, @questions, "tenant-123")

    assert body["input"] == ~s({"a":true,"z":[{"a":1,"b":2}]})
    assert body2["input"] == body["input"]
    assert body["model"] == "gpt-6-luna"
    assert body["safety_identifier"] == "tenant-123"
    assert Enum.map(body["questions"], & &1["name"]) == ["department", "severity", "urgent"]
    assert Enum.map(body["questions"], & &1["type"]) == ["choice", "score", "predicate"]

    assert hd(body["questions"])["choices"] == [
             %{"description" => "Billing and refunds", "value" => "billing"},
             %{"description" => "Other requests", "value" => "support"}
           ]

    assert Enum.at(body["questions"], 1)["levels"] == [
             %{"label" => "low"},
             %{"label" => "medium"},
             %{"label" => "high"}
           ]

    assert Enum.map(contract, & &1.name) == ["department", "severity", "urgent"]
  end

  test "passes string state unchanged and omits an absent safety identifier" do
    assert {:ok, body, _contract} =
             DecisionsAPI.compile_request("gpt-6-luna", "raw text", @questions, nil)

    assert body["input"] == "raw text"
    refute Map.has_key?(body, "safety_identifier")
  end

  test "compiles context state into ordered input messages" do
    context =
      ReqLLM.Context.new([
        ReqLLM.Context.system("You review product photos."),
        ReqLLM.Context.user([
          ContentPart.text("Inspect the product in these photos."),
          ContentPart.image(<<137, 80, 78, 71>>, "image/png"),
          ContentPart.image_url("https://example.com/side.jpg")
        ]),
        ReqLLM.Context.assistant("The left corner looks dented.")
      ])

    assert {:ok, body, _contract} =
             DecisionsAPI.compile_request("gpt-6-luna", context, @questions, nil)

    assert body["input"] == [
             %{
               "role" => "system",
               "content" => [%{"type" => "input_text", "text" => "You review product photos."}]
             },
             %{
               "role" => "user",
               "content" => [
                 %{"type" => "input_text", "text" => "Inspect the product in these photos."},
                 %{"type" => "input_image", "image_url" => "data:image/png;base64,iVBORw=="},
                 %{"type" => "input_image", "image_url" => "https://example.com/side.jpg"}
               ]
             },
             %{
               "role" => "assistant",
               "content" => [
                 %{"type" => "output_text", "text" => "The left corner looks dented."}
               ]
             }
           ]
  end

  test "rejects context state the Decisions API does not accept" do
    rejects = [
      {ReqLLM.Context.new([]), "at least one message"},
      {ReqLLM.Context.new([ReqLLM.Context.user([])]), "user messages must have content"},
      {ReqLLM.Context.new([
         ReqLLM.Context.assistant("Checking", tool_calls: [{"lookup", %{}, [id: "call_1"]}])
       ]), "does not support tool calls"},
      {ReqLLM.Context.new([ReqLLM.Context.tool_result("call_1", "done")]),
       "does not support tool messages"},
      {ReqLLM.Context.new([
         ReqLLM.Context.system([ContentPart.image(<<1>>, "image/png")])
       ]), "images only in user messages"},
      {ReqLLM.Context.new([
         ReqLLM.Context.user([ContentPart.file(<<1>>, "doc.pdf", "application/pdf")])
       ]), "does not support file content"}
    ]

    for {context, message} <- rejects do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} =
               DecisionsAPI.compile_request("gpt-6-luna", context, @questions, nil)

      assert parameter =~ message
    end
  end

  test "rejects normalized state, question, and choice collisions" do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: state_message}} =
             DecisionsAPI.compile_request(
               "gpt-6-luna",
               %{"risk" => 2, risk: 1},
               @questions,
               nil
             )

    assert state_message =~ "state object key collision"

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: question_message}} =
             DecisionsAPI.compile_request(
               "gpt-6-luna",
               "text",
               %{"risk" => @questions.urgent, risk: @questions.urgent},
               nil
             )

    assert question_message =~ "question name collision"

    choice = %{
      type: :choice,
      instructions: "Choose",
      criteria: %{"yes" => "String", yes: "Atom"}
    }

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: choice_message}} =
             DecisionsAPI.compile_request("gpt-6-luna", "text", %{answer: choice}, nil)

    assert choice_message =~ "choice value collision"
  end

  test "rejects invalid question shapes and safety identifiers" do
    invalid = %{bad: %{type: :choice, instructions: "Choose", criteria: []}}

    assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
             DecisionsAPI.compile_request("gpt-6-luna", "text", invalid, nil)

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
             DecisionsAPI.compile_request(
               "gpt-6-luna",
               "text",
               @questions,
               String.duplicate("a", 129)
             )

    assert message =~ "safety_identifier"
  end

  test "builds a compiled request body" do
    assert {:ok, body, _contract} =
             DecisionsAPI.compile_request("gpt-6-luna", "text", @questions, nil)

    model = %LLMDB.Model{provider: :openai, id: "gpt-6-luna"}

    assert DecisionsAPI.build_body(:evaluate, model, nil, decisions_body: body) == body
  end

  test "strict decoding accepts typed answers and refusals" do
    questions = %{
      accepted: %{
        type: :choice,
        instructions: "Accept?",
        criteria: %{true => "Accept", false => "Reject"}
      },
      severity: @questions.severity,
      urgent: @questions.urgent
    }

    assert {:ok, _body, contract} =
             DecisionsAPI.compile_request("gpt-6-luna", "text", questions, nil)

    body = %{
      "model" => "gpt-6-luna",
      "answers" => [
        %{
          "name" => "accepted",
          "type" => "choice",
          "choice" => true,
          "confidence" => 0.9,
          "probabilities" => [
            %{"value" => false, "probability" => 0.1},
            %{"value" => true, "probability" => 0.9}
          ]
        },
        %{"name" => "severity", "type" => "refusal", "reason" => "policy"},
        %{"name" => "urgent", "type" => "predicate", "probability" => 0.75}
      ],
      "usage" => %{"input_tokens" => 8, "output_tokens" => 3},
      "future_field" => %{"kept" => true}
    }

    assert {:ok, %ReqLLM.Response{} = result} = decode_response(body, contract)
    assert result.object["accepted"]["choice"] == true
    assert result.object["severity"] == %{"type" => "refusal"}
    assert result.object["urgent"] == %{"type" => "boolean", "probability" => 0.75}
    assert result.provider_meta.raw_response["future_field"] == %{"kept" => true}
  end

  test "strict decoding rejects count, order, type, and allowed-value mismatches" do
    assert {:ok, _body, contract} =
             DecisionsAPI.compile_request("gpt-6-luna", "text", @questions, nil)

    matching = matching_answers()

    duplicate_choice_probability =
      matching
      |> get_in([Access.at(0), "probabilities"])
      |> then(fn [billing, support] -> [billing, billing, support] end)

    for answers <- [
          Enum.drop(matching, -1),
          Enum.reverse(matching),
          List.update_at(matching, 0, &Map.put(&1, "type", "score")),
          List.update_at(matching, 0, &Map.put(&1, "choice", "unknown")),
          put_in(matching, [Access.at(0), "probabilities"], duplicate_choice_probability),
          List.update_at(matching, 1, &Map.put(&1, "score", 10.0))
        ] do
      assert {:error, %ReqLLM.Error.API.Response{}} =
               decode_response(
                 %{
                   "model" => "gpt-6-luna",
                   "answers" => answers,
                   "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
                 },
                 contract
               )
    end
  end

  test "structural decoding validates standalone answer consistency" do
    body = %{
      "model" => "gpt-6-luna",
      "answers" => matching_answers(),
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2}
    }

    assert {:ok, %ReqLLM.Response{} = result} = decode_response(body, nil)
    assert Map.keys(result.object) |> Enum.sort() == ["department", "severity", "urgent"]

    [choice, score, predicate] = body["answers"]
    rest = [score, predicate]

    assert {:error, %ReqLLM.Error.API.Response{}} =
             decode_response(%{body | "answers" => []}, nil)

    duplicate = %{body | "answers" => [hd(body["answers"]), hd(body["answers"])]}
    assert {:error, %ReqLLM.Error.API.Response{}} = decode_response(duplicate, nil)

    inconsistent_choice = %{choice | "choice" => "unknown"}

    assert {:error, %ReqLLM.Error.API.Response{}} =
             decode_response(%{body | "answers" => [inconsistent_choice | rest]}, nil)

    [billing, support] = choice["probabilities"]
    duplicated_values = %{choice | "probabilities" => [billing, billing, support]}

    assert {:error, %ReqLLM.Error.API.Response{}} =
             decode_response(%{body | "answers" => [duplicated_values | rest]}, nil)

    [low, medium, high] = score["probabilities"]
    duplicated_labels = %{score | "probabilities" => [low, %{medium | "label" => "low"}, high]}

    assert {:error, %ReqLLM.Error.API.Response{}} =
             decode_response(
               %{body | "answers" => [choice, duplicated_labels, predicate]},
               nil
             )

    out_of_range_score = %{score | "score" => 10.0}

    assert {:error, %ReqLLM.Error.API.Response{}} =
             decode_response(
               %{body | "answers" => [choice, out_of_range_score, predicate]},
               nil
             )
  end

  test "reports provider errors and rejects streaming" do
    req = Request.new(options: %{}, private: %{})
    resp = HTTPResponse.new(status: 429, body: %{"error" => %{"message" => "limited"}})

    assert {:error, %ReqLLM.Error.API.Response{status: 429}} =
             DecisionsAPI.decode_response(req, resp)

    model = %LLMDB.Model{provider: :openai, id: "gpt-6-luna"}
    assert DecisionsAPI.decode_stream_event(%{}, model) == []

    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: message}} =
             OpenAI.prepare_request(
               :evaluate,
               model,
               %{state: "text", questions: @questions},
               stream: true
             )

    assert message =~ "streaming"
  end

  defp matching_answers do
    [
      %{
        "name" => "department",
        "type" => "choice",
        "choice" => "billing",
        "confidence" => 0.8,
        "probabilities" => [
          %{"value" => "billing", "probability" => 0.8},
          %{"value" => "support", "probability" => 0.2}
        ]
      },
      %{
        "name" => "severity",
        "type" => "score",
        "score" => 1.0,
        "confidence" => 0.7,
        "probabilities" => [
          %{"label" => "low", "value" => 0, "probability" => 0.1},
          %{"label" => "medium", "value" => 1, "probability" => 0.7},
          %{"label" => "high", "value" => 2, "probability" => 0.2}
        ]
      },
      %{"name" => "urgent", "type" => "predicate", "probability" => 0.75}
    ]
  end

  defp decode_response(body, contract) do
    private = if contract, do: %{req_llm_openai_decisions: contract}, else: %{}
    req = Request.new(options: %{model: "gpt-6-luna"}, private: private)
    resp = HTTPResponse.new(status: 200, headers: [], body: body)
    DecisionsAPI.decode_response(req, resp)
  end

  test "nested invalid state and ambiguous criteria fail before submission" do
    for state <- [%{data: [%{1 => "bad"}]}, %{data: [{:not, :json}]}, %{data: [self()]}] do
      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               DecisionsAPI.compile_request("m", state, @questions, nil)
    end

    for {type, criteria} <- [
          {:score, [:one, "one"]},
          {:score, [1]},
          {:score, []},
          {:choice, %{a: 2}},
          {:choice, %{1 => "a"}},
          {:choice, %{}}
        ] do
      question = %{test: %{instructions: "test", type: type, criteria: criteria}}

      assert {:error, %ReqLLM.Error.Invalid.Parameter{}} =
               DecisionsAPI.compile_request("m", "state", question, nil)
    end
  end
end
