defmodule Plumbline.Api.StepTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Step.Error do
    @spec attach(Req.Request.t()) :: Req.Request.t()
    @type api_error() :: %ReqLLM.Error.API.Request{
            __exception__: term(),
            bread_crumbs: term(),
            cause: term(),
            class: term(),
            headers: term(),
            kind: term(),
            path: term(),
            provider_code: term(),
            reason: term(),
            request_body: term(),
            response_body: term(),
            retryable: term(),
            splode: term(),
            stacktrace: term(),
            status: term(),
            vars: term()
          }
  end

  public_api ReqLLM.Step.Fixture do
    @spec maybe_attach(Req.Request.t(), LLMDB.Model.t(), keyword()) :: Req.Request.t()
  end

  public_api ReqLLM.Step.Retry do
    @function attach: 1
    @spec attach(Req.Request.t(), keyword()) :: Req.Request.t()
    @spec should_retry?(Req.Request.t(), Exception.t() | Req.Response.t()) ::
            boolean() | {:delay, non_neg_integer()}
  end

  public_api ReqLLM.Step.Telemetry do
    @function attach: 2
    @function attach: 3
    @spec attach(Req.Request.t(), LLMDB.Model.t(), keyword(), keyword()) :: Req.Request.t()
  end

  public_api ReqLLM.Step.Usage do
    @function attach: 1
    @function attach: 2
    @spec attach(Req.Request.t(), LLMDB.Model.t() | nil, keyword()) :: Req.Request.t()
  end
end
