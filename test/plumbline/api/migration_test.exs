defmodule Plumbline.Api.MigrationTest do
  use Plumbline.APICase, async: true

  public_api ReqLLM.Migration do
    @function audit: 0
    @function audit: 1
    @spec audit(Path.t() | [Path.t()], keyword()) :: report()
    @spec deprecations() :: [map()]
    @spec exit_status(report()) :: 0 | 1 | 2
    @spec format_human(report()) :: String.t()
    @spec ledger() :: map()
    @spec migration_checks() :: [map()]
    @type report() :: %{required(String.t()) => term()}
  end
end
