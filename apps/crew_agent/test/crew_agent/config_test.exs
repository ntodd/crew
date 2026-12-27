defmodule CrewAgent.ConfigTest do
  use ExUnit.Case, async: false

  alias CrewAgent.Config

  setup do
    saved = Application.fetch_env(:crew_agent, :driver)

    on_exit(fn ->
      case saved do
        {:ok, driver} -> Application.put_env(:crew_agent, :driver, driver)
        :error -> Application.delete_env(:crew_agent, :driver)
      end
    end)
  end

  # A Flatcar box enrolled before every Linux box ran Cloud Hypervisor may
  # still say firecracker in agent/env. The only VMM it has now is Cloud
  # Hypervisor, and it never reports the retired driver.
  test "a box whose settings say firecracker runs as cloud-hypervisor" do
    Application.put_env(:crew_agent, :driver, "firecracker")
    config = Config.load()
    assert config.driver == "cloud-hypervisor"
    assert Config.driver_module(config) == CrewAgent.Driver.CloudHypervisor
  end

  test "the other drivers load as they're set" do
    for driver <- ~w(cloud-hypervisor vz null) do
      Application.put_env(:crew_agent, :driver, driver)
      assert Config.load().driver == driver
    end
  end
end
