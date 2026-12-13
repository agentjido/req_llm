defmodule ReqLLM.Provider.Contract do
  @moduledoc false

  alias ReqLLM.Error.Invalid.Provider

  @legacy [
    {{:attach, 3}, "prepare_request/4"},
    {{:build_body, 1}, "build_body/4"},
    {{:encode_body, 1}, "build_body/4"},
    {{:decode_response, 1}, "decode_response/2"}
  ]

  def validate(module, functions) do
    changes =
      for {{name, arity} = key, replacement} <- @legacy, key in functions do
        "replace #{name}/#{arity} with #{replacement}"
      end

    missing =
      for {name, arity} = key <- [prepare_request: 4, decode_response: 2], key not in functions do
        "implement #{name}/#{arity}"
      end

    case changes ++ missing do
      [] ->
        :ok

      steps ->
        message = "#{inspect(module)} is incompatible with ReqLLM V2. " <> Enum.join(steps, ". ")
        {:error, Provider.exception(message: message)}
    end
  end

  def validate_compiled!(env) do
    case validate(env.module, Module.definitions_in(env.module, :def)) do
      :ok ->
        :ok

      {:error, error} ->
        raise CompileError, file: env.file, line: env.line, description: Exception.message(error)
    end
  end
end
