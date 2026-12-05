defmodule Crew.Boxes.Box do
  @moduledoc "A machine that runs jobs: one agent, one driver (§3, §22)."
  use Crew.Schema

  @types ~w(linux-native linux-metal linux-vm mac-vz)

  schema "boxes" do
    field :name, :string
    field :type, :string
    field :driver, :string
    field :guest_arch, :string
    field :public_key, :binary, redact: true
    field :key_fingerprint, :string
    field :agent_version, :string
    field :protocol_version, :integer
    field :desired_agent_version, :string
    field :failed_agent_version, :string
    field :update_state, :map
    field :os, :string
    field :arch, :string
    field :capabilities, :map
    field :pinned_capabilities, :map
    field :needs_approval, :boolean, default: false
    field :allocatable_vcpus_override, :integer
    field :allocatable_memory_mib_override, :integer
    field :reserve_vcpus, :integer, default: 1
    field :reserve_memory_mib, :integer
    field :cpu_overcommit, :float, default: 1.5
    field :max_vms, :integer
    # The share spare jobs may use (§8.3); nil is 50.
    field :spare_pct, :integer
    field :draining, :boolean, default: false
    field :drain_reason, :string
    field :reboot_required, :boolean, default: false
    field :reboot_packages, {:array, :string}, default: []
    field :boot_id, :string
    field :os_version, :string
    field :previous_os_version, :string
    field :can_restart, :boolean, default: false
    field :reboot_requested_at, :utc_datetime_usec
    field :reboot_boot_id, :string
    field :reboot_target, :string
    field :cache_vm_reboot, :map
    field :cache_ca_generation, :integer, default: 1
    field :cache_top, {:array, :map}, default: []
    field :quarantined_until, :utc_datetime_usec
    field :image_refused_at, :utc_datetime_usec
    field :consecutive_failures, :integer, default: 0
    field :firewall_ok, :boolean, default: false
    field :virtualized, :boolean, default: false
    field :hypervisor_vendor, :string
    field :sleep_disabled, :boolean
    field :egress_ip, :string
    field :last_repo_ran_at, :map, default: %{}
    field :online_at, :utc_datetime_usec
    field :offline_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    field :revoked_at, :utc_datetime_usec
    timestamps()
  end

  def types, do: @types

  # Existing nested workers keep their keys and finish their jobs while draining.
  def retired?(%__MODULE__{type: "mac-vm"}), do: true
  def retired?(_box), do: false

  def draining?(box), do: box.draining or retired?(box)

  @doc """
  Whether the box's agent runs Firecracker: a Flatcar box that hasn't
  been reprovisioned onto Cloud Hypervisor. Its agent keeps working, but
  can't install a release without Firecracker, so it gets no updates
  (`Crew.Agents.Updates`). What it reports decides, since the driver it
  was accepted with stays until an admin accepts the change; before a
  report, that pinned one.
  """
  def firecracker?(%__MODULE__{capabilities: %{"driver" => driver}}) when is_binary(driver),
    do: driver == "firecracker"

  def firecracker?(%__MODULE__{driver: driver}), do: driver == "firecracker"

  @doc """
  Whether the box reports Cloud Hypervisor where it was accepted with
  Firecracker: the first report after a reprovision moved it, which
  waits for an admin (`Crew.Boxes.approve_capabilities/3`).
  """
  def moved_to_cloud_hypervisor?(%__MODULE__{driver: "firecracker", capabilities: caps}),
    do: (caps || %{})["driver"] == "cloud-hypervisor"

  def moved_to_cloud_hypervisor?(_box), do: false

  @doc """
  Whether the box's driver is known: it has reported its capabilities,
  or an admin accepted a driver. One that has joined but not reported
  yet may be a Firecracker agent (`firecracker?/1` can't tell).
  """
  def driver_known?(%__MODULE__{capabilities: %{"driver" => driver}}) when is_binary(driver),
    do: true

  def driver_known?(%__MODULE__{driver: driver}), do: is_binary(driver)
end
