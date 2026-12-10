defmodule CrewProtocol.GuestMemory do
  @moduledoc """
  What a job VM boots with, so its guest sees its size's memory (§11.6
  item 2: `MemTotal` within 64 MiB of `memory_mib`).

  The guest kernel keeps part of what it's given: about 44 MiB for its
  image and early allocations, 1/64 for `struct page`, a little more per
  GiB, and swiotlb's bounce buffer, which the command line holds to 8 MiB
  (`swiotlb=4096`). Measured on vz and Firecracker (arm64) at 1 to 8 GiB:
  without this, a 2 GiB VM saw 81 MiB less and an 8 GiB one 261 MiB less.

  So a VM boots with its size plus `reserve_mib/1`, and placement counts
  that reserve with the VMM's overhead (§8.3). crew-vmctl has the same
  formula (`vmctl.BootMiB`), and boots a Cloud Hypervisor guest with it
  rounded up to a multiple of 2 MiB (`cloudMemoryMiB`), so with 1 MiB
  more when it's odd.

  A Cloud Hypervisor VM's cgroup also holds the host's page tables for
  guest memory, which grow with it. Measured on a Debian 13 KVM host
  with direct I/O, every guest page touched and no huge pages, it held
  beyond guest RAM: 22 and 31 MiB at 2 GiB (2 and 32 vCPUs), 47 and 56
  at 8 GiB (4 and 32), 81 at 16 GiB (8), and 147 and 152 at 32 GiB (16
  and 32, 97% of guest memory touched). That's 0.41% of the boot size,
  the page tables (two 8-byte entries per 4 KiB page), plus about 13 MiB
  and 0.3 MiB per vCPU. So that driver reports a fixed 48 MiB, which
  holds the rest at up to 32 vCPUs, and placement adds
  `page_tables_mib/2`, 0.5% of the boot size.
  """

  @doc "The MiB a VM of this size boots with on top of its size."
  @spec reserve_mib(pos_integer()) :: pos_integer()
  def reserve_mib(memory_mib) when is_integer(memory_mib) and memory_mib > 0,
    do: 48 + div(memory_mib * 37, 2000)

  @doc """
  The memory a VM of this size boots with, and what placement counts it
  booting with. crew-vmctl gives a Cloud Hypervisor guest this rounded up
  to a multiple of 2 MiB.
  """
  @spec boot_mib(pos_integer()) :: pos_integer()
  def boot_mib(memory_mib), do: memory_mib + reserve_mib(memory_mib)

  @doc """
  The MiB of host page tables placement counts for a VM of this size on
  `driver`, on top of the driver's `vmm_overhead_mib`: 0.5% of its boot
  size on Cloud Hypervisor. The other drivers aren't changed by this and
  keep their flat overhead, so it's 0 for them.
  """
  @spec page_tables_mib(String.t() | nil, pos_integer()) :: non_neg_integer()
  def page_tables_mib("cloud-hypervisor", memory_mib), do: div(boot_mib(memory_mib), 200)
  def page_tables_mib(_driver, _memory_mib), do: 0
end
