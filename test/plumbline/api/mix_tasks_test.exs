defmodule Plumbline.Api.MixTasksTest do
  use Plumbline.APICase, async: true

  public_api Mix.Tasks.ReqLlm.Billing do
  end

  public_api Mix.Tasks.ReqLlm.Doctor do
  end

  public_api Mix.Tasks.ReqLlm.Gen do
  end

  public_api Mix.Tasks.ReqLlm.Install do
  end

  public_api Mix.Tasks.ReqLlm.MigrationAudit do
  end

  public_api Mix.Tasks.ReqLlm.ModelCompat do
  end

  public_api Mix.Tasks.ReqLlm.ModelSupport do
  end

  public_api Mix.Tasks.ReqLlm.ProviderDrift do
  end

  public_api Mix.Tasks.Test.Livebooks do
  end
end
