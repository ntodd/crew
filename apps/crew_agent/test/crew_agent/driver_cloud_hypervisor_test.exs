defmodule CrewAgent.Driver.CloudHypervisorTest do
  @moduledoc """
  The Cloud Hypervisor driver against a fake crew-vmctl and fake /sys, /dev
  and /proc trees. Real VMs are `mix test --only kvm`
  (`cloud_hypervisor_kvm_test.exs`).
  """
  use ExUnit.Case, async: false

  alias CrewAgent.{Config, FakeVmctl}
  alias CrewAgent.Driver.CloudHypervisor
  alias CrewAgent.Driver.CloudHypervisor.Monitor
  alias CrewProtocol.GuestMemory

  setup do
    base = Config.get()
    # Unix socket paths are short on macOS.
    tmp = if match?({:unix, :darwin}, :os.type()), do: "/private/tmp", else: "/tmp"
    root = "#{tmp}/cfc#{System.unique_integer([:positive])}"
    data = Path.join(root, "data")
    File.mkdir_p!(Path.join(data, "vms"))
    File.mkdir_p!(Path.join(data, "agent"))

    for {path, body} <- [
          {"sys/fs/cgroup/cgroup.controllers", "cpuset cpu io memory pids\n"},
          {"sys/devices/system/cpu/online", "0-7\n"},
          {"dev/kvm", ""},
          {"dev/net/tun", ""},
          {"proc/meminfo", "MemTotal:       16384000 kB\nMemAvailable:   12000000 kB\n"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), body)
    end

    # A Flatcar box: Cloud Hypervisor, with no native worker's budget.
    config = %{
      base
      | driver: "cloud-hypervisor",
        worker: %{vcpus: nil, memory_mib: nil},
        data_dir: data,
        vmctl_socket: Path.join(root, "vmctl.sock"),
        sys: Path.join(root, "sys"),
        devfs: Path.join(root, "dev"),
        proc: Path.join(root, "proc")
    }

    Config.put(config)
    Monitor.reset()
    :persistent_term.erase({CrewAgent.Site, :egress})

    on_exit(fn ->
      Config.put(base)
      Monitor.reset()
      :persistent_term.erase({CrewAgent.Site, :egress})
      Application.delete_env(:crew_agent, :egress_echo_url)
      File.rm_rf!(root)
    end)

    %{config: config, root: root, data: data}
  end

  defp vmctl(%{config: config}, answer \\ fn _ -> %{"ok" => true} end) do
    start_supervised!({FakeVmctl, {config.vmctl_socket, answer, self()}})
    :ok
  end

  defp spec(config, limits \\ %{}) do
    vm_id = CrewProtocol.uuid7()
    vm_dir = Config.vm_dir(config, vm_id)
    File.mkdir_p!(vm_dir)
    clone = Path.join(vm_dir, "rootfs.ext4")
    image_id = CrewProtocol.uuid7()
    image = Path.join([config.data_dir, "images", image_id])
    File.mkdir_p!(image)
    File.write!(Path.join(image, "kernel"), "the image's kernel")
    File.write!(clone, "")
    lease = CrewAgent.Net.lease(3)

    File.write!(
      Path.join(vm_dir, "vm.json"),
      Jason.encode!(%{"vm_id" => vm_id, "lease_index" => lease.index})
    )

    %{
      vm_id: vm_id,
      vcpus: 4,
      memory_mib: 8192,
      disk_gib: 60,
      limits: limits,
      image: %{id: image_id},
      clone: clone,
      boot_args: "console=ttyS0 panic=1 crew.vm=#{vm_id}",
      net: lease,
      guest_socket: Path.join(vm_dir, "guest.sock"),
      guest_token: "t",
      guest_api: "http://10.199.0.1:7777",
      deadline: System.os_time(:second) + 3600,
      console_log: Path.join(vm_dir, "console.log"),
      vm_dir: vm_dir
    }
  end

  defp cgroup(ctx, vm_id, files) do
    dir =
      Path.join([
        ctx.root,
        "sys/fs/cgroup/crew.slice/crew-jobs.slice",
        "crew-vm-#{vm_id}.service"
      ])

    File.mkdir_p!(dir)
    for {name, body} <- files, do: File.write!(Path.join(dir, name), body)
    dir
  end

  test "configured extra ranges must be covered by verified kernel prefixes", ctx do
    vmctl(ctx, fn _ -> %{"ok" => true, "site4" => %{"prefixes" => ["198.51.100.0/24"]}} end)
    Config.put(%{ctx.config | extra_blocked: ["198.51.100.12"]})
    assert Monitor.verify()
    Config.put(%{ctx.config | extra_blocked: ["198.51.100.0/23"]})
    refute Monitor.verify()
  end

  describe "start" do
    test "verifies the filter, adds the tap and the pair, writes launch.json and starts the unit, in that order",
         ctx do
      vmctl(ctx)
      spec = spec(ctx.config)
      assert :ok = CloudHypervisor.start(spec)

      # Before the monitor's first verdict, the start asks for one.
      assert [
               %{"verb" => "nft-verify"},
               %{"verb" => "tap-add", "lease_index" => 3},
               %{"verb" => "pair-add", "lease_index" => 3},
               %{"verb" => "start", "vm_id" => vm_id}
             ] = FakeVmctl.requests()

      assert vm_id == spec.vm_id
      launch = spec.vm_dir |> Path.join("launch.json") |> File.read!() |> Jason.decode!()

      # Only what crew-vmctl can't know: the rest of the VM comes from
      # vm.json and the lease (native/crew-vmctl).
      assert launch == %{"cmdline" => spec.boot_args, "limits" => %{}}
      # The command line holds the guest's token.
      launch_file = Path.join(spec.vm_dir, "launch.json")
      assert File.stat!(launch_file).mode |> Bitwise.band(0o777) == 0o640
      refute File.exists?(Path.join(spec.vm_dir, "fc.json"))

      # The kernel is the VM's own copy, beside the clone: images/ may be
      # another XFS project, which the jail can't hard-link from.
      kernel = Path.join(spec.vm_dir, "kernel")
      assert File.read!(kernel) == "the image's kernel"
      assert File.stat!(kernel).mode |> Bitwise.band(0o777) == 0o444
    end

    test "the size's limits go to crew-vmctl as they are (§7.1), which makes them rate limiters",
         ctx do
      vmctl(ctx)

      spec =
        spec(ctx.config, %{disk_iops: 3000, disk_bandwidth_mbps: 800, net_bandwidth_mbps: 1000})

      assert :ok = CloudHypervisor.start(spec)
      launch = spec.vm_dir |> Path.join("launch.json") |> File.read!() |> Jason.decode!()

      assert launch["limits"] ==
               %{"disk_iops" => 3000, "disk_bandwidth_mbps" => 800, "net_bandwidth_mbps" => 1000}

      # A limit the size doesn't have isn't there, whichever way it's keyed.
      spec = spec(ctx.config, %{"disk_iops" => nil, "net_bandwidth_mbps" => 1000})
      assert :ok = CloudHypervisor.start(spec)
      launch = spec.vm_dir |> Path.join("launch.json") |> File.read!() |> Jason.decode!()
      assert launch["limits"] == %{"net_bandwidth_mbps" => 1000}
    end

    test "a pair that can't be added aborts the start (§11.2)", ctx do
      vmctl(ctx, fn
        %{"verb" => "pair-add"} ->
          %{"ok" => false, "error" => "failed", "detail" => "nft: no table"}

        _ ->
          %{"ok" => true}
      end)

      assert {:error, "failed: nft: no table"} = CloudHypervisor.start(spec(ctx.config))
      refute Enum.any?(FakeVmctl.requests(), &(&1["verb"] == "start"))
    end

    test "a refused start is an error with crew-vmctl's code", ctx do
      vmctl(ctx, fn
        %{"verb" => "start"} ->
          %{
            "ok" => false,
            "error" => "invalid_config",
            "detail" => "launch.json: cmdline must be printable ASCII"
          }

        _ ->
          %{"ok" => true}
      end)

      assert {:error, "invalid_config: launch.json: cmdline must be printable ASCII"} =
               CloudHypervisor.start(spec(ctx.config))
    end

    test "with crew-vmctl down, it fails rather than hangs", ctx do
      assert {:error, "firewall_not_ready: unreachable: " <> _} =
               CloudHypervisor.start(spec(ctx.config))
    end
  end

  test "stop: graceful or forced; a VM that's gone is fine", ctx do
    vmctl(ctx, fn
      %{"vm_id" => "gone"} -> %{"ok" => false, "error" => "not_found", "detail" => ""}
      _ -> %{"ok" => true}
    end)

    assert :ok = CloudHypervisor.stop("a", false)
    assert :ok = CloudHypervisor.stop("a", true)
    assert :ok = CloudHypervisor.stop("gone", true)

    assert [
             %{"verb" => "stop", "vm_id" => "a", "force" => false},
             %{"verb" => "stop", "vm_id" => "a", "force" => true},
             %{"verb" => "stop", "vm_id" => "gone"}
           ] = FakeVmctl.requests()
  end

  test "alive? holds until systemd removes the unit's cgroup", ctx do
    vm_id = CrewProtocol.uuid7()
    refute CloudHypervisor.alive?(vm_id)
    dir = cgroup(ctx, vm_id, [{"cgroup.events", "populated 1\nfrozen 0\n"}])
    assert CloudHypervisor.alive?(vm_id)

    # The VMM is gone and the cgroup empty for a moment before systemd
    # runs ExecStopPost in it, which writes the exit record: still alive.
    File.write!(Path.join(dir, "cgroup.events"), "populated 0\nfrozen 0\n")
    assert CloudHypervisor.alive?(vm_id)
    File.rm_rf!(dir)
    refute CloudHypervisor.alive?(vm_id)
  end

  test "list is crew-vmctl's", ctx do
    vmctl(ctx, fn %{"verb" => "list"} -> %{"ok" => true, "vms" => ["a", "b"]} end)
    assert {:ok, ["a", "b"]} = CloudHypervisor.list()
  end

  test "stats come from the unit's cgroup: CPU since the last sample, memory now", ctx do
    start_supervised!({Monitor, interval: :manual})
    vm_id = CrewProtocol.uuid7()

    dir =
      cgroup(ctx, vm_id, [
        {"cpu.stat", "usage_usec 1000000\nuser_usec 800000\nsystem_usec 200000\n"},
        {"memory.current", "#{1100 * 1024 * 1024}\n"}
      ])

    assert {:ok, %{cpu_pct: first, rss_mib: 1100}} = CloudHypervisor.stats(vm_id)
    assert first == 0.0
    Process.sleep(200)
    File.write!(Path.join(dir, "cpu.stat"), "usage_usec 1200000\n")
    assert {:ok, %{cpu_pct: pct}} = CloudHypervisor.stats(vm_id)
    # 0.2 s of CPU in about 0.2 s: about one CPU's worth.
    assert pct > 50.0 and pct < 110.0
    assert {:error, :not_running} = CloudHypervisor.stats(CrewProtocol.uuid7())
  end

  test "how the unit ended, in the protocol's words", ctx do
    record = fn result, code, status, n ->
      %{
        "service_result" => result,
        "exit_code" => code,
        "exit_status" => status,
        "code" => n,
        "at" => 1
      }
    end

    answers = %{
      "poweroff" => record.("success", "exited", "0", 0),
      "crashed" => record.("exit-code", "exited", "1", 1),
      "deadline" => record.("timeout", "killed", "TERM", 143),
      "killed" => record.("signal", "killed", "KILL", 137),
      "stopped" => record.("success", "killed", "TERM", 143),
      "oom" => record.("oom-kill", "killed", "KILL", 137)
    }

    vmctl(ctx, fn
      %{"verb" => "status", "vm_id" => "running"} ->
        %{"ok" => true, "vm" => %{"vm_id" => "running", "state" => "active"}}

      %{"verb" => "status", "vm_id" => id} ->
        %{"ok" => true, "vm" => %{"vm_id" => id, "state" => "gone", "exited" => answers[id]}}
    end)

    assert CloudHypervisor.exit_status("running") == :unknown
    assert {:ok, %{code: 0, reason: nil}} = CloudHypervisor.exit_status("poweroff")
    assert {:ok, %{code: 1, reason: nil}} = CloudHypervisor.exit_status("crashed")

    assert {:ok, %{code: 143, reason: "killed_deadline"}} =
             CloudHypervisor.exit_status("deadline")

    assert {:ok, %{code: 137, reason: "killed_stop"}} = CloudHypervisor.exit_status("killed")
    assert {:ok, %{code: 143, reason: "killed_stop"}} = CloudHypervisor.exit_status("stopped")
    assert {:ok, %{code: 137, reason: nil}} = CloudHypervisor.exit_status("oom")
  end

  test "cleanup asks crew-vmctl, drops the lease's pair and tap, and the token's files", ctx do
    vmctl(ctx)
    spec = spec(ctx.config)
    File.write!(Path.join(spec.vm_dir, "launch.json"), "{}")
    # A VM the release before started, which wrote its token there.
    File.write!(Path.join(spec.vm_dir, "fc.json"), "{}")
    assert :ok = CloudHypervisor.cleanup(spec.vm_id)

    # Each names the VM, so crew-vmctl can refuse a lease another VM's
    # jail records.
    assert [
             %{"verb" => "cleanup", "vm_id" => vm_id},
             %{"verb" => "pair-del", "lease_index" => 3, "vm_id" => vm_id},
             %{"verb" => "tap-del", "lease_index" => 3, "vm_id" => vm_id}
           ] = FakeVmctl.requests()

    assert vm_id == spec.vm_id
    refute File.exists?(Path.join(spec.vm_dir, "launch.json"))
    refute File.exists?(Path.join(spec.vm_dir, "fc.json"))
  end

  test "cleanup is safe for a VM that never got a directory", ctx do
    vmctl(ctx)
    assert :ok = CloudHypervisor.cleanup(CrewProtocol.uuid7())
    assert [%{"verb" => "cleanup"}] = FakeVmctl.requests()
  end

  test "a cleanup that doesn't finish says so", ctx do
    spec = spec(ctx.config)
    File.write!(Path.join(spec.vm_dir, "launch.json"), "{}")

    # crew-vmctl can't be reached.
    assert {:error, "unreachable: " <> _} = CloudHypervisor.cleanup(spec.vm_id)
    # The token's file goes anyway.
    refute File.exists?(Path.join(spec.vm_dir, "launch.json"))

    for failing <- ["cleanup", "pair-del", "tap-del"] do
      stop_supervised(FakeVmctl)

      vmctl(ctx, fn
        %{"verb" => ^failing} ->
          %{"ok" => false, "error" => "failed", "detail" => "#{failing} broke"}

        _ ->
          %{"ok" => true}
      end)

      assert {:error, "failed: " <> why} = CloudHypervisor.cleanup(spec.vm_id)
      assert why =~ failing
      FakeVmctl.requests()
    end
  end

  test "leftovers are every unit and jail crew-vmctl holds", ctx do
    vmctl(ctx, fn %{"verb" => "list"} ->
      %{
        "ok" => true,
        "vms" => ["a", "b"],
        "jails" => [%{"vm_id" => "b", "lease_index" => 4}, %{"vm_id" => "c"}]
      }
    end)

    # With the lease each jail recorded, so the agent can hold it.
    assert {:ok, [{"a", nil}, {"b", 4}, {"c", nil}]} = CloudHypervisor.leftovers()
  end

  describe "capabilities" do
    defp healthy(systemd \\ 260) do
      fn
        %{"verb" => "info"} ->
          %{
            "ok" => true,
            "info" => %{
              "vmctl" => "0.1.0",
              "cloud-hypervisor" => "v54.1.0",
              "systemd" => systemd,
              "can_reboot" => true
            }
          }

        %{"verb" => "nft-verify"} ->
          %{"ok" => true}
      end
    end

    test "come from this host and crew-vmctl (§8.3, §11.3)", ctx do
      vmctl(ctx, healthy())
      {:ok, caps} = CloudHypervisor.capabilities()

      assert caps.driver == "cloud-hypervisor"
      assert caps.driver_version == "cloud-hypervisor v54.1.0, crew-vmctl 0.1.0"
      assert caps.vcpus == 8
      assert caps.memory_mib == 16_000
      assert caps.max_vcpus_per_vm == 8
      # Placement keeps 2048 + 800 for the host; 13,039 + 48 + 65 is the rest.
      assert caps.max_memory_mib_per_vm == 13_039
      assert caps.vmm_overhead_mib == 48
      assert caps.vm_area_mib > 0
      assert caps.firewall_ok
      assert caps.guest_arch in ["arm64", "x64"]
      assert "kvm" in caps.features and "tun" in caps.features and "cgroup2" in caps.features
      assert "systemd" in caps.features and "rate_limits" in caps.features
      assert {:ok, _} = CrewProtocol.Event.new("box.capabilities", caps)
    end

    # A Flatcar box has no budget: placement keeps its default reserve
    # for the host (Crew.Scheduler.Plan.allocatable_memory_mib/1), and the
    # largest VM is what fits the rest. The control plane adds the page
    # tables per VM (CrewProtocol.GuestMemory.page_tables_mib/2).
    test "on a Flatcar box, a fixed 48 MiB, and the largest VM what the host's reserve leaves holds",
         ctx do
      vmctl(ctx, healthy())

      caps_for = fn mib ->
        File.write!(Path.join(ctx.root, "proc/meminfo"), "MemTotal: #{mib * 1024} kB\n")
        {:ok, caps} = CloudHypervisor.capabilities()
        caps
      end

      for memory <- [4096, 12_345, 16_000, 65_536, 262_144] do
        caps = caps_for.(memory)
        assert caps.driver == "cloud-hypervisor"
        assert caps.memory_mib == memory
        assert caps.vmm_overhead_mib == 48
        assert {:ok, _} = CrewProtocol.Event.new("box.capabilities", caps)
        # Placement's default reserve, as the control plane counts it.
        for_jobs = memory - (2048 + floor(0.05 * memory))

        verdicts =
          for size <- div(for_jobs * 9, 10)..for_jobs do
            boot = GuestMemory.boot_mib(size)
            boots? = boot <= caps.max_memory_mib_per_vm

            fits? =
              boot + caps.vmm_overhead_mib +
                GuestMemory.page_tables_mib("cloud-hypervisor", size) <= for_jobs

            assert boots? == fits?, "#{size} MiB on a #{memory} MiB Flatcar box"
            boots?
          end

        assert true in verdicts and false in verdicts
      end
    end

    # A native worker's budget is what it offers: its box has no reserve.
    test "on a native worker, a fixed 48 MiB, and the largest VM the budget holds with page tables",
         ctx do
      vmctl(ctx, healthy())

      caps_for = fn budget ->
        Config.put(%{
          ctx.config
          | driver: "cloud-hypervisor",
            worker: %{vcpus: nil, memory_mib: budget}
        })

        {:ok, caps} = CloudHypervisor.capabilities()
        caps
      end

      # 15,873 + 48 + 79 = 16,000.
      caps = caps_for.(16_000)
      assert caps.vmm_overhead_mib == 48
      assert caps.max_memory_mib_per_vm == 15_873

      # A size boots on the box exactly when it fits the whole budget as
      # placement counts it.
      for budget <- [2048, 8192, 12_345, 16_000] do
        caps = caps_for.(budget)
        assert caps.memory_mib == budget
        assert {:ok, _} = CrewProtocol.Event.new("box.capabilities", caps)

        verdicts =
          for size <- div(budget * 9, 10)..budget do
            boot = GuestMemory.boot_mib(size)
            boots? = boot <= caps.max_memory_mib_per_vm

            fits? =
              boot + caps.vmm_overhead_mib +
                GuestMemory.page_tables_mib("cloud-hypervisor", size) <= budget

            assert boots? == fits?, "#{size} MiB on a #{budget} MiB budget"
            boots?
          end

        assert true in verdicts and false in verdicts
      end
    end

    test "say what's missing", ctx do
      vmctl(ctx, healthy(249))
      File.rm!(Path.join(ctx.root, "dev/kvm"))
      File.rm!(Path.join(ctx.root, "sys/fs/cgroup/cgroup.controllers"))
      {:ok, caps} = CloudHypervisor.capabilities()
      refute "kvm" in caps.features
      refute "cgroup2" in caps.features
      refute "systemd" in caps.features
      assert "tun" in caps.features
    end

    test "a ruleset that doesn't verify makes the box ineligible (§14.2)", ctx do
      vmctl(ctx, fn
        %{"verb" => "nft-verify"} ->
          %{"ok" => false, "error" => "nft_mismatch", "detail" => "chain forward differs"}

        req ->
          healthy().(req)
      end)

      {:ok, caps} = CloudHypervisor.capabilities()
      refute caps.firewall_ok
    end

    test "with crew-vmctl down the firewall isn't verified", _ctx do
      {:ok, caps} = CloudHypervisor.capabilities()
      refute caps.firewall_ok
      assert caps.driver_version == "unknown"
    end
  end

  describe "site4's egress address (§14.2)" do
    defp verified(egress) do
      fn
        %{"verb" => "nft-verify"} ->
          %{"ok" => true, "site4" => %{"egress" => List.wrap(egress), "prefixes" => []}}

        %{"verb" => "site4"} ->
          %{"ok" => true}

        %{"verb" => "info"} ->
          %{
            "ok" => true,
            "info" => %{"vmctl" => "x", "cloud-hypervisor" => "v54.1.0", "systemd" => 260}
          }

        _ ->
          %{"ok" => true}
      end
    end

    test "a new address is written for crew-net and loaded at once", ctx do
      vmctl(ctx, verified(nil))
      CrewAgent.Site.record_egress(ctx.config, "198.51.100.20")
      assert File.read!(Path.join([ctx.data, "agent", "egress4"])) == "198.51.100.20\n"
      assert [%{"verb" => "site4"} | _] = FakeVmctl.requests()

      # The same address again changes nothing.
      CrewAgent.Site.record_egress(ctx.config, "198.51.100.20")
      assert FakeVmctl.requests() == []
    end

    test "the agent knows it again after a restart", ctx do
      File.write!(Path.join([ctx.data, "agent", "egress4"]), "198.51.100.20\n")
      CrewAgent.Site.load_egress(ctx.config)
      assert CrewAgent.Site.egress() == "198.51.100.20"

      :persistent_term.erase({CrewAgent.Site, :egress})
      File.write!(Path.join([ctx.data, "agent", "egress4"]), "garbage\n")
      CrewAgent.Site.load_egress(ctx.config)
      assert CrewAgent.Site.egress() == nil
    end

    test "with an echo service, no VM starts until site4 holds the egress address", ctx do
      Application.put_env(:crew_agent, :egress_echo_url, "https://echo.invalid")
      vmctl(ctx, verified(nil))

      # Not learned yet.
      assert {:error, "firewall_not_ready: " <> why} = CloudHypervisor.start(spec(ctx.config))
      assert why =~ "egress"
      refute Enum.any?(FakeVmctl.requests(), &(&1["verb"] in ["tap-add", "start"]))
      {:ok, caps} = CloudHypervisor.capabilities()
      refute caps.firewall_ok
      refute "site4_egress" in caps.features
    end

    test "site4 holding another address is refreshed, then checked again", ctx do
      Application.put_env(:crew_agent, :egress_echo_url, "https://echo.invalid")
      :persistent_term.put({CrewAgent.Site, :egress}, "198.51.100.20")
      loaded = :counters.new(1, [])

      vmctl(ctx, fn
        %{"verb" => "site4"} ->
          :counters.put(loaded, 1, 1)
          %{"ok" => true}

        %{"verb" => "nft-verify"} ->
          # Every address seen: the agent's is there once site4 is refilled.
          egress =
            if :counters.get(loaded, 1) == 1,
              do: ["203.0.113.9", "198.51.100.20"],
              else: ["203.0.113.9"]

          %{"ok" => true, "site4" => %{"egress" => List.wrap(egress), "prefixes" => []}}

        req ->
          verified(nil).(req)
      end)

      assert Monitor.verify()
      assert ["nft-verify", "site4", "nft-verify"] = Enum.map(FakeVmctl.requests(), & &1["verb"])
      {:ok, caps} = CloudHypervisor.capabilities()
      assert caps.firewall_ok and "site4_egress" in caps.features
      assert :ok = CloudHypervisor.start(spec(ctx.config))
    end

    test "site4 that isn't loaded is loaded, then checked again", ctx do
      tries = :counters.new(1, [])

      vmctl(ctx, fn
        %{"verb" => "nft-verify"} ->
          :counters.add(tries, 1, 1)

          if :counters.get(tries, 1) == 1,
            do: %{"ok" => false, "error" => "site4_not_ready", "detail" => "site4 is missing x"},
            else: %{"ok" => true, "site4" => %{"prefixes" => []}}

        req ->
          verified(nil).(req)
      end)

      assert Monitor.verify()
      assert ["nft-verify", "site4", "nft-verify"] = Enum.map(FakeVmctl.requests(), & &1["verb"])
    end

    test "without an echo service the capabilities say site4 has no egress address", ctx do
      vmctl(ctx, verified(nil))
      {:ok, caps} = CloudHypervisor.capabilities()
      assert caps.firewall_ok
      assert "no_egress_echo" in caps.features
      refute "site4_egress" in caps.features
    end
  end

  describe "a filter that stops verifying (§14.2)" do
    defp filter(ctx, verdict) do
      vmctl(ctx, fn
        %{"verb" => "nft-verify"} ->
          case :counters.get(verdict, 1) do
            0 ->
              %{"ok" => true, "site4" => %{"prefixes" => []}}

            1 ->
              %{
                "ok" => false,
                "error" => "nft_mismatch",
                "detail" => "table inet crew isn't loaded"
              }

            2 ->
              %{"ok" => false, "error" => "unreachable", "detail" => "enoent"}
          end

        %{"verb" => "list"} ->
          %{"ok" => true, "vms" => ["vm-a", "vm-b"]}

        _ ->
          %{"ok" => true}
      end)
    end

    test "cuts the box's VMs off, and nothing starts until it verifies again", ctx do
      verdict = :counters.new(1, [])
      filter(ctx, verdict)
      pid = start_supervised!({Monitor, interval: :manual})
      Monitor.tick(pid)
      assert :ok = CloudHypervisor.start(spec(ctx.config))
      FakeVmctl.requests()

      # Someone flushes the ruleset.
      :counters.put(verdict, 1, 1)
      Monitor.tick(pid)
      verbs = FakeVmctl.requests()
      stops = for %{"verb" => "stop", "force" => true, "vm_id" => id} <- verbs, do: id
      assert Enum.sort(stops) == ["vm-a", "vm-b"]
      # It looked twice before it acted.
      assert Enum.count(verbs, &(&1["verb"] == "nft-verify")) == 2

      assert {:error, "firewall_not_ready: nft_mismatch: " <> _} =
               CloudHypervisor.start(spec(ctx.config))

      refute Enum.any?(FakeVmctl.requests(), &(&1["verb"] in ["tap-add", "start"]))

      :counters.put(verdict, 1, 0)
      Monitor.tick(pid)
      assert :ok = CloudHypervisor.start(spec(ctx.config))
    end

    test "a crew-vmctl that can't be reached refuses starts but kills nothing", ctx do
      verdict = :counters.new(1, [])
      :counters.put(verdict, 1, 2)
      filter(ctx, verdict)
      pid = start_supervised!({Monitor, interval: :manual})
      Monitor.tick(pid)
      refute Enum.any?(FakeVmctl.requests(), &(&1["verb"] in ["list", "stop"]))

      assert {:error, "firewall_not_ready: unreachable: " <> _} =
               CloudHypervisor.start(spec(ctx.config))
    end

    test "an egress address not yet learned holds starts back but leaves running VMs alone",
         ctx do
      Application.put_env(:crew_agent, :egress_echo_url, "https://echo.invalid")
      verdict = :counters.new(1, [])
      filter(ctx, verdict)
      pid = start_supervised!({Monitor, interval: :manual})
      Monitor.tick(pid)
      refute Enum.any?(FakeVmctl.requests(), &(&1["verb"] in ["list", "stop"]))
      assert {:error, "firewall_not_ready: " <> _} = CloudHypervisor.start(spec(ctx.config))
    end
  end

  describe "a verdict that changes" do
    test "has the reporter look at the capabilities again at once, either way", ctx do
      verdict = :counters.new(1, [])

      vmctl(ctx, fn %{"verb" => "nft-verify"} ->
        if :counters.get(verdict, 1) == 0,
          do: %{"ok" => true, "site4" => %{"egress" => []}},
          else: %{"ok" => false, "error" => "nft_mismatch", "detail" => "x"}
      end)

      # Stand in for the reporter (it runs only with a link).
      Process.register(self(), CrewAgent.Reporter)

      try do
        assert Monitor.verify()
        assert_receive {:"$gen_cast", :capabilities_changed}

        # The same verdict again: nothing to say.
        assert Monitor.verify()
        refute_receive {:"$gen_cast", :capabilities_changed}, 50

        :counters.put(verdict, 1, 1)
        refute Monitor.verify()
        assert_receive {:"$gen_cast", :capabilities_changed}
      after
        Process.unregister(CrewAgent.Reporter)
      end
    end

    test "the reporter sends box.capabilities when they've changed, and only then" do
      import CrewAgent.TestEvents
      base = Config.get()
      Config.put(%{base | driver: "null"})
      attach()
      pid = start_supervised!(CrewAgent.Reporter)
      CrewAgent.Reporter.capabilities_changed()
      assert await("box.capabilities").payload.driver == "null"
      CrewAgent.Reporter.capabilities_changed()
      :sys.get_state(pid)
      refute_receive {:outbox_deliver, %CrewProtocol.Event{type: "box.capabilities"}, _}, 100
    end

    test "with no reporter running it's a no-op" do
      assert :ok = CrewAgent.Reporter.capabilities_changed()
    end
  end

  describe "the monitor" do
    test "verifies the ruleset at start and on each tick (§14.2)", ctx do
      verdict = :counters.new(1, [])

      vmctl(ctx, fn %{"verb" => "nft-verify"} ->
        if :counters.get(verdict, 1) == 0,
          do: %{"ok" => true},
          else: %{"ok" => false, "error" => "nft_mismatch", "detail" => "x"}
      end)

      pid = start_supervised!({Monitor, interval: :manual})
      assert Monitor.tick(pid) == :ok
      assert Monitor.firewall_ok?()
      :counters.put(verdict, 1, 1)
      Monitor.tick(pid)
      refute Monitor.firewall_ok?()
    end

    test "caps every running VM's console (§11.3)", ctx do
      vmctl(ctx, fn _ -> %{"ok" => true} end)
      vm_id = CrewProtocol.uuid7()
      dir = Path.join([ctx.data, "jail", "firecracker", vm_id])
      File.mkdir_p!(dir)
      console = Path.join(dir, "console.log")
      File.write!(console, :binary.copy("x", 9 * 1024 * 1024))
      pid = start_supervised!({Monitor, interval: :manual})
      Monitor.tick(pid)
      assert File.stat!(console).size == 8 * 1024 * 1024
    end

    # Cloud Hypervisor logs a warning for each byte a guest writes to I/O
    # port 0x80, so a job decides how much goes here too.
    test "caps every running VMM's log", ctx do
      vmctl(ctx, fn _ -> %{"ok" => true} end)
      dir = Path.join([ctx.data, "jail", "firecracker", CrewProtocol.uuid7()])
      File.mkdir_p!(dir)
      stderr = Path.join(dir, "vmm.stderr")
      File.write!(stderr, :binary.copy("x", 9 * 1024 * 1024))
      pid = start_supervised!({Monitor, interval: :manual})
      Monitor.tick(pid)
      assert File.stat!(stderr).size == 8 * 1024 * 1024
    end
  end

  test "the guest's swiotlb is held to 8 MiB on every driver (CrewProtocol.GuestMemory)", ctx do
    for driver <- ["cloud-hypervisor", "vz"] do
      config = %{ctx.config | driver: driver}

      assert CrewAgent.VM.boot_args(config, CrewAgent.Net.lease(3), "id", "tok") =~
               " swiotlb=4096 "
    end
  end

  test "Cloud Hypervisor's console is ttyS0 on x64 and its PL011, ttyAMA0, on arm64", ctx do
    x64 = CrewAgent.VM.boot_args(ctx.config, CrewAgent.Net.lease(3), "id", "tok", "x64")
    arm64 = CrewAgent.VM.boot_args(ctx.config, CrewAgent.Net.lease(3), "id", "tok", "arm64")
    assert x64 =~ ~r/^console=ttyS0 /
    assert arm64 =~ ~r/^console=ttyAMA0 /
    refute arm64 =~ "ttyS0"

    for args <- [x64, arm64] do
      # Its NIC is virtio-pci on both arches, which the kernel names
      # enp0s…, and ip= configures eth0.
      assert args =~ " net.ifnames=0 "
      assert args =~ ":eth0:off "
      refute args =~ "pci=off"
      assert args =~ "panic=1 quiet loglevel=4"
      assert args =~ "crew.api=http://10.199.0.1:7777"
    end
  end

  # A job's disk goes with its VM, so its fsyncs needn't reach the host's
  # disk. Cloud Hypervisor always offers the guest a flush, and has no
  # setting that ignores one.
  test "Cloud Hypervisor guests mount their disk without write barriers", ctx do
    for arch <- ["x64", "arm64"] do
      args = CrewAgent.VM.boot_args(ctx.config, CrewAgent.Net.lease(3), "id", "tok", arch)
      assert args =~ " root=/dev/vda rw rootfstype=ext4 rootflags=nobarrier "
    end

    vz = %{ctx.config | driver: "vz"}
    refute CrewAgent.VM.boot_args(vz, CrewAgent.Net.lease(3), "id", "tok") =~ "rootflags"
  end

  # Whether Crew may reboot the host is crew-vmctl's to say (info's
  # can_reboot), not the driver's name: every Linux box is
  # cloud-hypervisor, and a Flatcar box may be rebooted, a shared host not.
  describe "box.restart (§12.1)" do
    defp host(ctx, info, reboot \\ fn _ -> %{"ok" => true} end) do
      vmctl(ctx, fn
        %{"verb" => "info"} ->
          %{
            "ok" => true,
            "info" =>
              Map.merge(
                %{"vmctl" => "x", "cloud-hypervisor" => "v54.1.0", "systemd" => 260},
                info
              )
          }

        %{"verb" => "reboot"} = req ->
          reboot.(req)
      end)
    end

    defp restart(boot \\ CrewProtocol.uuid(), force \\ false) do
      {:ok, cmd} = CrewProtocol.Command.new("box.restart", %{"boot_id" => boot, "force" => force})
      CrewAgent.Handler.handle(cmd)
    end

    test "on a box crew-vmctl may reboot, goes through its reboot, which checks the boot id",
         ctx do
      boot = CrewProtocol.uuid()

      host(ctx, %{"can_reboot" => true}, fn
        %{"boot_id" => ^boot, "force" => false} ->
          %{"ok" => false, "error" => "busy", "detail" => "2 VMs are running"}

        %{"boot_id" => ^boot, "force" => true} ->
          %{"ok" => true}

        _ ->
          %{"ok" => true, "already" => true}
      end)

      assert {:error, "busy", "2 VMs are running"} = CloudHypervisor.reboot(boot, false)
      assert :ok = CloudHypervisor.reboot(boot, true)
      assert {:ok, %{already: true}} = CloudHypervisor.reboot(CrewProtocol.uuid(), false)
      FakeVmctl.requests()

      assert :ok = restart(boot, true)
      assert [%{"verb" => "info"}, %{"verb" => "reboot", "force" => true}] = FakeVmctl.requests()
      assert {:error, "busy", _} = restart(boot, false)

      payload = CrewAgent.Reporter.reboot_payload(Config.get())
      assert payload.can_restart
      assert {:ok, _} = CrewProtocol.Event.new("box.reboot", payload)
    end

    test "isn't offered on a shared host, nor where crew-vmctl doesn't say", ctx do
      for info <- [%{"can_reboot" => false}, %{}] do
        host(ctx, info)
        assert {:error, "unsupported", _} = restart()
        refute CrewAgent.Reporter.reboot_payload(Config.get()).can_restart
        refute Enum.any?(FakeVmctl.requests(), &(&1["verb"] == "reboot"))
        stop_supervised!(FakeVmctl)
      end
    end

    test "isn't offered while crew-vmctl can't be reached" do
      assert {:error, "unreachable", _} = restart()
      refute CrewAgent.Reporter.reboot_payload(Config.get()).can_restart
    end

    test "isn't offered by the other drivers" do
      Config.put(%{Config.get() | driver: "null"})
      assert {:error, "unsupported", _} = restart()
      refute CrewAgent.Reporter.reboot_payload(Config.get()).can_restart
    end
  end
end
