defmodule CrewAgent.ReporterTest do
  @moduledoc """
  What the reporter sends without being asked (§10.4), on a Cloud
  Hypervisor box with a fake crew-vmctl and fake /sys, /dev and /proc
  trees.
  """
  use ExUnit.Case, async: false

  import CrewAgent.TestEvents

  alias CrewAgent.{Config, ElfFixtures, FakeVmctl, Images, Reporter}

  setup do
    base = Config.get()
    # Unix socket paths are short on macOS.
    tmp = if match?({:unix, :darwin}, :os.type()), do: "/private/tmp", else: "/tmp"
    root = "#{tmp}/crp#{System.unique_integer([:positive])}"
    data = Path.join(root, "data")
    File.mkdir_p!(Path.join(data, "vms"))

    for {path, body} <- [
          {"sys/devices/system/cpu/online", "0-7\n"},
          {"proc/meminfo", "MemTotal:       16384000 kB\nMemAvailable:   12000000 kB\n"}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      File.write!(Path.join(root, path), body)
    end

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

    on_exit(fn ->
      Config.put(base)
      File.rm_rf!(root)
    end)

    attach()
    %{config: config}
  end

  defp vmctl(config, info) do
    start_supervised!(
      {FakeVmctl,
       {config.vmctl_socket,
        fn
          %{"verb" => "info"} -> %{"ok" => true, "info" => info}
          _ -> %{"ok" => true}
        end, self()}}
    )
  end

  defp quiet?(pid, type) do
    :sys.get_state(pid)

    receive do
      {:outbox_deliver, %CrewProtocol.Event{type: ^type}, _} -> false
    after
      100 -> true
    end
  end

  # Whether Crew may reboot the host comes from crew-vmctl (§12.1), which
  # may not answer yet when the agent joins at boot.
  describe "box.reboot's can_restart" do
    test "goes again once crew-vmctl answers, at the next look at the capabilities", ctx do
      pid = start_supervised!(Reporter)
      Reporter.report_now()
      assert %{can_restart: false} = await("box.reboot", fn _ -> true end, 3_000).payload

      vmctl(ctx.config, %{"can_reboot" => true})
      send(pid, :capabilities)
      assert %{can_restart: true} = await("box.reboot", fn _ -> true end, 3_000).payload

      # Unchanged: nothing more to say.
      send(pid, :capabilities)
      assert quiet?(pid, "box.reboot")
    end

    test "isn't sent again while crew-vmctl's answer stays the same", ctx do
      vmctl(ctx.config, %{"can_reboot" => false})
      pid = start_supervised!(Reporter)
      Reporter.report_now()
      assert %{can_restart: false} = await("box.reboot", fn _ -> true end, 3_000).payload

      send(pid, :capabilities)
      assert quiet?(pid, "box.reboot")
    end
  end

  # An image prepared before the box moved to Cloud Hypervisor, whose
  # x86-64 kernel has no PVH entry (CrewAgent.Images.usable/2): the
  # inventory says it failed, and image.state says why, since the
  # inventory carries no reason.
  test "an image the box can't boot goes as failed, with why", ctx do
    config = ctx.config
    Application.put_env(:crew_agent, :guest_arch, "x64")
    on_exit(fn -> Application.delete_env(:crew_agent, :guest_arch) end)

    ids =
      for kernel <- [ElfFixtures.kernel(pvh: false), ElfFixtures.kernel(pvh: true)] do
        id = CrewProtocol.uuid7()
        d = Images.dir(config, id)
        File.mkdir_p!(d)
        File.write!(Path.join(d, "kernel"), kernel)
        for f <- ["rootfs.ext4", "ready"], do: File.write!(Path.join(d, f), "")
        id
      end

    [old, new] = ids
    pid = start_supervised!(Reporter)
    Reporter.report_inventory()

    images = await("box.inventory").payload.images

    assert Enum.sort(images) ==
             Enum.sort([%{id: old, state: "failed"}, %{id: new, state: "ready"}])

    state = await("image.state").payload
    assert %{image_id: ^old, state: "failed"} = state
    assert state.error =~ "isn't an ELF vmlinux with a PVH entry"
    assert quiet?(pid, "image.state")
  end
end
