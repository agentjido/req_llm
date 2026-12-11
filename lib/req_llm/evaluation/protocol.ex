defmodule ReqLLM.Evaluation.Protocol do
  @moduledoc false

  alias ReqLLM.Application, as: ReqLLMApplication
  alias ReqLLM.Error.API.Response, as: ResponseError
  alias ReqLLM.Error.Invalid.Parameter
  alias ReqLLM.Evaluation.Codec
  alias ReqLLM.Evaluation.Execution
  alias ReqLLM.FixtureCapture
  alias ReqLLM.HTTP.Request
  alias ReqLLM.HTTP.Response
  alias ReqLLM.HTTPErrorMapping
  alias ReqLLM.Provider.Options, as: ProviderOptions
  alias ReqLLM.Provider.Utils
  alias ReqLLM.Providers.Google.DecisionsAPI, as: GoogleDecisionsAPI
  alias ReqLLM.Providers.OpenAI.DecisionsAPI
  alias ReqLLM.Telemetry

  @spec prepare_request(
          LLMDB.Model.t(),
          map(),
          keyword(),
          map(),
          String.t() | {String.t(), String.t()} | nil
        ) :: {:ok, Request.t()} | {:error, Exception.t()}
  def prepare_request(model, %{state: state, questions: questions}, opts, contract, credential) do
    with {:ok, opts} <- normalize_http_opts(opts),
         {:ok, body, answer_contract} <- compile(contract, state, questions, opts) do
      timeout = Keyword.get(opts, :receive_timeout, 30_000)
      http_opts = Keyword.get(opts, :http_options, [])
      custom_headers = Keyword.get(http_opts, :headers, [])
      rest_http_opts = Keyword.delete(http_opts, :headers)
      max_retries = Keyword.get(opts, :max_retries, Keyword.get(rest_http_opts, :max_retries, 3))
      encoded_body = Jason.encode!(body)

      base_attrs =
        Keyword.merge(
          [
            finch: ReqLLMApplication.finch_name(),
            pool_timeout: timeout,
            receive_timeout: timeout,
            redirect: false,
            max_retries: max_retries,
            operation: :evaluate
          ],
          rest_http_opts
        )

      request =
        base_attrs
        |> Keyword.merge(
          url: Execution.url(contract.base_url, contract.path),
          method: :post,
          body: encoded_body
        )
        |> Request.new()
        |> Request.put_header("content-type", "application/json")
        |> put_auth_header(credential)
        |> Request.put_headers(custom_headers)
        |> Request.put_private(:req_llm_model, model)
        |> Request.put_private(:model, model)
        |> Request.put_private(:operation, :evaluate)
        |> Request.put_private(:provider_mod, __MODULE__)
        |> Request.put_private(:req_llm_evaluation_provider, model.provider)
        |> Request.put_private(:req_llm_evaluation_wire_protocol, contract.wire_protocol)
        |> Request.put_private(request_private_key(contract.wire_protocol), answer_contract)
        |> Request.put_private(:llm_canonical_json, body)
        |> Telemetry.attach_request(model, opts, operation: :evaluate)
        |> FixtureCapture.attach_fixture(model, opts)

      {:ok, request}
    end
  end

  @spec decode_response(Request.t(), Response.t()) ::
          {:ok, ReqLLM.Response.t()} | {:error, Exception.t()}
  def decode_response(%Request{} = request, %Response{} = response) do
    wire_protocol = request.private[:req_llm_evaluation_wire_protocol]
    provider = request.private[:req_llm_evaluation_provider] || :openai

    case decode_protocol_response(request, response, wire_protocol, provider) do
      {:ok, _result} = ok ->
        ok

      {:error, %ResponseError{} = err} ->
        {:error, HTTPErrorMapping.from_exception(err, request_body: request.body)}

      {:error, _err} = error ->
        error
    end
  end

  defp normalize_http_opts(opts) do
    {:ok, ProviderOptions.normalize_http_options!(opts)}
  rescue
    error in [Parameter] ->
      {:error, error}
  end

  defp put_auth_header(request, nil), do: request

  defp put_auth_header(request, {header, value}),
    do: Request.put_header(request, header, value)

  defp put_auth_header(request, api_key),
    do: Request.put_header(request, "authorization", "Bearer " <> api_key)

  defp request_private_key("google_decisions"), do: GoogleDecisionsAPI.request_private_key()
  defp request_private_key(_protocol), do: DecisionsAPI.request_private_key()

  defp compile(%{wire_protocol: "google_decisions"} = contract, state, questions, _opts) do
    GoogleDecisionsAPI.compile_request(contract.provider_model_id, state, questions)
  end

  defp compile(%{wire_protocol: "openai_decisions"} = contract, state, questions, opts) do
    provider_opts = opts[:provider_options] || []

    safety_identifier =
      if is_map(provider_opts) do
        provider_opts[:safety_identifier] || provider_opts["safety_identifier"]
      else
        Keyword.get(provider_opts, :safety_identifier)
      end

    DecisionsAPI.compile_request(contract.provider_model_id, state, questions, safety_identifier)
  end

  defp compile(contract, state, questions, _opts) do
    compiled_body = %{
      model: contract.provider_model_id,
      state: state,
      questions: Codec.normalize_questions(questions)
    }

    {:ok, compiled_body, nil}
  end

  defp decode_protocol_response(request, response, "openai_decisions", _provider) do
    invoke_decisions_decoder(DecisionsAPI, request, response)
  end

  defp decode_protocol_response(request, response, "google_decisions", _provider) do
    invoke_decisions_decoder(GoogleDecisionsAPI, request, response)
  end

  defp decode_protocol_response(_request, response, _protocol, provider) do
    body = Utils.ensure_parsed_body(response.body)

    case response.status in 200..299 && Codec.decode_response(body, provider) do
      {:ok, result} ->
        {:ok, result}

      _other ->
        err =
          ResponseError.exception(
            reason: "Invalid evaluation response from #{provider}",
            status: response.status,
            response_body: body
          )

        {:error, err}
    end
  end

  defp invoke_decisions_decoder(module, request, response) do
    _loaded? = Code.ensure_loaded?(module)

    if function_exported?(module, :decode_response, 2) do
      Function.capture(module, :decode_response, 2).(request, response)
    else
      case Function.capture(module, :decode_response, 1).({request, response}) do
        {_req, %{body: %ReqLLM.Response{} = result}} -> {:ok, result}
        {_req, %{__exception__: true} = err} -> {:error, err}
        {:ok, result} -> {:ok, result}
        {:error, err} -> {:error, err}
      end
    end
  end
end
