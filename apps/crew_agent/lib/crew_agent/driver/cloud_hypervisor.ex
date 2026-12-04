defmodule CrewAgent.Driver.CloudHypervisor do
  @moduledoc """
  The Linux driver (§11.3): each job VM runs under Cloud Hypervisor, on
  Flatcar boxes and native Debian/Ubuntu workers alike, in a transient
  systemd unit `crew-vm-<vm_id>` in `crew-jobs.slice`, so it outlives
  the agent (§10.7). The agent runs as `_crewagent` and holds no root powers:
  everything that needs root goes through crew-vmctl's socket
  (`native/crew-vmctl/README.md`, the contract this follows).

  What the agent does itself:
  - writes `vms/<vm_id>/fc.json`, which crew-vmctl checks against
    `vm.json` and rewrites into the jail;
  - reads the unit's cgroup for `alive?/1` and `stats/1`;
  - caps the console in the jail (`CrewAgent.Driver.CloudHypervisor.Monitor`);
  - checks §11.3's requirements, reported as features, and
    `firewall_ok` from `crew-vmctl nft-verify`.
  """
  @behaviour CrewAgent.Driver

  alias CrewAgent.{Config, HostMetrics, Images, SafeFS}
  alias CrewAgent.Driver.CloudHypervisor.{Monitor, Vmctl}

  # Cloud Hypervisor's fixed part, about 0.3 MiB a vCPU included, at up
  # to 32. Its page tables grow with the VM, and the control plane adds
  # them (CrewProtocol.GuestMemory.page_tables_mib/2). crew-vmctl's
  # CloudOverheadMiB (native/crew-vmctl/vmctl/vmjson.go) is the same number.
  @ch_overhead_mib 48
  # What placement keeps for a Flatcar box's host by default (§8.3,
  # Crew.Scheduler.Plan.allocatable_memory_mib/1): 2 GiB and 5%.
  @host_reserve_mib 2048
  @max_vcpus 32
  @min_systemd 252

  # -- crew-vmctl ------------------------------------------------------------

  @doc false
  def vmctl(req), do: Vmctl.request(Config.get().vmctl_socket, req)

  defp vmctl_ok(req) do
    case vmctl(req) do
      {:ok, resp} -> {:ok, resp}
      {:error, code, detail} -> {:error, "#{code}: #{detail}"}
    end
  end

  # -- capabilities (§8.3, §11.3) ------------------------------------------------

  @impl true
  def capabilities do
    config = Config.get()
    vcpus = cpus(config)
    memory = HostMetrics.linux_memory(read(Path.join(config.proc, "meminfo"))).total
    vcpus = min(vcpus, config.worker.vcpus || vcpus)
    memory = min(memory, config.worker.memory_mib || memory)
    {area, _free} = HostMetrics.disk(Config.vms_dir(config))
    info = info()
    {virtualized, vendor} = virtualization()
    firewall_ok = firewall_ok?()

    {:ok,
     %{
       driver: config.driver,
       driver_version: driver_version(info, config.driver),
       guest_arch: guest_arch(),
       vcpus: vcpus,
       memory_mib: max(memory, 1),
       vm_area_mib: area,
       max_vcpus_per_vm: min(vcpus, @max_vcpus),
       max_memory_mib_per_vm: ch_max_boot_mib(for_jobs(config, memory)),
       vmm_overhead_mib: @ch_overhead_mib,
       features: features(config, info),
       virtualized: virtualized,
       hypervisor_vendor: vendor,
       firewall_ok: firewall_ok
     }}
  end

  # The memory placement lets jobs have. A native worker's budget is that
  # already: its box has no reserve. A Flatcar box has no budget, and
  # placement keeps its default reserve for the host.
  defp for_jobs(%{worker: %{memory_mib: budget}}, memory) when is_integer(budget), do: memory
  defp for_jobs(_config, memory), do: memory - @host_reserve_mib - div(memory, 20)

  # All of it can go to one VM: the largest boot size b with
  # b + 48 + div(b, 200) within it. b + div(b, 200) is div(201 * b, 200),
  # so that's div(200 * (for_jobs - 48) + 199, 201).
  defp ch_max_boot_mib(for_jobs),
    do: max(div(200 * (for_jobs - @ch_overhead_mib) + 199, 201), 1)

  defp info do
    case vmctl(%{"verb" => "info"}) do
      {:ok, %{"info" => info}} -> info
      _ -> %{}
    end
  end

  defp driver_version(info, driver) do
    case info do
      %{^driver => version, "vmctl" => helper} when version != "" ->
        String.slice("#{driver} #{version}, crew-vmctl #{helper}", 0, 64)

      _ ->
        "unknown"
    end
  end

  defp firewall_ok? do
    case Monitor.firewall_ok?() do
      nil -> Monitor.verify()
      ok -> ok
    end
  end

  # §11.3's requirements, as feature codes, plus what the driver offers.
  defp features(config, info) do
    [
      {"kvm", File.exists?(Path.join(config.devfs, "kvm"))},
      {"tun", File.exists?(Path.join(config.devfs, "net/tun"))},
      {"cgroup2", File.exists?(Path.join(config.sys, "fs/cgroup/cgroup.controllers"))},
      {"xfs_reflink", xfs_reflink?(config)},
      {"systemd", (info["systemd"] || 0) >= @min_systemd},
      {"rate_limits", true}
      | site4_features(Monitor.status())
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  # site4 holds the egress address the agent learned; or there's no echo
  # service to learn it from, so site4 has the site's subnets only.
  defp site4_features(%{egress: :ok}), do: [{"site4_egress", true}]
  defp site4_features(%{egress: :not_required}), do: [{"no_egress_echo", true}]
  defp site4_features(_), do: []

  # XFS, and a reflink copy that works, in the data directory (§12.5).
  # Checked once per boot of the agent: neither changes under it.
  defp xfs_reflink?(config) do
    key = {__MODULE__, :xfs_reflink, config.data_dir}

    case :persistent_term.get(key, nil) do
      nil ->
        ok = xfs?(config.data_dir) and reflink?(Config.images_dir(config))
        :persistent_term.put(key, ok)
        ok

      ok ->
        ok
    end
  end

  defp xfs?(dir) do
    match?({"xfs\n", 0}, System.cmd("stat", ["-f", "-c", "%T", dir], stderr_to_stdout: true))
  rescue
    _ -> false
  end

  defp reflink?(dir) do
    src = Path.join(dir, ".reflink-check-#{System.unique_integer([:positive])}")
    dst = src <> ".copy"

    try do
      File.mkdir_p!(dir)
      File.write!(src, "crew")
      match?({_, 0}, System.cmd("cp", ["--reflink=always", src, dst], stderr_to_stdout: true))
    rescue
      _ -> false
    after
      File.rm(src)
      File.rm(dst)
    end
  end

  defp cpus(config) do
    case config.sys |> Path.join("devices/system/cpu/online") |> read() |> String.trim() do
      "" -> System.schedulers_online()
      online -> online |> String.split(",") |> Enum.map(&range_size/1) |> Enum.sum()
    end
  end

  defp range_size(part) do
    case String.split(part, "-") do
      [a, b] -> String.to_integer(b) - String.to_integer(a) + 1
      [_] -> 1
    end
  end

  defp guest_arch do
    if :erlang.system_info(:system_architecture) |> to_string() |> String.starts_with?("aarch64"),
      do: "arm64",
      else: "x64"
  end

  defp virtualization do
    case System.cmd("systemd-detect-virt", ["--vm"], stderr_to_stdout: true) do
      {out, 0} -> {true, out |> String.trim() |> String.slice(0, 64)}
      _ -> {false, nil}
    end
  rescue
    _ -> {false, nil}
  end

  defp read(path) do
    case File.read(path) do
      {:ok, body} -> body
      _ -> ""
    end
  end

  # -- images ---------------------------------------------------------------------

  @impl true
  def prepare_image(image), do: {:ok, image}

  # -- VMs ------------------------------------------------------------------------------

  @impl true
  def start(spec) do
    config = Config.get()
    lease = spec.net

    # Not without a verified packet filter and site4 (§14.2). Then the
    # tap and the pair: without the pair the VM's traffic is dropped, so
    # the start is aborted (§11.2).
    with :ok <- firewall_ready(),
         {:ok, _} <- vmctl_ok(%{"verb" => "tap-add", "lease_index" => lease.index}),
         {:ok, _} <- vmctl_ok(%{"verb" => "pair-add", "lease_index" => lease.index}),
         :ok <- copy_kernel(config, spec),
         :ok <-
           SafeFS.write_atomic(
             Path.join(spec.vm_dir, "fc.json"),
             Jason.encode!(fc_json(spec)),
             0o640
           ),
         {:ok, _} <- vmctl_ok(%{"verb" => "start", "vm_id" => spec.vm_id}) do
      :ok
    end
  end

  # The VM's own copy of its image's kernel, beside the clone, which
  # crew-vmctl hard-links into the jail. Not the image's: with §12.4's XFS
  # project quotas images/ and vms/ + jail/ are different projects, and
  # XFS refuses hard links between them (EXDEV). A reflink where the
  # filesystem can, else a copy (the kernel is ~50 MB).
  defp copy_kernel(config, spec) do
    dest = vm_kernel(spec)

    case System.cmd("cp", reflink_args(Images.kernel(config, spec.image.id), dest),
           stderr_to_stdout: true
         ) do
      {_, 0} -> File.chmod(dest, 0o444)
      {out, _} -> {:error, "copying the kernel: #{String.trim(out)}"}
    end
  end

  defp reflink_args(src, dest) do
    case :os.type() do
      {:unix, :darwin} -> ["-c", src, dest]
      _ -> ["--reflink=auto", src, dest]
    end
  end

  defp vm_kernel(spec), do: Path.join(spec.vm_dir, "kernel")

  defp firewall_ready do
    case Monitor.ready() do
      :ok -> :ok
      {:error, why} -> {:error, "firewall_not_ready: #{why}"}
    end
  end

  @doc """
  Asks crew-vmctl to refill site4 now (a new egress address), and the
  monitor for a verdict on it.
  """
  def refresh_site4 do
    result = vmctl_ok(%{"verb" => "site4"})
    Monitor.verify_soon()
    result
  end

  @doc """
  `vms/<vm_id>/fc.json` (§11.3): the kernel, the clone, the machine and
  the lease's tap, with host paths and the size's rate limiters.
  crew-vmctl checks every value, and starts Cloud Hypervisor from it.
  """
  def fc_json(spec) do
    lease = spec.net

    %{
      "boot-source" => %{
        "kernel_image_path" => vm_kernel(spec),
        "boot_args" => spec.boot_args
      },
      "drives" => [
        %{
          "drive_id" => "rootfs",
          "path_on_host" => spec.clone,
          "is_root_device" => true,
          "is_read_only" => false
        }
        |> put_limiter("rate_limiter", disk_limiter(spec.limits))
      ],
      "machine-config" => %{
        "vcpu_count" => spec.vcpus,
        "mem_size_mib" => spec.memory_mib,
        "smt" => false
      },
      "network-interfaces" => [
        %{
          "iface_id" => "eth0",
          "host_dev_name" => "crewt#{lease.index}",
          "guest_mac" => lease.mac
        }
        |> put_limiter("rx_rate_limiter", net_limiter(spec.limits))
        |> put_limiter("tx_rate_limiter", net_limiter(spec.limits))
      ],
      "entropy" => %{}
    }
  end

  # Limits (§7.1) are per second: a bucket holds a second's worth and
  # refills in a second. Bandwidths are in Mbit/s.
  defp bucket(nil, _), do: nil
  defp bucket(n, per_unit), do: %{"size" => n * per_unit, "refill_time" => 1000}

  defp limiter(buckets) do
    case buckets |> Enum.reject(fn {_, b} -> is_nil(b) end) |> Map.new() do
      empty when map_size(empty) == 0 -> nil
      l -> l
    end
  end

  defp disk_limiter(limits) do
    limiter(%{
      "bandwidth" => bucket(limit(limits, :disk_bandwidth_mbps), 125_000),
      "ops" => bucket(limit(limits, :disk_iops), 1)
    })
  end

  defp net_limiter(limits),
    do: limiter(%{"bandwidth" => bucket(limit(limits, :net_bandwidth_mbps), 125_000)})

  defp limit(limits, key),
    do: Map.get(limits || %{}, key) || Map.get(limits || %{}, to_string(key))

  defp put_limiter(map, _key, nil), do: map
  defp put_limiter(map, key, limiter), do: Map.put(map, key, limiter)

  @impl true
  def stop(vm_id, force) do
    case vmctl(%{"verb" => "stop", "vm_id" => vm_id, "force" => force}) do
      {:ok, _} -> :ok
      # Nothing to stop.
      {:error, "not_found", _} -> :ok
      {:error, code, detail} -> {:error, "#{code}: #{detail}"}
    end
  end

  # The unit's cgroup is there from its start until systemd is done with
  # it: past the VMM's exit (the cgroup is empty for a moment), through
  # ExecStopPost, which writes the exit record. So once it's gone, the
  # record is there.
  @impl true
  def alive?(vm_id), do: File.dir?(cgroup(vm_id))

  # crew-vmctl starts every VM's unit in crew-jobs.slice, on every box.
  defp cgroup(vm_id) do
    config = Config.get()
    Path.join([config.sys, "fs/cgroup/crew.slice/crew-jobs.slice", "crew-vm-#{vm_id}.service"])
  end

  @impl true
  def list do
    case vmctl(%{"verb" => "list"}) do
      {:ok, resp} -> {:ok, Map.get(resp, "vms", [])}
      {:error, code, detail} -> {:error, "#{code}: #{detail}"}
    end
  end

  # The host's view (§11.1): the unit's CPU since the last sample (100 is
  # one CPU) and its memory, the guest's RAM included.
  @impl true
  def stats(vm_id) do
    dir = cgroup(vm_id)

    with {:ok, cpu} <- File.read(Path.join(dir, "cpu.stat")),
         [_, usec] <- Regex.run(~r/^usage_usec (\d+)$/m, cpu),
         {:ok, mem} <- File.read(Path.join(dir, "memory.current")),
         {bytes, _} <- Integer.parse(mem) do
      usec = String.to_integer(usec)
      now = System.monotonic_time(:microsecond)
      {:ok, %{cpu_pct: cpu_pct(vm_id, usec, now), rss_mib: div(bytes, 1024 * 1024)}}
    else
      _ -> {:error, :not_running}
    end
  end

  defp cpu_pct(vm_id, usec, now) do
    table = Monitor.stats_table()

    if :ets.whereis(table) == :undefined do
      0.0
    else
      previous = :ets.lookup(table, vm_id)
      :ets.insert(table, {vm_id, usec, now})

      case previous do
        [{_, u0, t0}] when now > t0 and usec >= u0 ->
          Float.round((usec - u0) / (now - t0) * 100, 1)

        _ ->
          0.0
      end
    end
  end

  @impl true
  # The unit, the jail (and with it the clone's other link), the pair and
  # the tap. Any of them failing is an error: the agent keeps the VM's
  # lease and retries (CrewAgent.VMs.Cleanup).
  def cleanup(vm_id) do
    config = Config.get()
    dir = Config.vm_dir(config, vm_id)

    # fc.json has the guest's token in its boot args: it goes regardless.
    File.rm(Path.join(dir, "fc.json"))

    if :ets.whereis(Monitor.stats_table()) != :undefined,
      do: :ets.delete(Monitor.stats_table(), vm_id)

    with {:ok, _} <- vmctl_ok(%{"verb" => "cleanup", "vm_id" => vm_id}) do
      # The lease's pair and tap too, in case the start failed before
      # crew-vmctl recorded the lease (cleanup does the one it recorded).
      case lease_index(dir) do
        nil -> :ok
        index -> drop_lease(vm_id, index)
      end
    end
  end

  defp drop_lease(vm_id, index) do
    with {:ok, _} <- vmctl_ok(%{"verb" => "pair-del", "lease_index" => index, "vm_id" => vm_id}),
         {:ok, _} <- vmctl_ok(%{"verb" => "tap-del", "lease_index" => index, "vm_id" => vm_id}),
         do: :ok
  end

  defp lease_index(dir) do
    with {:ok, body} <- File.read(Path.join(dir, "vm.json")),
         {:ok, %{"lease_index" => index}} when is_integer(index) <- Jason.decode(body),
         do: index,
         else: (_ -> nil)
  end

  @doc """
  Every VM crew-vmctl holds something for, a unit or a jail, for the
  agent to hold against its own records at start.
  """
  @impl true
  def leftovers do
    case vmctl(%{"verb" => "list"}) do
      {:ok, resp} ->
        jails = for %{"vm_id" => id} = j <- Map.get(resp, "jails", []), do: {id, j["lease_index"]}
        leases = Map.new(jails)
        ids = Enum.uniq(Map.get(resp, "vms", []) ++ Enum.map(jails, &elem(&1, 0)))
        {:ok, Enum.map(ids, &{&1, leases[&1]})}

      {:error, code, detail} ->
        {:error, "#{code}: #{detail}"}
    end
  end

  # crew-vmctl's exit record (written by the unit's ExecStopPost), in the
  # protocol's words where it knows better than the agent: a deadline
  # kill while the agent was down, or a kill.
  @impl true
  def exit_status(vm_id) do
    case vmctl(%{"verb" => "status", "vm_id" => vm_id}) do
      {:ok, %{"vm" => %{"exited" => %{"code" => code} = record}}} when is_integer(code) ->
        {:ok, %{code: code, reason: reason(record)}}

      _ ->
        :unknown
    end
  end

  defp reason(%{"service_result" => "timeout"}), do: "killed_deadline"

  defp reason(%{"service_result" => "signal", "exit_status" => "KILL"}), do: "killed_stop"

  # `systemctl stop`: SIGTERM, and systemd counts that as clean.
  defp reason(%{"service_result" => "success", "exit_code" => "killed"}), do: "killed_stop"

  defp reason(_), do: nil

  @doc """
  Whether Crew may reboot this host, as crew-vmctl's `info` says
  (`can_reboot`): a Flatcar box is Crew's own, and a shared host's
  reboots are its operator's. `{:ok, boolean}`, or crew-vmctl's error.
  """
  def reboot_allowed(config \\ Config.get()) do
    case Vmctl.request(config.vmctl_socket, %{"verb" => "info"}) do
      {:ok, %{"info" => %{"can_reboot" => true}}} -> {:ok, true}
      {:ok, _} -> {:ok, false}
      {:error, code, detail} -> {:error, code, detail}
    end
  end

  @doc """
  `box.restart` (§12.1): crew-vmctl checks the boot id, refuses while a
  VM unit is live unless `force`, and reboots 5 s later.
  """
  def reboot(boot_id, force) do
    case vmctl(%{"verb" => "reboot", "boot_id" => boot_id, "force" => force}) do
      {:ok, %{"already" => true}} -> {:ok, %{already: true}}
      {:ok, _} -> :ok
      {:error, code, detail} -> {:error, code, detail}
    end
  end
end
