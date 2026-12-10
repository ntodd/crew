defmodule CrewProtocol.GuestMemoryTest do
  use ExUnit.Case, async: true

  alias CrewProtocol.GuestMemory

  # crew-vmctl (Go) has the same table: vmctl.BootMiB.
  test "a VM boots with its size plus what the guest kernel keeps" do
    assert GuestMemory.boot_mib(1024) == 1090
    assert GuestMemory.boot_mib(2048) == 2133
    assert GuestMemory.boot_mib(4096) == 4219
    assert GuestMemory.boot_mib(8192) == 8391
    assert GuestMemory.boot_mib(32_768) == 33_422
  end

  # The kernel's share, as measured on vz and Firecracker (arm64): about
  # 44 MiB, plus 1/400 (page tables and the like), plus 1/64 for struct
  # page, plus swiotlb's 8 MiB (swiotlb=4096 on the command line).
  defp kept(boot), do: 44 + boot / 400 + boot / 64 + 8

  test "so MemTotal lands within a few MiB of the size, at every size" do
    for gib <- [1, 2, 3, 4, 6, 8, 12, 16, 24, 32, 64] do
      size = gib * 1024
      boot = GuestMemory.boot_mib(size)
      assert abs(boot - kept(boot) - size) <= 16, "#{gib} GiB"
    end
  end

  test "Cloud Hypervisor's page tables are 0.5% of what the VM boots with" do
    assert GuestMemory.page_tables_mib("cloud-hypervisor", 2048) == 10
    assert GuestMemory.page_tables_mib("cloud-hypervisor", 8192) == 41
    assert GuestMemory.page_tables_mib("cloud-hypervisor", 16_384) == 83
    assert GuestMemory.page_tables_mib("cloud-hypervisor", 32_768) == 167
  end

  # What a Cloud Hypervisor VM's cgroup held beyond guest RAM, by size and
  # vCPUs (Debian 13, direct I/O, every guest page touched, no huge
  # pages): 0.41% of the boot size, plus about 13 MiB and 0.3 per vCPU.
  @measured [
    {2048, 2, 22},
    {2048, 32, 31},
    {8192, 4, 47},
    {8192, 32, 56},
    {16_384, 8, 81},
    {32_768, 16, 147},
    {32_768, 32, 152}
  ]

  test "which, with the agent's fixed 48 MiB, holds what was measured" do
    for {size, vcpus, held} <- @measured do
      assert 48 + GuestMemory.page_tables_mib("cloud-hypervisor", size) >= held,
             "#{size} MiB, #{vcpus} vCPUs"
    end
  end

  test "the other drivers keep their flat overhead" do
    for driver <- ["firecracker", "vz", "null", nil] do
      assert GuestMemory.page_tables_mib(driver, 8192) == 0
    end
  end
end
