defmodule CrewAgent.ReporterTest do
  @moduledoc """
  What the reporter sends without being asked (§10.4), on a Cloud
  Hypervisor box with a fake crew-vmctl and fake /sys, /dev and /proc
  trees.
  """
  use ExUnit.Case, async: false

  import CrewAgent.TestEvents

  alias CrewAgent.{Config, ElfFixtures, Images, Reporter}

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

  defp quiet?(pid, type) do
    :sys.get_state(pid)

    receive do
      {:outbox_deliver, %CrewProtocol.Event{type: ^type}, _} -> false
    after
      100 -> true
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
    assert state.error =~ "no PVH entry"
    assert quiet?(pid, "image.state")
  end
end
