defmodule Provider.OpenAI.DecisionsAPIValidationTest do
  use ExUnit.Case, async: true

  alias ReqLLM.Providers.OpenAI.DecisionsAPI

  @boolean %{type: :boolean, instructions: "Is this urgent?"}

  describe "compile_request/4 input validation" do
    test "rejects a model that is not a string" do
      assert_invalid(DecisionsAPI.compile_request(:luna, "text", %{u: @boolean}, nil), "model")
    end

    test "rejects state that is neither text, JSON data nor a context" do
      assert_invalid(
        DecisionsAPI.compile_request("gpt-6-luna", 42, %{u: @boolean}, nil),
        "state must be text, JSON data, or a ReqLLM.Context"
      )
    end

    test "rejects JSON state that contains values JSON cannot represent" do
      for {state, path} <- [
            {%{"when" => {:tuple}}, "state.when is not JSON data"},
            {[1, %{"nested" => self()}], "state[1].nested is not JSON data"},
            {%{1 => "one"}, "state object keys must be strings or atoms"}
          ] do
        assert_invalid(
          DecisionsAPI.compile_request("gpt-6-luna", state, %{u: @boolean}, nil),
          path
        )
      end
    end

    test "rejects context messages and parts that are not ReqLLM structs" do
      bad_message = %ReqLLM.Context{messages: [%{role: :user, content: "hi"}]}

      assert_invalid(
        DecisionsAPI.compile_request("gpt-6-luna", bad_message, %{u: @boolean}, nil),
        "context messages must be ReqLLM.Message structs"
      )

      bad_part = %ReqLLM.Context{
        messages: [%ReqLLM.Message{role: :user, content: [%{type: :text, text: "hi"}]}]
      }

      assert_invalid(
        DecisionsAPI.compile_request("gpt-6-luna", bad_part, %{u: @boolean}, nil),
        "content must be ReqLLM.Message.ContentPart structs"
      )
    end

    test "requires a non-empty question map" do
      for questions <- [%{}, [u: @boolean], nil] do
        assert_invalid(
          DecisionsAPI.compile_request("gpt-6-luna", "text", questions, nil),
          "questions must be a non-empty map"
        )
      end
    end

    test "rejects malformed question definitions" do
      rejects = [
        {%{1 => @boolean}, "question names must be strings or atoms"},
        {%{u: "Is this urgent?"}, ~s(question "u" must be a map)},
        {%{u: %{type: :boolean}}, ~s(question "u" must have string instructions)},
        {%{u: %{type: :ranking, instructions: "Rank"}}, ~s(question "u" has an unsupported type)}
      ]

      for {questions, message} <- rejects do
        assert_invalid(
          DecisionsAPI.compile_request("gpt-6-luna", "text", questions, nil),
          message
        )
      end
    end

    test "accepts string question types and string-keyed question fields" do
      questions = %{
        "urgent" => %{"type" => "boolean", "instructions" => "Urgent?"},
        "team" => %{
          "type" => "choice",
          "instructions" => "Team?",
          "criteria" => %{"billing" => "Billing", false => "None"}
        },
        "severity" => %{
          "type" => "score",
          "instructions" => "How bad?",
          "criteria" => [:low, :high]
        }
      }

      assert {:ok, body, contract} =
               DecisionsAPI.compile_request("gpt-6-luna", "text", questions, nil)

      [severity, team, urgent] = body["questions"]
      assert severity["levels"] == [%{"label" => "low"}, %{"label" => "high"}]
      assert Enum.map(team["choices"], & &1["value"]) == [false, "billing"]
      assert urgent["type"] == "predicate"
      assert Enum.map(contract, & &1.name) == ["severity", "team", "urgent"]
    end

    test "rejects invalid choice criteria" do
      rejects = [
        {%{"yes" => 1}, "choice descriptions must be strings"},
        {%{1 => "One"}, ~s(choice values for "pick" must be strings or booleans)}
      ]

      for {criteria, message} <- rejects do
        question = %{pick: %{type: :choice, instructions: "Pick", criteria: criteria}}
        assert_invalid(DecisionsAPI.compile_request("gpt-6-luna", "text", question, nil), message)
      end
    end

    test "rejects invalid score criteria" do
      rejects = [
        {[], ~s(score question "rate" needs non-empty list criteria)},
        {%{low: "Low"}, ~s(score question "rate" needs non-empty list criteria)},
        {["low", :low], "score level collision after normalization"},
        {["low", 1], ~s(score labels for "rate" must be strings or atoms)}
      ]

      for {criteria, message} <- rejects do
        question = %{rate: %{type: :score, instructions: "Rate", criteria: criteria}}
        assert_invalid(DecisionsAPI.compile_request("gpt-6-luna", "text", question, nil), message)
      end
    end

    test "accepts a safety identifier of exactly 128 characters and rejects non-strings" do
      exact = String.duplicate("a", 128)

      assert {:ok, %{"safety_identifier" => ^exact}, _contract} =
               DecisionsAPI.compile_request("gpt-6-luna", "text", %{u: @boolean}, exact)

      assert_invalid(
        DecisionsAPI.compile_request("gpt-6-luna", "text", %{u: @boolean}, :tenant),
        "safety_identifier must be a string"
      )
    end
  end

  describe "decode_response/1 payload validation" do
    test "rejects bodies that are not objects or lack required fields" do
      for {body, reason} <- [
            {"not json", "expected an object"},
            {[%{"model" => "gpt-6-luna"}], "expected an object"},
            {%{"model" => "gpt-6-luna", "answers" => []},
             "expected model, answers, and usage fields"},
            {%{"answers" => [], "usage" => %{}}, "expected model, answers, and usage fields"}
          ] do
        assert_decode_error(body, nil, reason)
      end
    end

    test "decodes a JSON-encoded binary body" do
      body =
        Jason.encode!(%{
          "id" => "decision_1",
          "model" => "gpt-6-luna",
          "answers" => [%{"name" => "urgent", "type" => "predicate", "probability" => 1}],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 1}
        })

      {_req, %Req.Response{body: result}} = DecisionsAPI.decode_response(response(body, nil))

      assert result.id == "decision_1"
      assert result.object == %{"urgent" => %{"type" => "boolean", "probability" => 1}}
    end

    test "rejects answers that are not objects, unnamed or of an unknown type" do
      for {answer, reason} <- [
            {"urgent", "each answer must be an object"},
            {%{"type" => "predicate", "probability" => 0.5}, "answer name must be a string"},
            {%{"name" => "urgent", "type" => "ranking"}, "answer type is invalid"},
            {%{"name" => "urgent", "type" => "predicate", "probability" => 1.5},
             "predicate probability must be a number from 0 through 1"}
          ] do
        assert_decode_error(answers_body([answer]), nil, reason)
      end
    end

    test "rejects malformed choice and score probabilities" do
      choice = %{"name" => "team", "type" => "choice", "choice" => "billing", "confidence" => 0.9}

      score = %{
        "name" => "severity",
        "type" => "score",
        "score" => 1,
        "confidence" => 0.9
      }

      rejects = [
        {Map.put(choice, "probabilities", []), "choice probabilities are invalid"},
        {Map.put(choice, "probabilities", ["billing"]), "probability entries must be objects"},
        {Map.put(choice, "probabilities", [%{"value" => 1, "probability" => 1}]),
         "choice probability entry is invalid"},
        {Map.put(score, "probabilities", nil), "score probabilities are invalid"},
        {Map.put(score, "probabilities", [%{"label" => "low", "value" => 0.5, "probability" => 1}]),
         "score probability entry is invalid"},
        {Map.put(score, "probabilities", [
           %{"label" => "low", "value" => 0, "probability" => 0.5},
           %{"label" => "high", "value" => 0, "probability" => 0.5}
         ]), "score values must be unique"}
      ]

      for {answer, reason} <- rejects do
        assert_decode_error(answers_body([answer]), nil, reason)
      end
    end

    test "rejects an answer contract that is not a list" do
      assert_decode_error(
        answers_body([%{"name" => "urgent", "type" => "predicate", "probability" => 0.5}]),
        %{name: "urgent"},
        "invalid request answer contract"
      )
    end

    test "accepts a refusal in place of any requested answer type" do
      {:ok, _body, contract} =
        DecisionsAPI.compile_request("gpt-6-luna", "text", %{urgent: @boolean}, nil)

      {_req, %Req.Response{body: result}} =
        DecisionsAPI.decode_response(
          response(answers_body([%{"name" => "urgent", "type" => "refusal"}]), contract)
        )

      assert result.object == %{"urgent" => %{"type" => "refusal"}}
    end
  end

  defp assert_invalid(result, message) do
    assert {:error, %ReqLLM.Error.Invalid.Parameter{parameter: parameter}} = result
    assert parameter =~ message
  end

  defp assert_decode_error(body, contract, reason) do
    {_req, error} = DecisionsAPI.decode_response(response(body, contract))
    assert %ReqLLM.Error.API.Response{status: 200} = error
    assert error.reason == "Invalid OpenAI Decisions response: " <> reason
  end

  defp answers_body(answers) do
    %{
      "model" => "gpt-6-luna",
      "answers" => answers,
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1}
    }
  end

  defp response(body, contract) do
    private = if contract, do: %{DecisionsAPI.request_private_key() => contract}, else: %{}
    req = %Req.Request{options: %{model: "gpt-6-luna"}, private: private}
    {req, %Req.Response{status: 200, headers: %{}, body: body}}
  end
end
