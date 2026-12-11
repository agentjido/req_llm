defmodule ReqLLM.Evaluation.AnswerValidation do
  @moduledoc false

  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response, as: HTTPResponse
  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.Response

  @protocols ["typesafe_systemone", "openrouter_decisions"]

  @spec validate_protocol(LLMDB.Model.t(), :strict | nil) :: :ok | {:error, Exception.t()}
  def validate_protocol(_model, nil), do: :ok

  def validate_protocol(model, :strict) do
    if get_in(model.execution || %{}, [:evaluate, :wire_protocol]) in @protocols do
      :ok
    else
      err =
        Parameter.exception(
          parameter:
            "strict answer validation requires TypeSafe System One or OpenRouter Decisions"
        )

      {:error, err}
    end
  end

  @spec attach(Request.t(), :strict | nil, map()) :: Request.t()
  def attach(%Request{} = request, nil, _questions), do: request

  def attach(%Request{} = request, :strict, questions) when is_map(questions) do
    request_body = request.body
    Request.append_post_decode(request, &validate_decoded(&1, questions, request_body))
  end

  @doc false
  @spec validate_decoded(term(), map(), term()) :: {:ok, term()} | {:error, Exception.t()}
  def validate_decoded(decoded, questions, request_body \\ nil)

  def validate_decoded(%Response{} = decoded, questions, request_body) do
    case validate_answers(questions, decoded.object) do
      :ok ->
        {:ok, decoded}

      {:error, reason} ->
        err =
          ResponseError.exception(
            reason: reason,
            status: 200,
            response_body: decoded.provider_meta[:raw_response] || decoded.object
          )

        {:error, HTTPErrorMapping.from_exception(err, request_body: request_body)}
    end
  end

  def validate_decoded(
        %HTTPResponse{status: status, body: %Response{} = body} = http_response,
        questions,
        request_body
      )
      when status in 200..299 do
    case validate_answers(questions, body.object) do
      :ok ->
        {:ok, http_response}

      {:error, reason} ->
        err =
          ResponseError.exception(
            reason: reason,
            status: status,
            response_body: body.provider_meta[:raw_response] || body.object
          )

        {:error, HTTPErrorMapping.from_exception(err, request_body: request_body)}
    end
  end

  def validate_decoded(other, _questions, _request_body), do: {:ok, other}

  defp validate_answers(questions, answers) when is_map(answers) do
    Enum.reduce_while(questions, :ok, fn {name, question}, :ok ->
      case validate_requested_answer(Map.fetch(answers, to_string(name)), question) do
        :ok ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, "Invalid evaluation answer for #{inspect(name)}. #{reason}"}}
      end
    end)
  end

  defp validate_answers(_questions, _answers),
    do: {:error, "Evaluation answers must be an object"}

  defp validate_requested_answer(:error, _question), do: {:error, "Answer is missing"}

  defp validate_requested_answer({:ok, answer}, question) do
    criteria = question[:criteria] || question["criteria"]

    case question[:type] || question["type"] do
      type when type in [:boolean, "boolean", :noul, "noul"] -> validate_boolean(answer)
      type when type in [:choice, "choice"] -> validate_choice(answer, criteria)
      type when type in [:score, "score"] -> validate_score(answer, criteria)
      _ -> :ok
    end
  end

  defp validate_boolean(%{"type" => "boolean", "probability" => value} = answer) do
    with :ok <- require_valid(probability?(value), "Probability must be in [0, 1]") do
      validate_probabilities(answer)
    end
  end

  defp validate_boolean(_answer), do: {:error, "Expected a boolean answer"}

  defp validate_choice(%{"type" => "choice", "choice" => choice} = answer, criteria) do
    with :ok <-
           require_valid(
             is_binary(choice) and Enum.any?(choice_keys(criteria), &(json_key(&1) == choice)),
             "Choice was not in the submitted criteria"
           ) do
      validate_probabilities(answer)
    end
  end

  defp validate_choice(_answer, _criteria), do: {:error, "Expected a Choice answer"}

  defp validate_score(%{"type" => "score", "score" => score} = answer, criteria) do
    with :ok <-
           require_valid(
             is_number(score) and is_list(criteria) and score >= 0 and
               score <= length(criteria) - 1,
             "Score is outside the submitted rubric"
           ) do
      validate_probabilities(answer)
    end
  end

  defp validate_score(_answer, _criteria), do: {:error, "Expected a Score answer"}

  defp choice_keys(%Jason.OrderedObject{values: pairs}), do: Enum.map(pairs, &elem(&1, 0))
  defp choice_keys(criteria) when is_map(criteria), do: Map.keys(criteria)
  defp choice_keys(_criteria), do: []

  defp json_key(key) when is_atom(key), do: Atom.to_string(key)
  defp json_key(key), do: to_string(key)

  defp validate_probabilities(answer) do
    with :ok <-
           require_valid(
             is_nil(answer["confidence"]) or probability?(answer["confidence"]),
             "Confidence must be in [0, 1]"
           ) do
      require_valid(probabilities?(answer["probabilities"]), "Probabilities must be in [0, 1]")
    end
  end

  defp probabilities?(nil), do: true

  defp probabilities?(values) when is_map(values),
    do: Enum.all?(values, fn {_, value} -> probability?(value) end)

  defp probabilities?(_values), do: false

  defp probability?(value), do: is_number(value) and value >= 0 and value <= 1

  defp require_valid(true, _reason), do: :ok
  defp require_valid(false, reason), do: {:error, reason}
end
