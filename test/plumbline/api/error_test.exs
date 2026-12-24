# Splode generates exception/1 specs that name each struct. The contract restates them.
# credo:disable-for-this-file Credo.Check.Warning.SpecWithStruct
defmodule Plumbline.Api.ErrorTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Error do
    @function splode_error?: 2
    @function traverse_errors: 2
    @function unwrap!: 1
    @function unwrap!: 2
    @function validation_error: 2
    @spec validation_error(atom(), String.t(), keyword()) :: ReqLLM.Error.Validation.Error.t()
    @type class() :: %{
            :__struct__ => class_module(),
            :__exception__ => true,
            :errors => [t()],
            :class => error_class(),
            :bread_crumbs => [String.t()],
            :vars => Keyword.t(),
            :stacktrace => Splode.Stacktrace.t() | nil,
            :context => map(),
            optional(atom()) => any()
          }
    @type class_module() ::
            ReqLLM.Error.API
            | ReqLLM.Error.Invalid
            | ReqLLM.Error.Unknown
            | ReqLLM.Error.Validation
    @type error_class() :: :api | :invalid | :unknown | :validation
    @type t() :: %{
            :__struct__ => module(),
            :__exception__ => true,
            :class => error_class(),
            :bread_crumbs => [String.t()],
            :vars => Keyword.t(),
            :stacktrace => Splode.Stacktrace.t() | nil,
            :context => map(),
            optional(atom()) => any()
          }
  end

  public_api ReqLLM.Error.API do
    @function exception: 0
    @function message: 1
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.API{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            errors: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            errors: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.API.JSONDecode do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.API.JSONDecode{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            message: term(),
            partial: term(),
            path: term(),
            position: term(),
            raw_response: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            message: :optional,
            partial: :optional,
            path: :optional,
            position: :optional,
            raw_response: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.API.Request do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.API.Request{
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
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            cause: :optional,
            class: :optional,
            headers: :optional,
            kind: :optional,
            path: :optional,
            provider_code: :optional,
            reason: :optional,
            request_body: :optional,
            response_body: :optional,
            retryable: :optional,
            splode: :optional,
            stacktrace: :optional,
            status: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.API.Response do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.API.Response{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            headers: term(),
            path: term(),
            reason: term(),
            response_body: term(),
            splode: term(),
            stacktrace: term(),
            status: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            headers: :optional,
            path: :optional,
            reason: :optional,
            response_body: :optional,
            splode: :optional,
            stacktrace: :optional,
            status: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.API.SchemaValidation do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.API.SchemaValidation{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            errors: term(),
            json_path: term(),
            message: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            value: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            errors: :optional,
            json_path: :optional,
            message: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            value: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.API.Stream do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.API.Stream{
            __exception__: term(),
            bread_crumbs: term(),
            cause: term(),
            class: term(),
            path: term(),
            reason: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            cause: :optional,
            class: :optional,
            path: :optional,
            reason: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.API.Timeout do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.API.Timeout{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            kind: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            timeout: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            kind: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            timeout: :optional,
            vars: :optional
    @type kind() :: :connect | :receive | :stream_idle | :total
    @type t() :: %ReqLLM.Error.API.Timeout{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            kind: kind(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            timeout: pos_integer(),
            vars: term()
          }
  end

  public_api ReqLLM.Error.Invalid do
    @function exception: 0
    @function message: 1
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            errors: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            errors: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Invalid.Capability do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.Capability{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            message: term(),
            missing: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            message: :optional,
            missing: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Invalid.Content do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.Content{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            path: term(),
            reason: term(),
            received: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            path: :optional,
            reason: :optional,
            received: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Invalid.Message do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.Message{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            index: term(),
            path: term(),
            reason: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            index: :optional,
            path: :optional,
            reason: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Invalid.MessageList do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.MessageList{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            path: term(),
            reason: term(),
            received: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            path: :optional,
            reason: :optional,
            received: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Invalid.NotImplemented do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.NotImplemented{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            feature: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            feature: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Invalid.Parameter do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.Parameter{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            parameter: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            parameter: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Invalid.Provider do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.Provider{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            message: term(),
            path: term(),
            provider: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            message: :optional,
            path: :optional,
            provider: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
    @type t() :: %ReqLLM.Error.Invalid.Provider{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            message: String.t(),
            path: term(),
            provider: atom(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
  end

  public_api ReqLLM.Error.Invalid.Provider.NotImplemented do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.Provider.NotImplemented{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            path: term(),
            provider: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            path: :optional,
            provider: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
    @type t() :: %ReqLLM.Error.Invalid.Provider.NotImplemented{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            path: term(),
            provider: atom(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
  end

  public_api ReqLLM.Error.Invalid.ProviderFileReference do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.ProviderFileReference{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            expires_at: term(),
            owner: term(),
            path: term(),
            provider: term(),
            reason: term(),
            splode: term(),
            stacktrace: term(),
            status: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            expires_at: :optional,
            owner: :optional,
            path: :optional,
            provider: :optional,
            reason: :optional,
            splode: :optional,
            stacktrace: :optional,
            status: :optional,
            vars: :optional
    @type t() :: %ReqLLM.Error.Invalid.ProviderFileReference{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            expires_at: String.t() | nil,
            owner: String.t(),
            path: term(),
            provider: String.t(),
            reason: :expired | :provider_mismatch,
            splode: term(),
            stacktrace: term(),
            status: String.t() | nil,
            vars: term()
          }
  end

  public_api ReqLLM.Error.Invalid.Role do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.Role{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            path: term(),
            role: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            path: :optional,
            role: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Invalid.Schema do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Invalid.Schema{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            path: term(),
            reason: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            path: :optional,
            reason: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Unknown do
    @function exception: 0
    @function message: 1
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Unknown{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            errors: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            errors: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Unknown.Unknown do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Unknown.Unknown{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            error: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            error: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Validation do
    @function exception: 0
    @function message: 1
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Validation{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            errors: term(),
            path: term(),
            splode: term(),
            stacktrace: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            errors: :optional,
            path: :optional,
            splode: :optional,
            stacktrace: :optional,
            vars: :optional
  end

  public_api ReqLLM.Error.Validation.Error do
    @function exception: 0
    @spec exception(opts :: Keyword.t()) :: %ReqLLM.Error.Validation.Error{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            context: term(),
            path: term(),
            reason: term(),
            splode: term(),
            stacktrace: term(),
            tag: term(),
            vars: term()
          }
    @struct __exception__: :optional,
            bread_crumbs: :optional,
            class: :optional,
            context: :optional,
            path: :optional,
            reason: :optional,
            splode: :optional,
            stacktrace: :optional,
            tag: :optional,
            vars: :optional
    @type t() :: %ReqLLM.Error.Validation.Error{
            __exception__: term(),
            bread_crumbs: term(),
            class: term(),
            context: keyword(),
            path: term(),
            reason: String.t(),
            splode: term(),
            stacktrace: term(),
            tag: atom(),
            vars: term()
          }
  end
end
