defmodule Plumbline.Api.DoctorTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Doctor do
    @function run: 0
    @spec exit_status(result()) :: 0 | 1
    @spec run(keyword()) :: result()
    @type check() :: %{required(String.t()) => String.t() | map() | nil}
    @type result() :: %{required(String.t()) => [check()] | pos_integer() | status()}
    @type status() :: String.t()
  end
end
