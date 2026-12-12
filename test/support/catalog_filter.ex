defmodule ReqLLM.Test.CatalogFilter do
  @moduledoc false

  alias ReqLLM.Test.CatalogFixture

  def restrict_legacy_catalog!(providers) do
    if CatalogFixture.installed_models?() do
      :installed
    else
      CatalogFixture.load_legacy!(allow: providers, deny: %{})
      :filtered
    end
  end
end
