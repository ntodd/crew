defmodule CrewAgent.ConnectionTest do
  use ExUnit.Case, async: true

  alias CrewAgent.Connection
  alias CrewProtocol.Event

  @vm "0190a000-0000-7000-8000-000000000001"

  test "a control plane that doesn't know stalled_flows isn't sent it" do
    {:ok, exited} =
      Event.new("vm.exited", %{
        vm_id: @vm,
        reason: "poweroff",
        cleanup: "ok",
        stalled_flows: 2
      })

    assert %{"payload" => %{"stalled_flows" => 2, "cleanup" => "ok"}} =
             Connection.wire(exited, %{stalled_flows: true})

    old = Connection.wire(exited, %{})["payload"]
    refute Map.has_key?(old, "stalled_flows")
    # vm.exited has always had cleanup.
    assert old["cleanup"] == "ok"
  end

  test "an inventory leaves out the exit fields the control plane doesn't know" do
    exit = %{reason: "poweroff", at: 5, cleanup: "ok", stalled_flows: 2}

    {:ok, inventory} =
      Event.new("box.inventory", %{vms: [%{vm_id: @vm, alive: false, exited: exit}], images: []})

    fields = fn caps ->
      %{"payload" => %{"vms" => [%{"exited" => exited}]}} = Connection.wire(inventory, caps)
      for f <- ["cleanup", "stalled_flows"], Map.has_key?(exited, f), do: f
    end

    assert fields.(%{inventory_cleanup: true, stalled_flows: true}) == [
             "cleanup",
             "stalled_flows"
           ]

    assert fields.(%{inventory_cleanup: true}) == ["cleanup"]
    assert fields.(%{}) == []
  end
end
