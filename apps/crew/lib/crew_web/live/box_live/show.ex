defmodule CrewWeb.BoxLive.Show do
  @moduledoc """
  A box (§17.3): status, capabilities (pinned and reported, with
  approval), firewall and virtualisation, the latest metrics, what its
  agent last reported (VMs and images), recent operations, the
  reprovision Ignition for a Flatcar box (§12.2), which is also how a box
  still on Firecracker moves to Cloud Hypervisor, its usage over 30 days
  (§16.6, refreshed every minute), and revoking.
  """
  use CrewWeb, :live_view

  alias Crew.{Agents, Boxes, Metrics, Operations, Repos, Scheduler, Scope, Usage, VMs}
  alias Crew.Agents.{Releases, Updates}
  alias Crew.Boxes.Flatcar
  alias CrewWeb.UsageComponents

  @usage_days 30
  @stalled_days 7
  @usage_refresh_ms 60_000

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    box = Boxes.get!(id)
    disks = if box.type == "linux-metal", do: Boxes.disks(box)

    if connected?(socket) do
      Boxes.subscribe(box.id)
      Process.send_after(self(), :usage, @usage_refresh_ms)
    end

    {:ok,
     socket
     |> assign(:page_title, box.name)
     |> assign(:disks, disks)
     |> assign_reprovision_disks(%{})
     |> load(box)
     |> assign_reprovision_arch(default_arch(box))
     |> load_usage()}
  end

  # Its last 30 days: slower to read than the rest, so not on every sample.
  defp load_usage(socket) do
    today = Date.utc_today()

    usage =
      Usage.summary(
        socket.assigns.current_scope,
        Date.add(today, 1 - @usage_days),
        today,
        box_id: socket.assigns.box.id,
        others: :each,
        sort: :vm_s
      )

    assign(socket, :usage, usage)
  end

  defp assign_reprovision_disks(socket, params) do
    disks = socket.assigns.disks
    effective = disks && Boxes.reprovision_disks(disks, params)

    error =
      case effective && Flatcar.validate_disks(effective) do
        {:error, reason} -> Flatcar.disk_error(reason)
        _ -> nil
      end

    assign(socket,
      reprovision_os_disk: Map.get(params, "os_disk", disks && disks.os_disk),
      reprovision_data_disk: Map.get(params, "data_disk", disks && disks.data_disk),
      reprovision_disks: effective,
      reprovision_disk_error: error
    )
  end

  defp assign_reprovision_arch(socket, arch) do
    box = socket.assigns.box
    version = if box.type in Flatcar.types(), do: Boxes.reprovision_version(box, arch)
    assign(socket, reprovision_arch: arch, reprovision_version: version)
  end

  defp default_arch(%{guest_arch: "arm64"}), do: "arm64"
  defp default_arch(_), do: "amd64"

  # Everything an approval would pin (Boxes.approve_capabilities/3).
  defp proposed(caps) when is_map(caps) do
    [
      caps["driver"],
      caps["guest_arch"],
      "#{caps["vcpus"]} vCPUs",
      "#{caps["memory_mib"]} MiB",
      "#{caps["vm_area_mib"]} MiB vm area",
      "at most #{caps["max_vcpus_per_vm"]} vCPUs and #{caps["max_memory_mib_per_vm"]} MiB a VM boots with",
      "#{caps["vmm_overhead_mib"]} MiB#{page_tables(caps)} VMM overhead a VM"
    ]
    |> Enum.join(", ")
  end

  defp proposed(_), do: "nothing yet"

  # Cloud Hypervisor reports only its fixed part: placement adds the page
  # tables, 0.5% of what the VM boots with (CrewProtocol.GuestMemory).
  defp page_tables(%{"driver" => "cloud-hypervisor"}), do: " + 0.5% of boot size"
  defp page_tables(_caps), do: ""

  defp load(socket, box) do
    assign(socket,
      box: box,
      online: Agents.online?(box.id),
      metrics: Metrics.latest_box(box.id),
      stalled_flows:
        VMs.stalled_flows(box.id, DateTime.add(DateTime.utc_now(), -@stalled_days, :day)),
      inventory: VMs.inventory(box.id),
      vms: VMs.box_vms(box.id),
      allocation: VMs.allocation(box.id),
      capacity: Scheduler.capacity(box),
      spare: Scheduler.spare_capacity(box),
      spare_allocation: VMs.spare_allocation(box.id),
      readable: Repos.readable_ids(socket.assigns.current_scope),
      ops: Operations.recent_for_box(box.id, 10),
      images: box_images(box.id),
      overrides: to_form(Boxes.change_overrides(box), as: :box),
      update: Updates.status(box),
      versions: (Updates.target(box) && Releases.versions(Updates.target(box))) || [],
      fleet: Updates.target(box) && Releases.fleet_version(Updates.target(box))
    )
  end

  defp box_images(box_id) do
    images = Map.new(Crew.Images.list(), &{&1.id, &1})

    for bi <- Crew.Images.box_images(box_id), image = images[bi.image_id] do
      %{image: image, state: bi.state, progress: bi.progress, error: bi.error}
    end
  end

  defp reboot_error(:cannot_restart), do: "This box can't be rebooted from Crew."
  defp reboot_error(:no_cache_vm), do: "This box has no cache VM."
  defp reboot_error(reason), do: "Couldn't start the reboot: #{inspect(reason)}"

  # Flatcar's release notes for a flagged version (§12.1); other packages
  # are named as they are.
  defp package_link("flatcar-" <> version),
    do: "https://www.flatcar.org/releases#release-#{version}"

  defp package_link(_package), do: nil

  defp busy_count(vms), do: Enum.count(vms, &(&1.state == "busy"))

  defp stalled(1), do: "1 stalled connection"
  defp stalled(n), do: "#{n} stalled connections"

  defp stalled_days, do: @stalled_days

  defp vm_count(1, nil), do: "1 VM"
  defp vm_count(n, nil), do: "#{n} VMs"
  defp vm_count(n, max), do: "#{n} of #{max} VMs"

  attr :packages, :list, required: true

  defp packages(assigns) do
    ~H"""
    <ul class="flex flex-wrap gap-1.5">
      <li :for={p <- @packages}>
        <.link
          :if={package_link(p)}
          href={package_link(p)}
          target="_blank"
          rel="noopener"
          class="font-mono text-xs text-accent-ink underline"
        >
          {p}
        </.link>
        <span :if={!package_link(p)} class="font-mono text-xs text-ink-2">{p}</span>
      </li>
    </ul>
    """
  end

  # A repo the member can't read is named as such (§18.3).
  defp repo_name(%{repo: repo}, :all), do: repo.full_name

  defp repo_name(%{repo: repo}, ids),
    do: if(repo.id in ids, do: repo.full_name, else: "a private repo")

  defp vm_color(state) do
    case state do
      "busy" -> "running"
      "idle" -> "emerald"
      "failed" -> "rose"
      s when s in ~w(requested starting booted) -> "sky"
      _ -> "zinc"
    end
  end

  @impl true
  def handle_info(:usage, socket) do
    Process.send_after(self(), :usage, @usage_refresh_ms)
    {:noreply, load_usage(socket)}
  end

  def handle_info({event, _id}, socket) when event in [:box_changed, :box_metrics],
    do: {:noreply, load(socket, Boxes.get!(socket.assigns.box.id))}

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  # The reprovision form, so its command installs onto the disk, and names
  # the file, the download is for. An empty OS disk is the box's own, as
  # the download has it.
  def handle_event("reprovision", params, socket) do
    arch = if params["arch"] in Flatcar.arches(), do: params["arch"], else: "amd64"

    {:noreply, socket |> assign_reprovision_arch(arch) |> assign_reprovision_disks(params)}
  end

  def handle_event("approve", params, socket) do
    case Boxes.approve_capabilities(
           socket.assigns.current_scope,
           socket.assigns.box,
           params["digest"]
         ) do
      {:ok, box} ->
        {:noreply, socket |> load(box) |> put_flash(:info, "Accepted the capabilities.")}

      {:error, :stale} ->
        {:noreply,
         socket
         |> load(Boxes.get!(socket.assigns.box.id))
         |> put_flash(:error, "The box reported again meanwhile. Check what it reports now.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Only admins can do that.")}
    end
  end

  def handle_event(event, _params, socket)
      when event in ["drain", "undrain", "clear_quarantine"] do
    scope = socket.assigns.current_scope
    box = socket.assigns.box

    result =
      case event do
        "drain" -> Boxes.set_draining(scope, box, true)
        "undrain" -> Boxes.set_draining(scope, box, false)
        "clear_quarantine" -> Boxes.clear_quarantine(scope, box)
      end

    case result do
      {:ok, box} -> {:noreply, load(socket, box)}
      {:error, :unauthorized} -> {:noreply, put_flash(socket, :error, "Only admins can do that.")}
    end
  end

  def handle_event(event, _params, socket)
      when event in ["reboot", "reboot_now", "reboot_cache_vm"] do
    {target, opts} =
      case event do
        "reboot" -> {:box, []}
        "reboot_now" -> {:box, [now: true]}
        "reboot_cache_vm" -> {:cache_vm, []}
      end

    case Crew.Boxes.Reboots.request(
           socket.assigns.current_scope,
           socket.assigns.box,
           target,
           opts
         ) do
      {:ok, box} ->
        {:noreply, load(socket, box)}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Only admins can do that.")}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, reboot_error(reason))}
    end
  end

  def handle_event("overrides", %{"box" => attrs}, socket) do
    case Boxes.update_overrides(socket.assigns.current_scope, socket.assigns.box, attrs) do
      {:ok, box} ->
        {:noreply, socket |> load(box) |> put_flash(:info, "Saved #{box.name}'s capacity.")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         assign(socket, overrides: to_form(Map.put(changeset, :action, :validate), as: :box))}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Only admins can do that.")}
    end
  end

  def handle_event("pin_agent", %{"version" => version}, socket) do
    case Boxes.pin_agent_version(socket.assigns.current_scope, socket.assigns.box, version) do
      {:ok, box} ->
        message =
          if box.desired_agent_version,
            do: "Pinned #{box.name}'s agent to #{box.desired_agent_version}.",
            else: "#{box.name}'s agent follows the newest release again."

        {:noreply, socket |> load(box) |> put_flash(:info, message)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {message, _} = changeset.errors[:desired_agent_version]
        {:noreply, put_flash(socket, :error, "Can't pin it: #{message}.")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Only admins can do that.")}
    end
  end

  def handle_event("retry_agent_update", _params, socket) do
    case Boxes.retry_agent_update(socket.assigns.current_scope, socket.assigns.box) do
      {:ok, box} -> {:noreply, socket |> load(box) |> put_flash(:info, "Sent the update again.")}
      {:error, :unauthorized} -> {:noreply, put_flash(socket, :error, "Only admins can do that.")}
    end
  end

  def handle_event("kill", %{"id" => id}, socket) do
    with %VMs.VM{box_id: box_id} = vm <- VMs.get(id),
         true <- box_id == socket.assigns.box.id,
         :ok <- VMs.kill(socket.assigns.current_scope, vm) do
      {:noreply, put_flash(socket, :info, "Stopping #{vm.name}.")}
    else
      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Only admins can do that.")}

      {:error, :offline} ->
        {:noreply,
         put_flash(socket, :error, "The box is offline: the stop goes when it rejoins.")}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("revoke", _params, socket) do
    case Boxes.revoke(socket.assigns.current_scope, socket.assigns.box) do
      {:ok, box} ->
        {:noreply,
         socket |> put_flash(:info, "Revoked #{box.name}.") |> push_navigate(to: ~p"/boxes")}

      {:error, :unauthorized} ->
        {:noreply, put_flash(socket, :error, "Only admins can do that.")}
    end
  end

  defp update_label(%{state: :current}, _online), do: "Up to date"
  defp update_label(%{state: :pending, version: v}, true), do: "Update to #{v} is due"
  defp update_label(%{state: :pending, version: v}, false), do: "Updates to #{v} when it's back"
  defp update_label(%{state: :updating, version: v}, _online), do: "Installing #{v}"
  defp update_label(%{state: :restarting, version: v}, _online), do: "Restarting into #{v}"
  defp update_label(%{state: :blocked, version: v}, _online), do: "#{v} failed twice"
  defp update_label(%{state: :missing, version: v}, _online), do: "#{v}'s files aren't here"
  defp update_label(%{state: :none, target: nil}, _online), do: "Not joined yet"
  defp update_label(%{state: :none, target: t}, _online), do: "No release for #{t}"
  defp update_label(%{state: :reprovision}, _online), do: "Needs reprovisioning"

  defp update_color(:current), do: "emerald"
  defp update_color(state) when state in [:pending, :updating, :restarting], do: "sky"
  defp update_color(state) when state in [:blocked, :missing, :reprovision], do: "amber"
  defp update_color(:none), do: "zinc"

  defp reprovision_file(box, arch), do: "crew-#{box.name}-#{arch}-reprovision.ign"

  # Flatcar's own reset, on the running box: at the next boot its initrd
  # empties the root filesystem (but the SSH host keys), a new machine id
  # makes it a first boot, and Ignition runs with this file from /oem. The
  # data disk or partition isn't on the root filesystem, and the tailnet
  # node is on it (/srv/crew/tailscale). A launcher's VM is given its
  # Ignition by the launcher, which would win: it's reimaged instead.
  attr :box, :map, required: true
  attr :arch, :string, required: true
  attr :vm, :boolean, default: false

  defp reset_command(assigns) do
    ~H"""
    <div id="reprovision-reset" class="mt-4">
      <p class="mb-2 text-sm text-ink-2">
        Or in place, without the live image<span :if={@vm}>, on a VM built by hand (not a VM the launcher made)</span>:
        copy the Ignition to the box, then run this there over SSH.
      </p>
      <.command
        id="reprovision-reset-command"
        command={
          "sudo flatcar-reset --ignition-file #{reprovision_file(@box, @arch)} " <>
            "--keep-paths '/etc/ssh/ssh_host_.*' && sudo systemctl reboot"
        }
      />
      <p class="mt-2 text-xs text-ink-3">
        On the next boot Flatcar empties its root filesystem, keeping the SSH host keys, and applies the Ignition.
        Crew's data isn't on that filesystem. The box stays on the Flatcar version it runs, and afterwards only the
        break-glass key above can log in over SSH.
      </p>
    </div>
    """
  end

  # The tarballs a version's update needs for the box's target.
  defp missing_files(%{version: v, target: target}) do
    components =
      if String.starts_with?(target || "", "linux-"), do: ~w(agent cache), else: ~w(agent)

    for c <- components, do: Releases.file_name(c, v, target)
  end

  defp pin_options(versions, fleet),
    do: [{"Follow the newest (#{fleet || "none"})", ""} | Enum.map(versions, &{&1, &1})]

  @fields [
    {"vcpus", "vCPUs"},
    {"memory_mib", "Memory (MiB)"},
    {"vm_area_mib", "Clone area (MiB)"},
    {"max_vcpus_per_vm", "Most vCPUs per VM"},
    {"max_memory_mib_per_vm", "Most memory a VM boots with (MiB)"},
    {"vmm_overhead_mib", "VMM overhead per VM (MiB)"},
    {"driver", "Driver"},
    {"driver_version", "Driver version"},
    {"guest_arch", "Guest arch"}
  ]

  defp fields, do: @fields

  defp field(caps, "vmm_overhead_mib" = key), do: "#{caps[key]}#{page_tables(caps)}"
  defp field(caps, key), do: caps[key]

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} current_path={@current_path}>
      <:breadcrumb navigate={~p"/boxes"}>Boxes</:breadcrumb>
      <:breadcrumb>{@box.name}</:breadcrumb>

      <.header>
        {@box.name}
        <:subtitle>
          {@box.type} · agent {@box.agent_version || "not joined yet"}<span :if={
            @update.state in [:updating, :restarting]
          }>, updating to {@update.version}</span>
        </:subtitle>
        <:actions>
          <span id="box-status"><.box_status box={@box} online={@online} /></span>
          <%= if Scope.admin?(@current_scope) do %>
            <.button
              :if={
                @box.quarantined_until &&
                  DateTime.compare(@box.quarantined_until, DateTime.utc_now()) == :gt
              }
              id="clear-quarantine"
              size="sm"
              phx-click="clear_quarantine"
            >
              Clear quarantine
            </.button>
            <.button
              :if={!@box.draining and !Boxes.Box.retired?(@box)}
              id="drain"
              size="sm"
              phx-click="drain"
              data-confirm={"Drain #{@box.name}? It takes no new VMs, and its idle ones are stopped."}
            >
              Drain
            </.button>
            <.button
              :if={@box.draining and !Boxes.Box.retired?(@box)}
              id="undrain"
              size="sm"
              phx-click="undrain"
            >Undrain</.button>
          <% end %>
        </:actions>
      </.header>

      <.callout :if={Boxes.Box.retired?(@box)} id="retired-mac-worker" kind="warning">
        This mac-vm worker is draining. Let its jobs finish, then stop it with <code>sudo crew-box stop {@box.name}</code>. Add a mac-vz box with a new name
        and verify it can run jobs before revoking this worker.
      </.callout>

      <.callout
        :if={@online and @box.pinned_capabilities != nil and not @box.firewall_ok}
        id="firewall-unverified"
        kind="danger"
        icon="hero-shield-exclamation-mini"
      >
        <p class="font-medium">
          The agent hasn't verified the VM firewall, so Crew places no jobs on this box.
        </p>
        <p class="mt-0.5">{firewall_hint(@box)}</p>
      </.callout>

      <.callout
        :if={@box.needs_approval}
        id="needs-approval"
        kind="warning"
        icon="hero-exclamation-triangle"
      >
        <%= if @box.capabilities == @box.pinned_capabilities do %>
          The agent reports what this box has:
        <% else %>
          The agent reports capabilities that differ from the ones accepted:
        <% end %>
        {proposed(@box.capabilities)}. It gets no jobs until an admin accepts them.
        <p :if={Boxes.Box.moved_to_cloud_hypervisor?(@box)} id="driver-moved" class="mt-1">
          It moved from Firecracker to Cloud Hypervisor, as reprovisioning it does.
          Its VMs' overhead and what it offers may have changed with it.
          <span :if={@box.desired_agent_version}>
            Accepting it also clears the agent's pin to {@box.desired_agent_version}, set while it
            ran Firecracker: from here the box follows the newest release.
          </span>
        </p>
        <:actions :if={Scope.admin?(@current_scope)}>
          <.button
            id="approve-capabilities"
            size="sm"
            phx-click="approve"
            phx-value-digest={Boxes.report_digest(@box)}
            data-confirm="Accept the box's capabilities?"
          >
            Accept
          </.button>
        </:actions>
      </.callout>

      <.callout
        :if={Boxes.Box.firecracker?(@box)}
        id="needs-reprovision"
        kind="warning"
        icon="hero-arrow-path"
      >
        <p class="font-medium">
          This box still runs Firecracker. Crew runs Cloud Hypervisor on every Linux box now.
        </p>
        <p class="mt-0.5">
          Its agent keeps working, but gets no updates.
          <%= if @box.type in Flatcar.types() and Scope.admin?(@current_scope) do %>
            <a href="#reprovision" class="font-medium underline">Reprovision it</a>
            to move it to Cloud Hypervisor.
          <% else %>
            An admin reprovisions it to move it to Cloud Hypervisor.
          <% end %>
        </p>
      </.callout>

      <.callout :if={@update.state == :blocked} id="agent-update-failed" kind="warning">
        <p class="font-medium">
          Agent {@update.version} didn't take on this box twice, so it isn't sent again.
        </p>
        <p class="mt-0.5">
          The box went back to {@box.agent_version}.<span :if={@update.error}> Last time: {@update.error}</span>
        </p>
        <:actions :if={Scope.admin?(@current_scope)}>
          <.button
            id="retry-agent-update"
            size="sm"
            phx-click="retry_agent_update"
            data-confirm={"Send agent #{@update.version} to #{@box.name} again?"}
          >
            Retry
          </.button>
        </:actions>
      </.callout>

      <div class="grid gap-4 lg:grid-cols-2">
        <.panel id="agent" title="Agent">
          <:subtitle>
            Updates follow the newest release for the box's target unless an admin pins one (§20.2).
          </:subtitle>
          <dl class="grid grid-cols-2 gap-x-4 gap-y-2 text-sm">
            <dt class="text-ink-2">Running</dt>
            <dd id="agent-running" class="text-right tabular-nums text-ink">
              {@box.agent_version || "–"}<span :if={@update.target} class="text-ink-3"> · {@update.target}</span>
            </dd>
            <dt class="text-ink-2">{if @update.pinned, do: "Pinned to", else: "Follows"}</dt>
            <dd id="agent-target" class="text-right tabular-nums text-ink">
              {@update.version || "no release yet"}
            </dd>
          </dl>
          <div class="mt-4 flex flex-wrap items-center gap-2">
            <span id="agent-update-state">
              <.badge
                color={update_color(@update.state)}
                dot
                pulse={@update.state in [:updating, :restarting]}
              >
                {update_label(@update, @online)}
              </.badge>
            </span>
            <span
              :if={@update.error && @update.state != :blocked}
              id="agent-update-error"
              class="text-xs text-danger"
            >
              Last update: {@update.error}
            </span>
          </div>
          <p :if={@update.state == :missing} id="agent-files-missing" class="mt-3 text-sm text-ink-2">
            This control plane doesn't have
            <span :for={file <- missing_files(@update)} class="font-mono text-xs">{file}</span>
            any more, so it can't send them. Pin a version it has, or follow the newest; or put
            those files from the v{@update.version} GitHub release, each with its
            <span class="font-mono text-xs">.sha256</span>
            and <span class="font-mono text-xs">.sig</span>, in
            <span class="font-mono text-xs">{Releases.store_dir()}</span>
            and restart the control plane.
          </p>
          <p
            :if={Scope.admin?(@current_scope) and Boxes.Box.moved_to_cloud_hypervisor?(@box)}
            id="pin-after-approval"
            class="mt-3 text-sm text-ink-2"
          >
            Pin a version once its move to Cloud Hypervisor is accepted: accepting it clears any pin.
          </p>
          <form
            :if={
              Scope.admin?(@current_scope) and @versions != [] and not Boxes.Box.firecracker?(@box) and
                not Boxes.Box.moved_to_cloud_hypervisor?(@box)
            }
            id="pin-agent"
            phx-submit="pin_agent"
            class="mt-4 flex flex-wrap items-end gap-x-3"
          >
            <div class="w-full sm:w-64">
              <.input
                type="select"
                name="version"
                id="pin-agent-version"
                label="Agent version"
                value={@box.desired_agent_version || ""}
                options={pin_options(@versions, @fleet)}
              />
            </div>
            <div class="mb-3"><.button type="submit" size="sm">Save</.button></div>
          </form>
        </.panel>

        <.panel id="capabilities" title="Capabilities">
          <:subtitle>Pinned at enrollment; placement uses these.</:subtitle>
          <dl :if={@box.pinned_capabilities} class="grid grid-cols-2 gap-x-4 gap-y-2 text-sm">
            <%= for {key, label} <- fields() do %>
              <dt class="text-ink-2">{label}</dt>
              <dd class="text-right tabular-nums text-ink">{field(@box.pinned_capabilities, key)}</dd>
            <% end %>
          </dl>
          <p :if={is_nil(@box.pinned_capabilities)} class="text-sm text-ink-3">
            The agent hasn't reported yet.
          </p>
          <div class="mt-4 flex flex-wrap gap-2">
            <.badge color={if @box.firewall_ok, do: "emerald", else: "rose"} dot>
              {if @box.firewall_ok, do: "Firewall verified", else: "Firewall not verified"}
            </.badge>
            <.badge :if={@box.virtualized} color="sky">
              Virtualized{if @box.hypervisor_vendor, do: " (#{@box.hypervisor_vendor})"}
            </.badge>
            <.badge :if={@box.sleep_disabled == false} color="amber">
              Sleep is on: jobs pause when the Mac sleeps
            </.badge>
          </div>
        </.panel>

        <.panel id="metrics" title="Now">
          <div :if={@metrics} class="space-y-3">
            <.capacity_bar label="CPU" value={Float.round(@metrics.cpu_pct, 1)} max={100} unit="%" />
            <.capacity_bar
              label="Memory (MiB)"
              value={@metrics.mem_used_mib}
              max={@metrics.mem_total_mib}
            />
            <.capacity_bar
              label="Disk (MiB)"
              value={@metrics.disk_used_mib}
              max={@metrics.disk_total_mib}
            />
            <p class="text-xs text-ink-3">
              Load {@metrics.load1} · {@metrics.vms_running} VMs running · {@metrics.vm_area_free_mib} MiB clone area free
            </p>
          </div>
          <p :if={is_nil(@metrics)} class="text-sm text-ink-3">No metrics yet.</p>
          <p
            :if={@box.type == "mac-vz"}
            id="stalled-flows"
            class={["mt-3 text-xs", if(@stalled_flows > 0, do: "text-ink", else: "text-ink-3")]}
          >
            {stalled(@stalled_flows)} reset in the last {stalled_days()} days
          </p>
        </.panel>

        <.panel
          :if={
            @box.reboot_required or @box.reboot_target == "box" or
              Crew.Boxes.Reboots.rolled_back?(@box)
          }
          id="reboot"
          title="Reboot"
        >
          <:subtitle>
            Updates are applied; they take effect on the next boot, which an admin starts (§12.1).
          </:subtitle>
          <div class="space-y-3 text-sm">
            <p :if={@box.reboot_target == "box"} class="font-medium text-ink">
              Rebooting{if @vms != [],
                do: ": waiting for #{length(@vms)} VMs to finish (the box is drained)",
                else: "."}
            </p>
            <p :if={Crew.Boxes.Reboots.rolled_back?(@box)} class="text-warning">
              The update was rolled back: the box came back on {@box.os_version}.
            </p>
            <div :if={@box.reboot_required} class="space-y-1.5">
              <p class="text-ink-2">Waiting for a reboot:</p>
              <.packages packages={@box.reboot_packages} />
            </div>
            <div
              :if={Scope.admin?(@current_scope) and @box.can_restart and @box.reboot_target != "box"}
              class="flex gap-2"
            >
              <.button
                id="reboot-box"
                size="sm"
                phx-click="reboot"
                data-confirm={"Drain #{@box.name} and reboot it once its jobs are done?"}
              >
                Reboot
              </.button>
              <.button
                id="reboot-box-now"
                size="sm"
                variant="danger_outline"
                phx-click="reboot_now"
                data-confirm={"Reboot #{@box.name} now? #{busy_count(@vms)} running jobs fail."}
              >
                Reboot now
              </.button>
            </div>
          </div>
        </.panel>

        <.panel :if={@box.type == "mac-vz" and @box.cache_vm_reboot} id="cache-vm" title="Cache VM">
          <:subtitle>The registry cache's VM on this Mac (§15.6).</:subtitle>
          <div class="space-y-3 text-sm">
            <p :if={@box.reboot_target == "cache_vm"} class="font-medium text-ink">
              Restarting{if @vms != [],
                do: ": waiting for #{length(@vms)} VMs to finish (the box is drained)",
                else: "."}
            </p>
            <div :if={@box.cache_vm_reboot["required"]} class="space-y-1.5">
              <p class="text-ink-2">Waiting for a reboot:</p>
              <.packages packages={@box.cache_vm_reboot["packages"] || []} />
            </div>
            <p :if={!@box.cache_vm_reboot["required"]} class="text-ink-3">Up to date.</p>
            <div :if={Scope.admin?(@current_scope)} class="space-y-1.5">
              <p class="text-ink-2">
                To update its crew_cache, or recover it: download its
                <.link
                  href={~p"/boxes/#{@box.id}/cachevm-reprovision.ign"}
                  class="font-medium text-accent-ink underline"
                >Ignition</.link>
                (the newest release, no secrets), then on the Mac:
              </p>
              <.command
                id="cachevm-reimage-command"
                command={"sudo crew-box reimage crew-#{@box.name}-cachevm-reprovision.ign cachevm"}
              />
            </div>
            <.button
              :if={Scope.admin?(@current_scope) and @box.reboot_target != "cache_vm"}
              id="reboot-cache-vm"
              size="sm"
              phx-click="reboot_cache_vm"
              data-confirm={"Drain #{@box.name} and restart its cache VM once its jobs are done?"}
            >
              Reboot cache VM
            </.button>
          </div>
        </.panel>

        <.panel id="vms" title="VMs" padded={false} class="lg:col-span-2">
          <:subtitle>
            <span id="allocation">
              {@allocation.vcpus} of {if @capacity, do: trunc(@capacity.vcpus), else: "–"} vCPUs · {gib(
                @allocation.memory_mib
              )} of {if @capacity, do: gib(@capacity.memory_mib), else: "–"} GiB memory allocated
            </span>
          </:subtitle>
          <ul class="divide-y divide-line text-sm">
            <li
              :for={vm <- @vms}
              id={"vm-#{vm.id}"}
              class="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-x-4 gap-y-1 px-5 py-2.5 sm:grid-cols-[minmax(0,2fr)_minmax(0,1.5fr)_auto_auto]"
            >
              <span class="truncate font-mono text-xs text-ink">{vm.name}</span>
              <span class="truncate text-ink-2 max-sm:order-last">{repo_name(vm, @readable)}</span>
              <span class="tabular-nums text-xs text-ink-3 max-sm:hidden">
                {vm.vcpus} vCPU · {gib(vm.memory_mib)} GiB
              </span>
              <span class="flex items-center justify-end gap-3">
                <.badge :if={vm.spare} size="sm" data-tier="spare">spare</.badge>
                <.badge
                  color={vm_color(vm.state)}
                  dot
                  pulse={vm.state in ~w(requested starting booted busy)}
                  size="sm"
                >
                  {vm.state}{if vm.fail_reason, do: " · #{vm.fail_reason}"}
                </.badge>
                <button
                  :if={Scope.admin?(@current_scope) and vm.state != "destroyed"}
                  id={"kill-#{vm.id}"}
                  type="button"
                  phx-click="kill"
                  phx-value-id={vm.id}
                  data-confirm={"Kill #{vm.name}? Its job fails."}
                  class="text-xs text-danger underline-offset-2 hover:underline"
                >
                  Kill
                </button>
              </span>
            </li>
            <li :if={@vms == []} class="px-5 py-3 text-ink-3">No VMs.</li>
          </ul>
        </.panel>

        <UsageComponents.box_panel summary={@usage} />

        <.panel id="images" title="Images" padded={false}>
          <ul class="divide-y divide-line text-sm">
            <li :for={i <- @images} class="flex items-center justify-between gap-3 px-5 py-2.5">
              <span class="truncate text-ink">{i.image.version}
              <span class="text-ink-3">· {i.image.arch}</span></span>
              <span class={["text-xs", (i.state == "failed" && "text-danger") || "text-ink-3"]}>
                {i.state}{if i.state in ~w(downloading verifying converting), do: " · #{i.progress}%"}{if i.error,
                  do: " · #{i.error}"}
              </span>
            </li>
            <li :if={@images == []} class="px-5 py-3 text-ink-3">No images yet.</li>
          </ul>
        </.panel>

        <.panel :if={Scope.admin?(@current_scope)} id="capacity" title="Capacity">
          <:subtitle>
            Overrides for what placement offers job VMs (§8.3). Empty means the default.
          </:subtitle>
          <dl
            :if={@capacity}
            id="capacity-held"
            class="mb-4 grid grid-cols-[auto_minmax(0,1fr)] gap-x-3 gap-y-1 text-sm"
          >
            <dt class="text-ink-3">All VMs</dt>
            <dd id="capacity-all" class="tabular-nums text-ink">
              {vm_count(@allocation.count, @spare.box_max_vms)} · {@allocation.vcpus} of {trunc(
                @capacity.vcpus
              )} vCPUs · {gib(@allocation.memory_mib)} of {gib(@capacity.memory_mib)} GiB
            </dd>
            <dt class="text-ink-3">Spare VMs</dt>
            <dd id="capacity-spare" class="tabular-nums text-ink">
              {vm_count(@spare_allocation.count, @spare.max_vms)} · {@spare_allocation.vcpus} of {trunc(
                @spare.vcpus
              )} vCPUs · {gib(@spare_allocation.memory_mib)} of {gib(@spare.memory_mib)} GiB
              <span class="text-ink-3">({@spare.pct}% share)</span>
            </dd>
          </dl>
          <.form for={@overrides} id="overrides" phx-submit="overrides" class="grid grid-cols-2 gap-3">
            <.input field={@overrides[:allocatable_vcpus_override]} type="number" label="vCPUs" />
            <.input
              field={@overrides[:allocatable_memory_mib_override]}
              type="number"
              label="Memory (MiB)"
            />
            <.input field={@overrides[:reserve_vcpus]} type="number" label="Reserved vCPUs" />
            <.input
              field={@overrides[:reserve_memory_mib]}
              type="number"
              label="Reserved memory (MiB)"
            />
            <.input
              field={@overrides[:cpu_overcommit]}
              type="number"
              step="0.1"
              label="CPU overcommit"
            />
            <.input field={@overrides[:max_vms]} type="number" label="Most VMs" />
            <.input
              field={@overrides[:spare_pct]}
              type="number"
              min="0"
              max="100"
              placeholder="50"
              label="Spare share (%)"
            />
            <div class="col-span-2"><.button type="submit" size="sm">Save</.button></div>
          </.form>
        </.panel>

        <.panel id="inventory" title="Agent's inventory" padded={false}>
          <:subtitle>What the agent last reported.</:subtitle>
          <%= if @inventory do %>
            <ul class="divide-y divide-line text-sm">
              <li :for={vm <- @inventory.vms} class="flex justify-between gap-3 px-5 py-2.5">
                <span class="truncate font-mono text-xs text-ink">{vm.vm_id}</span>
                <span class="text-ink-2">{if vm.alive, do: "running", else: "exited"}</span>
              </li>
              <li :for={image <- @inventory.images} class="flex justify-between gap-3 px-5 py-2.5">
                <span class="truncate font-mono text-xs text-ink">image {image.id}</span>
                <span class="text-ink-2">{image.state}</span>
              </li>
              <li :if={@inventory.vms == [] and @inventory.images == []} class="px-5 py-3 text-ink-3">
                No VMs or images.
              </li>
            </ul>
          <% else %>
            <p class="px-5 py-4 text-sm text-ink-3">
              Nothing reported since the control plane started.
            </p>
          <% end %>
        </.panel>

        <.panel id="operations" title="Recent commands" padded={false}>
          <ul class="divide-y divide-line text-sm">
            <li :for={op <- @ops} class="flex justify-between gap-3 px-5 py-2.5">
              <span class="text-ink">{action_label(op.command)}</span>
              <span class={[
                "text-xs",
                op.status == "failed" && "text-danger",
                op.status != "failed" && "text-ink-3"
              ]}>
                {op.status}{if op.error, do: ": #{op.error}"}
              </span>
            </li>
            <li :if={@ops == []} class="px-5 py-3 text-ink-3">None yet.</li>
          </ul>
        </.panel>
      </div>

      <.panel
        :if={Scope.admin?(@current_scope) and @box.type in Flatcar.types()}
        id="reprovision"
        title="Reprovision"
      >
        <:subtitle>
          For a new OS disk over this box's data disk, to recover it. The Ignition holds no join token or Tailscale key:
          the box keeps its agent, identity and tailnet node from the data disk, moves to the release the Ignition brings if
          that's newer, and Flatcar updates itself from there.
        </:subtitle>
        <div
          :if={Boxes.Box.firecracker?(@box)}
          id="reprovision-migration"
          class="mb-4 space-y-1.5 text-sm text-ink-2"
        >
          <p class="font-medium text-ink">
            This is how the box moves from Firecracker to Cloud Hypervisor.
          </p>
          <p :if={@reprovision_version}>
            The Ignition brings Crew {@reprovision_version}, which the box installs as it boots.
          </p>
          <p :if={!@reprovision_version} class="text-danger">
            This control plane has no release for {Flatcar.target(@reprovision_arch)}, so the Ignition can't move it.
          </p>
          <p>
            Drain it first: jobs running when it reboots are lost. It keeps its name, identity and data.
            When it reconnects it reports Cloud Hypervisor and gets no jobs until an admin
            accepts the change at the top of this page. Then undrain it.
          </p>
        </div>
        <form
          id="reprovision-form"
          action={~p"/boxes/#{@box.id}/reprovision.ign"}
          method="get"
          phx-change="reprovision"
          class="flex flex-wrap items-end gap-x-3"
        >
          <div class="w-40">
            <.input
              type="select"
              name="arch"
              id="reprovision-arch"
              label="Architecture"
              value={@reprovision_arch}
              options={[{"x86_64 (amd64)", "amd64"}, {"arm64", "arm64"}]}
            />
          </div>
          <div :if={@disks} class="w-full sm:w-72">
            <.input
              name="os_disk"
              id="reprovision-os-disk"
              label="OS disk"
              value={@reprovision_os_disk}
              placeholder="/dev/disk/by-id/nvme-…"
              autocomplete="off"
            />
          </div>
          <div :if={@disks && @disks.disk_layout == "separate"} class="w-full sm:w-56">
            <.input
              name="data_disk"
              id="reprovision-data-disk"
              label="Data disk"
              value={@reprovision_data_disk}
              placeholder="/dev/sdb"
              autocomplete="off"
            />
          </div>
          <div class="w-full min-w-0 sm:w-auto sm:flex-1">
            <.input
              name="ssh_keys"
              id="reprovision-ssh-key"
              label="Break-glass SSH key (optional)"
              value=""
              placeholder="ssh-ed25519 AAAA… you@laptop"
              class="input font-mono text-xs"
            />
          </div>
          <div class="mb-3">
            <.button
              type="submit"
              size="sm"
              icon="hero-arrow-down-tray-micro"
              disabled={@reprovision_disk_error != nil}
            >
              Download Ignition
            </.button>
          </div>
        </form>
        <%= if @box.type == "linux-metal" do %>
          <p :if={@disks.disk_layout == "one"} class="mb-2 text-sm text-ink-2">
            Crew's data is partition 10 of the OS disk. Reinstalling with this Ignition keeps it;
            installing Flatcar any other way erases it.
          </p>
          <%= cond do %>
            <% @reprovision_disk_error -> %>
              <p role="alert" class="text-sm text-danger">{@reprovision_disk_error}</p>
            <% is_nil(@reprovision_disks.os_disk) -> %>
              <p class="text-sm text-ink-2">
                Enter the OS disk's /dev/disk/by-id/ path to see the install command.
              </p>
            <% true -> %>
              <p class="mb-2 text-sm text-ink-2">Run this from Flatcar's live image.</p>
              <.command
                id="reprovision-command"
                command={
                  Flatcar.install_command(
                    @reprovision_disks.os_disk,
                    reprovision_file(@box, @reprovision_arch),
                    if(@disks.disk_layout == "separate", do: @reprovision_disks.data_disk)
                  )
                }
              />
          <% end %>
          <.reset_command :if={!@reprovision_disk_error} box={@box} arch={@reprovision_arch} />
        <% else %>
          <p class="mb-2 text-sm text-ink-2">
            On the host, update its launcher first: an older one stops waiting for the box after 10 minutes, and a boot
            that moves the box to a newer release can take longer. This keeps the box, its disks and its enrollment,
            and asks for no join token.
          </p>
          <.command
            id="reprovision-launcher-update"
            command={"curl -fsSL #{Crew.Config.base_url()}/agent/linux-vm.sh | sudo sh -s"}
          />
          <p class="mb-2 mt-4 text-sm text-ink-2">Then reimage the box:</p>
          <.command
            id="reprovision-command"
            command={"sudo crew-box reimage #{reprovision_file(@box, @reprovision_arch)}"}
          />
          <div :if={@box.type == "linux-vm"}>
            <p class="mb-2 mt-4 text-sm text-ink-2">
              Or, for a VM built by hand, from Flatcar's live image in it, onto the OS disk:
            </p>
            <.command
              id="reprovision-install-command"
              command={"sudo flatcar-install -d /dev/vda -i #{reprovision_file(@box, @reprovision_arch)} && sudo reboot"}
            />
            <.reset_command box={@box} arch={@reprovision_arch} vm />
          </div>
        <% end %>
      </.panel>

      <.panel :if={Scope.admin?(@current_scope)} id="danger" title="Revoke">
        <:subtitle>
          Deletes the agent's key and drops its connection at once.
          <span :if={@box.type == "linux-native"}>
            To reuse the host, add a box with a new name, then run this on the host with that name and enter its join token.
          </span>
          <span :if={@box.type != "linux-native"}>Re-adding it needs a new join token.</span>
        </:subtitle>
        <div :if={@box.type == "linux-native"} class="mb-4">
          <.command
            id="reenroll-command"
            command={"sudo crew-worker-enroll --reenroll #{@box.name} #{Crew.Config.base_url()} NEW_NAME"}
          />
        </div>
        <.button
          id="revoke-box"
          variant="danger_outline"
          size="sm"
          phx-click="revoke"
          data-confirm={"Revoke #{@box.name}? Its agent is disconnected at once."}
        >
          Revoke {@box.name}
        </.button>
      </.panel>
    </Layouts.app>
    """
  end
end
