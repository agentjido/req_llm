defmodule ReqLLM.Test.CatalogFilter do
  @moduledoc false

  def allow_legacy_providers!(providers) do
    ReqLLM.Test.CatalogFixture.load_legacy!(allow: providers, deny: %{})
  end
end
