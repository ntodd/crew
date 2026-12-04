defmodule CrewAgent.Reporter do
  @moduledoc """
  What the agent tells the control plane without being asked (§10.4):
  `box.capabilities`, `box.inventory` and `box.reboot` on join (and
  capabilities, or `box.reboot`'s `can_restart`, again when they
  change), and `box.metrics` every 5 s.
  """
  use GenServer

  require Logger

  alias CrewAgent.{Config, Driver, HostMetrics, Images, Outbox, VMs}
  alias CrewAgent.Driver.Firecracker
  alias CrewProtocol.Event

  @metrics_ms 5_000
  @capabilities_ms 60_000
  @sweep_ms 10 * 60_000
  # A cache VM's reboot state (§12.1): its flag, and a new boot after a
  # cachevm.restart, which clears the box's drain.
  @cache_vm_ms 30_000

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Called on every join."
  def report_now, do: GenServer.cast(__MODULE__, :report_now)
  def report_pressure(lru), do: GenServer.cast(__MODULE__, {:image_pressure, lru})
  def report_inventory, do: GenServer.cast(__MODULE__, :inventory)

  @doc """
  Something the capabilities say may have changed (the packet filter's
  verdict): look now rather than at the next minute, and send them if
  they did. A no-op when the reporter isn't running.
  """
  def capabilities_changed, do: GenServer.cast(__MODULE__, :capabilities_changed)

  @impl true
  def init(_) do
    Process.send_after(self(), :metrics, @metrics_ms)
    Process.send_after(self(), :capabilities, @capabilities_ms)
    Process.send_after(self(), :sweep, @sweep_ms)
    Process.send_after(self(), :cache_vm, @cache_vm_ms)
    {:ok, %{cpu: nil, capabilities: nil, reboot: nil}}
  end

  @impl true
  def handle_cast(:report_now, state) do
    state = send_capabilities(%{state | capabilities: nil})
    send_inventory()
    {:noreply, send_reboot(state)}
  end

  def handle_cast({:image_pressure, lru}, state) do
    send_inventory(%{image_pressure_lru: lru})
    {:noreply, state}
  end

  def handle_cast(:inventory, state) do
    send_inventory()
    {:noreply, state}
  end

  def handle_cast(:capabilities_changed, state), do: {:noreply, send_capabilities(state)}

  @impl true
  def handle_info(:metrics, state) do
    {metrics, cpu} = HostMetrics.sample(Config.get(), state.cpu)
    push("box.metrics", metrics)
    Process.send_after(self(), :metrics, @metrics_ms)
    {:noreply, %{state | cpu: cpu}}
  end

  # Exited VMs' directories go after an hour, so inventories stay small.
  def handle_info(:sweep, state) do
    VMs.sweep_exited()
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  def handle_info(:cache_vm, state) do
    Process.send_after(self(), :cache_vm, @cache_vm_ms)
    config = Config.get()

    if CrewAgent.CacheVM.configured?(config) and state.reboot != nil and
         CrewAgent.CacheVM.reboot(config) != state.reboot.cache_vm,
       do: {:noreply, send_reboot(state)},
       else: {:noreply, state}
  end

  def handle_info(:capabilities, state) do
    Process.send_after(self(), :capabilities, @capabilities_ms)
    {:noreply, state |> send_capabilities() |> recheck_restart()}
  end

  # Whether Crew may reboot the host is crew-vmctl's to say (§12.1), and
  # at boot it may not answer by the time the agent joins: it's asked
  # again with the capabilities, and box.reboot goes again when the
  # answer changes, so the restart button doesn't stay hidden until the
  # next join.
  defp recheck_restart(%{reboot: %{can_restart: was}} = state) do
    if can_restart?(Config.get()) != was, do: send_reboot(state), else: state
  end

  defp recheck_restart(state), do: state

  defp send_capabilities(state) do
    case Driver.impl().capabilities() do
      {:ok, caps} ->
        if caps != state.capabilities, do: push("box.capabilities", caps)
        %{state | capabilities: caps}

      {:error, reason} ->
        Logger.error("the driver can't report its capabilities: #{inspect(reason)}")
        state
    end
  end

  # The inventory has an image's state, not why: an image this box can't
  # boot (Images.usable/2) is "failed" there, and image.state says why,
  # as a failed prepare does, so the admin sees it on the box's page.
  defp send_inventory(extra \\ %{}) do
    config = Config.get()
    images = Images.inventory(config)
    push("box.inventory", Map.merge(%{vms: VMs.inventory(), images: images}, extra))
    for {id, why} <- Images.unusable(config), do: Images.report(id, "failed", 0, why)
    :ok
  end

  defp send_reboot(state) do
    payload = reboot_payload(Config.get())
    push("box.reboot", payload)
    %{state | reboot: payload}
  end

  @doc """
  `box.reboot` (§10.4, §12.1): this host's flag, and on a `mac-vz` box
  with a cache VM, the cache VM's (`CrewAgent.CacheVM`).
  """
  def reboot_payload(%Config{} = config) do
    %{
      required: File.exists?("/run/reboot-required"),
      packages: reboot_packages(),
      boot_id: CrewAgent.Boot.id(),
      # Through crew-vmctl, where it says Crew may reboot the host
      # (§12.1): a Flatcar box, not a shared host.
      can_restart: can_restart?(config),
      os_version: CrewAgent.Boot.os_version(),
      cache_vm: CrewAgent.CacheVM.reboot(config)
    }
  end

  defp can_restart?(config) do
    config.driver in ["firecracker", "cloud-hypervisor"] and
      Firecracker.reboot_allowed(config) == {:ok, true}
  end

  defp reboot_packages do
    case File.read("/run/reboot-required.pkgs") do
      {:ok, body} -> body |> String.split("\n", trim: true) |> Enum.take(50)
      _ -> []
    end
  end

  defp push(type, payload) do
    case Event.new(type, payload) do
      {:ok, event} ->
        Outbox.push(event)

      {:error, errors} ->
        Logger.error("invalid #{type}: #{inspect(errors) |> String.slice(0, 400)}")
    end
  end
end
