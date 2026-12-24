defmodule Plumbline.Api.ParamTransformTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.ParamTransform do
    @spec apply(Keyword.t(), [step()]) :: {Keyword.t(), [String.t()]}
    @type key() :: atom()
    @type step() ::
            {:drop, key(), message :: String.t() | nil}
            | {:enforce_constant, key(), value(), on_mismatch :: :drop | :error | :fix,
               message :: String.t()}
            | {:rename, from :: key(), to :: key(), message :: String.t() | nil}
            | {:set_default, key(), value(), message :: String.t() | nil}
            | {:transform, key(), (value() -> value()), message :: String.t() | nil}
            | {:validate, key(), (value() -> boolean()), message :: String.t()}
    @type value() :: term()
  end
end
