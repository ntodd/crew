defmodule Crew.Boxes.Flatcar do
  @moduledoc """
  The Ignition (3.4.0) for a box that runs Flatcar Container Linux
  (§12.1, §12.2): `linux-metal` on the machine itself, or `linux-vm`
  as a VM the Linux launcher boots (`priv/agent/linux-vm.sh`). Built as a
  map, JSON-ready, as Foreman's `Boxes.Flatcar` builds it, rather than
  rendered from Butane: there's no Butane binary to ship or pin, and the
  tests read the map.

  The box gets:

  - **Flatcar's settings:** `REBOOT_STRATEGY=off`, an applied OS update
    flagged in `/run/reboot-required*` every minute, the sysctls, Docker
    masked.
  - **Tailscale** from Flatcar's sysext bakery, pinned by digest, updated
    daily and flagged like an OS update; its state on the data disk.
  - **The data disk** at `/srv/crew` (XFS, reflink, project quotas),
    formatted only when it's empty and mounted by its label, laid out
    with three quota areas (§12.4) on every boot. On a `linux-metal` box
    with one disk it's partition 10 of the OS disk, which the Ignition
    adds at a fixed start and a first boot always formats.
  - **The first boot** (`crew-provision`): the tailnet, the control
    plane, the agent's install from the release (checked against its
    SHA-256s and the release key the Ignition embeds), the enrollment,
    and then the secrets deleted.
  - **Every other boot** (`crew-agent-upgrade`): the Ignition's release,
    if it's newer than anything the data disk has had, before the agent
    starts.
  - **The agent** (`_crewagent`) and **crew_cache** (`crewcache`) as
    §10.8 has them.
  - **crew-net and crew-vmctl** (crew0, the ruleset, site4, the root
    helper's socket) are the release's own units
    (`native/crew-vmctl/etc/systemd`), which `crew-root-units` installs
    from `/srv/crew/root` at every boot.
  - **The job VMs** run Cloud Hypervisor, as every Linux box's do, in
    `crew-jobs.slice`.

  Flatcar mounts `/etc` noexec, so every script is written there 0644
  and run as `/bin/sh /etc/crew-box/<script>`. The agent and crew_cache
  run from `/srv/crew/agent/current`; what runs as root runs from
  `/srv/crew/root/current`, root's copy, since the agent can write
  `agent/`. The scripts are `priv/flatcar/`.

  **Reprovision** (`mode: :reprovision`) is the same box without a join
  token or a Tailscale key: for a new OS disk over the data disk it had,
  which keeps the agent, its identity and the tailnet node. With a
  `:release` (and then `:url` for the agent's socket), it brings the
  release the box moves to when it's newer than the data disk's.

  The pins are `images/flatcar/VERSION`'s, compiled in.
  """

  @version_file Path.expand("../../../../../images/flatcar/VERSION", __DIR__)
  @external_resource @version_file

  @pins for line <- @version_file |> File.read!() |> String.split("\n"),
            line = String.trim(line),
            line != "" and not String.starts_with?(line, "#"),
            [key, value] = String.split(line, "=", parts: 2),
            into: %{},
            do: {key, value}

  @linux_units Path.expand("../../../priv/linux/systemd", __DIR__)
  @scripts_dir Path.expand("../../../priv/flatcar", __DIR__)
  @script_names ~w(lib.sh provision.sh agent-install.sh format-data.sh quota.sh root-units.sh
                   root-install.sh agent-rollback.sh flatcar-update-check update-sysexts.sh
                   clock-sync.sh status.sh)
  # The cache VM's (§12.3): no agent, Tailscale or quotas.
  @cachevm_script_names ~w(lib.sh format-data.sh flatcar-update-check clock-sync.sh
                           cachevm-install.sh cachevm-net.sh cachevm-status.sh)
  for name <- Enum.uniq(@script_names ++ @cachevm_script_names),
      do: @external_resource(Path.join(@scripts_dir, name))

  @scripts Map.new(@script_names, &{&1, File.read!(Path.join(@scripts_dir, &1))})
  @cachevm_scripts Map.new(@cachevm_script_names, &{&1, File.read!(Path.join(@scripts_dir, &1))})

  @bakery "https://extensions.flatcar.org/extensions"
  @bakery_arch %{"amd64" => "x86-64", "arm64" => "arm64"}
  @types ~w(linux-metal linux-vm)

  # Fixed ids, so a new OS disk (reprovisioning) owns the data disk's
  # files: well clear of Flatcar's own users, core (500) and the job VMs'
  # 200000 + lease (§11.3).
  @agent_uid 9100
  @cache_uid 9101
  @crewvm_gid 9110

  @ssh_key ~r/\A(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+\/=]+( [^\r\n]*)?\z/
  @data_disk ~r"\A/dev/(?!.*\.\.)[A-Za-z0-9._:/-]{1,120}\z"
  # One link in by-id, which names the same disk on every boot: the live
  # image's /dev/nvme0n1 can be the installed system's /dev/nvme1n1. A
  # disk's, not one of its partitions' (-partN), which by-id lists too,
  # and not device mapper's, md's or LVM's, whose partitions aren't the
  # link's -part10. The characters are the ones udev keeps in a serial.
  @os_disk ~r"\A/dev/disk/by-id/(?!(?:dm|md|lvm)-)(?!.*\.\.)(?!.*-part\d+\z)[A-Za-z0-9._:#+=@-]{1,100}\z"

  # linux-metal's: /srv/crew on partition 10 of the OS disk, or on a disk
  # of its own (as before #140, and what a token without one means).
  @disk_layouts ~w(one separate)
  # Where partition 10 starts, whatever the Flatcar image's layout: well
  # past its end (8.5 GB), so ROOT grows into the rest, and the same on
  # every reinstall, which is how one finds the other's data.
  @data_start_mib 32_768
  # A one-disk box's first boot, until crew-format-data has formatted
  # partition 10: whatever's on it (an old box's /srv/crew) goes.
  @fresh_data "/etc/crew-box/fresh-data"

  @type artifact :: %{url: String.t(), sha256: String.t(), signature: String.t()}
  @type opts :: %{
          required(:mode) => :provision | :reprovision,
          required(:name) => String.t(),
          required(:type) => String.t(),
          required(:arch) => String.t(),
          optional(:data_disk) => String.t() | nil,
          optional(:disk_layout) => String.t() | nil,
          optional(:os_disk) => String.t() | nil,
          optional(:ssh_keys) => [String.t()],
          optional(:url) => String.t(),
          optional(:join_token) => String.t(),
          optional(:tailscale_auth_key) => String.t() | nil,
          optional(:release) =>
            %{version: String.t(), agent: artifact(), cache: artifact()} | nil,
          optional(:release_key) => binary() | nil,
          optional(:dev) => boolean()
        }

  @doc "The pins in `images/flatcar/VERSION`, by key."
  def pins, do: @pins

  @doc "The architectures Flatcar ships, as its release server names them."
  def arches, do: Map.keys(@bakery_arch)

  @doc "The box types that run Flatcar."
  def types, do: @types

  @doc "The data disk the launchers give their VM (§12.2)."
  def vm_data_disk, do: "/dev/vdb"

  @doc "Whether `path` is a data disk device Add box accepts (`/dev/...`)."
  def data_disk?(path), do: is_binary(path) and Regex.match?(@data_disk, path)

  @doc "Whether `path` will do as a one-disk box's OS disk: a `/dev/disk/by-id/` link."
  def os_disk?(path), do: is_binary(path) and Regex.match?(@os_disk, path)

  @doc "A `linux-metal` box's disk layouts: `one` (the default) or `separate`."
  def disk_layouts, do: @disk_layouts

  @doc "Whether `key` is one SSH public key line."
  def ssh_key?(key), do: is_binary(key) and Regex.match?(@ssh_key, key)

  @doc "The agent release target for a Flatcar arch."
  def target("amd64"), do: "linux-amd64"
  def target("arm64"), do: "linux-arm64"

  @doc """
  The Ignition config for a box (a map, JSON-ready). See `t:opts/0`;
  `:ssh_keys` go to `core`.

  `:disk_layout`, `:os_disk` and `:data_disk` are for `linux-metal` only
  (the VMs' data disk is `/dev/vdb`). With `disk_layout: "one"`, `/srv/crew`
  is partition 10 of `:os_disk`, a `/dev/disk/by-id/` link; with
  `"separate"` (or none), it's the disk at `:data_disk`.
  """
  @spec ignition(opts()) :: {:ok, map()} | {:error, atom()}
  def ignition(opts) do
    opts = Map.update(opts, :ssh_keys, [], fn keys -> Enum.map(keys || [], &String.trim/1) end)

    checks =
      [
        bad_mode: opts.mode in [:provision, :reprovision],
        bad_name: CrewProtocol.Names.box_name?(opts.name),
        bad_type: opts.type in @types,
        bad_arch: Map.has_key?(@bakery_arch, opts.arch),
        bad_uplink: uplink?(opts[:uplink]),
        bad_blocked_ranges: blocked_ranges?(opts[:extra_blocked]),
        bad_ssh_key: Enum.all?(opts.ssh_keys, &ssh_key?/1)
      ] ++ mode_checks(opts)

    case Enum.find(checks, fn {_error, ok?} -> not ok? end) do
      nil -> with :ok <- validate_disks(opts), do: {:ok, build(opts)}
      {error, false} -> {:error, error}
    end
  end

  # What a first boot needs: the control plane, the token, the release
  # and the key it's checked against. A reprovision needs no token, and a
  # release only if it brings one (release_files/1).
  defp mode_checks(%{mode: :provision} = opts),
    do: List.insert_at(release_checks(opts), 1, {:invalid_token, is_binary(opts[:join_token])})

  defp mode_checks(%{mode: :reprovision} = opts) when opts.release != nil,
    do: release_checks(opts)

  defp mode_checks(_opts), do: []

  defp release_checks(opts) do
    [
      bad_url: url?(opts[:url]),
      no_release: release?(opts[:release]),
      no_release_key: match?(<<_::binary-size(32)>>, opts[:release_key])
    ]
  end

  def uplink?(nil), do: true

  def uplink?(name),
    do:
      Regex.match?(~r/\A[A-Za-z0-9][A-Za-z0-9_.-]{0,14}\z/, name) and name != "lo" and
        not String.starts_with?(name, ["crew", "tailscale", "docker"])

  def blocked_ranges?(nil), do: true

  def blocked_ranges?(value) do
    byte_size(value) <= 4096 and not String.contains?(value, ["\n", "\r"]) and
      Enum.all?(String.split(value, ","), &match?({:ok, _}, CrewProtocol.IPv4.parse(&1)))
  end

  defp disk_layout(opts), do: opts[:disk_layout] || "separate"

  @doc "Checks the effective bare-metal disks before showing an install command or rendering Ignition."
  def validate_disks(%{type: type}) when type != "linux-metal", do: :ok

  def validate_disks(opts) do
    layout = disk_layout(opts)
    os = opts[:os_disk]
    data = opts[:data_disk]

    cond do
      layout not in @disk_layouts -> {:error, :bad_disk_layout}
      # A legacy separate-disk token can lack the original OS disk.
      (layout == "one" or not is_nil(os)) and not os_disk?(os) -> {:error, :bad_os_disk}
      layout == "separate" and not data_disk?(data) -> {:error, :bad_data_disk}
      layout == "separate" and os == data -> {:error, :same_disk}
      true -> :ok
    end
  end

  def disk_error(:bad_disk_layout), do: "the disk layout must be one or separate"
  def disk_error(:bad_data_disk), do: "the data disk must be a device like /dev/sdb"
  def disk_error(:bad_os_disk), do: "the OS disk must be a /dev/disk/by-id/... link"
  def disk_error(:same_disk), do: "the OS disk and the separate data disk must be different"

  @doc "The command to copy into Flatcar's live image, where device aliases can be resolved."
  def install_command(os_disk, ignition_file, data_disk) do
    install = "sudo flatcar-install -d #{os_disk} -i #{ignition_file} && sudo reboot"

    if data_disk do
      # lsblk -s includes every device backing a partition or stacked device.
      # Compare kernel device numbers so different paths cannot hide overlap.
      String.trim("""
      /bin/sh -ec '
        os=$(lsblk -dnro TYPE,MAJ:MIN #{os_disk})
        data=$(lsblk -snro MAJ:MIN #{data_disk})
        case "$os" in "disk "*) ;; *) echo "Select a whole disk for Flatcar." >&2; exit 1 ;; esac
        [ -n "$data" ] || { echo "Cannot identify the Crew data device." >&2; exit 1; }
        for id in $data; do
          if [ "$os" = "disk $id" ]; then
            echo "The selected OS disk contains the Crew data device. Installation stopped." >&2
            exit 1
          fi
        done
        #{install}
      '
      """)
    else
      install
    end
  end

  defp one_disk?(opts), do: opts.type == "linux-metal" and disk_layout(opts) == "one"

  defp data_disk(%{type: "linux-metal"} = opts) do
    cond do
      not one_disk?(opts) -> opts[:data_disk]
      is_binary(opts[:os_disk]) -> data_partition(opts)
      true -> nil
    end
  end

  defp data_disk(_opts), do: vm_data_disk()

  # by-id's link for partition 10 of the OS disk: the one partition, where
  # a partition label could be another disk's too.
  defp data_partition(opts), do: opts.os_disk <> "-part10"

  defp url?(url) do
    case is_binary(url) && URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        host != ""

      _ ->
        false
    end
  end

  defp release?(%{version: v, agent: agent, cache: cache}) when is_binary(v),
    do: artifact?(agent) and artifact?(cache)

  defp release?(_), do: false

  defp artifact?(%{url: url, sha256: sha, signature: sig}),
    do: is_binary(url) and is_binary(sig) and is_binary(sha) and sha =~ ~r/\A[0-9a-f]{64}\z/

  defp artifact?(_), do: false

  # -- the cache VM ---------------------------------------------------------------

  @type cachevm_opts :: %{
          required(:mode) => :provision | :reprovision,
          required(:arch) => String.t(),
          optional(:ssh_keys) => [String.t()],
          optional(:mgmt_token) => String.t() | nil,
          optional(:release) => %{version: String.t(), cache: artifact()} | nil,
          optional(:release_key) => binary() | nil
        }

  @doc """
  The Ignition for a `mac-vz` box's cache VM (§12.3, §15.6): Flatcar
  running crew_cache in box mode on 10.199.0.1, served by DNAT on the
  VM's own address to the Mac (the vmnet gateway) and to nothing else,
  management on :7780 behind `:mgmt_token`. It has Flatcar's update flag
  (§12.1), which crew_cache's `GET /host` reports, and no agent,
  Tailscale or crew-vmctl: the box's agent on the Mac manages the cache.

  A first boot (`:provision`) installs the cache from `:release`,
  checked against its SHA-256 and `:release_key`, and keeps the token on
  the data disk. `:reprovision` (a new OS disk) carries no token; with a
  `:release`, the cache moves to it if the data disk's is another, which
  is how the cache VM's crew_cache is updated. arm64 only: a `mac-vz` box
  is Apple silicon.
  """
  @spec cachevm_ignition(cachevm_opts()) :: {:ok, map()} | {:error, atom()}
  def cachevm_ignition(opts) do
    opts = Map.update(opts, :ssh_keys, [], fn keys -> Enum.map(keys || [], &String.trim/1) end)

    checks =
      [
        bad_mode: opts.mode in [:provision, :reprovision],
        bad_arch: opts.arch == "arm64",
        bad_ssh_key: Enum.all?(opts.ssh_keys, &ssh_key?/1),
        no_release_key: match?(<<_::binary-size(32)>>, opts[:release_key])
      ] ++
        if opts.mode == :provision,
          do: [
            bad_token: mgmt_token?(opts[:mgmt_token]),
            no_release: cache_release?(opts[:release])
          ],
          else: []

    case Enum.find(checks, fn {_error, ok?} -> not ok? end) do
      nil -> {:ok, build_cachevm(opts)}
      {error, false} -> {:error, error}
    end
  end

  @doc "Whether `token` will do as a cache management token (§15.6)."
  def mgmt_token?(token), do: is_binary(token) and token =~ ~r/\A[A-Za-z0-9_-]{32,128}\z/

  defp cache_release?(%{version: v, cache: cache}) when is_binary(v), do: artifact?(cache)
  defp cache_release?(_), do: false

  defp build_cachevm(opts) do
    files =
      [
        text("/etc/hostname", "crew-cache\n"),
        text("/etc/flatcar/update.conf", "REBOOT_STRATEGY=off\n"),
        text(
          "/etc/systemd/network/zz-default.network.d/crew-dhcp.conf",
          "[DHCPv4]\nClientIdentifier=mac\n"
        ),
        text(
          "/etc/systemd/network/00-crew.network",
          "[Match]\nName=crew0\n\n[Link]\nUnmanaged=yes\n"
        ),
        text("/etc/sysctl.d/90-crew.conf", cachevm_sysctls())
      ] ++
        for({name, script} <- @cachevm_scripts, do: text("/etc/crew-box/#{name}", script)) ++
        release_key_file(opts[:release_key]) ++
        if(opts.mode == :provision, do: cachevm_provision_files(opts), else: []) ++
        if(opts.mode == :reprovision and cache_release?(opts[:release]),
          do: [cachevm_release_file(opts)],
          else: []
        )

    %{
      "ignition" => %{"version" => "3.4.0"},
      "passwd" => cachevm_passwd(opts.ssh_keys),
      "storage" => %{
        "directories" => [%{"path" => "/etc/crew-box", "mode" => 0o700}],
        "files" => files
      },
      "systemd" => %{
        "units" => [
          unit("srv-crew.mount", srv_crew_mount()),
          unit("crew-format-data.service", format_data(vm_data_disk()), enabled: false),
          unit("crew-cachevm-install.service", cachevm_install()),
          unit("crew-cachevm-net.service", cachevm_net()),
          unit("crew-cache.service", cachevm_cache()),
          unit("crew-cachevm-status.service", cachevm_status()),
          unit("crew-flatcar-update.service", flatcar_update(), enabled: false),
          unit("crew-flatcar-update.timer", flatcar_update_timer()),
          unit("crew-clock-sync.service", clock_sync(), enabled: false),
          unit("crew-clock-sync.timer", clock_sync_timer()),
          %{"name" => "docker.socket", "mask" => true},
          %{"name" => "docker.service", "mask" => true},
          %{"name" => "containerd.service", "mask" => true}
        ]
      }
    }
  end

  defp cachevm_provision_files(opts) do
    [
      secret("/etc/crew-box/cache-mgmt.env", env(CREW_CACHE_MGMT_TOKEN: opts.mgmt_token)),
      cachevm_release_file(opts)
    ]
  end

  # The release to install, or (on a new OS disk) to move to when the data
  # disk's is another.
  defp cachevm_release_file(opts) do
    release = opts.release

    text(
      "/etc/crew-box/release.env",
      env(
        CREW_VERSION: release.version,
        CREW_TARGET: target(opts.arch),
        CREW_CACHE_URL: release.cache.url,
        CREW_CACHE_SHA256: release.cache.sha256,
        CREW_CACHE_SIG: release.cache.signature,
        CREW_RELEASE_KEY_FINGERPRINT: CrewProtocol.Auth.fingerprint(opts.release_key)
      )
    )
  end

  defp cachevm_sysctls do
    """
    # Crew (docs/crew_spec.md §15.6): the cache VM routes nothing.
    net.ipv6.conf.default.accept_ra = 0
    user.max_user_namespaces = 0
    vm.swappiness = 0
    """
  end

  defp cachevm_passwd(ssh_keys) do
    crewcache = %{
      "name" => "crewcache",
      "uid" => @cache_uid,
      "primaryGroup" => "crewcache",
      "homeDir" => "/srv/crew/cache",
      "gecos" => "Crew registry cache",
      "noCreateHome" => true,
      "shell" => "/usr/sbin/nologin",
      "system" => true,
      "noUserGroup" => true
    }

    core = if ssh_keys == [], do: [], else: [%{"name" => "core", "sshAuthorizedKeys" => ssh_keys}]

    %{
      "groups" => [%{"name" => "crewcache", "gid" => @cache_uid, "system" => true}],
      "users" => [crewcache | core]
    }
  end

  defp cachevm_install do
    """
    [Unit]
    Description=Install crew_cache and its management token on the data disk
    RequiresMountsFor=/srv/crew
    Wants=network-online.target
    After=network-online.target srv-crew.mount

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/bin/sh /etc/crew-box/cachevm-install.sh
    Restart=on-failure
    RestartSec=30
    StandardOutput=journal
    StandardError=journal

    [Install]
    WantedBy=multi-user.target
    """
  end

  defp cachevm_net do
    """
    [Unit]
    Description=Serve the cache on this VM's address to the Mac only
    RequiresMountsFor=/srv/crew
    Wants=network-online.target
    After=network-online.target srv-crew.mount

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/bin/sh /etc/crew-box/cachevm-net.sh
    StandardOutput=journal
    StandardError=journal

    [Install]
    WantedBy=multi-user.target
    """
  end

  # As a box's crew-cache.service, from the cache VM's own release, with
  # management on 10.199.0.1 behind the token (the Mac reaches it by DNAT).
  defp cachevm_cache do
    """
    [Unit]
    Description=Crew's registry cache (crew_cache)
    Wants=network-online.target
    After=network-online.target crew-cachevm-net.service crew-cachevm-install.service
    Requires=crew-cachevm-net.service
    # Not Requires: a first install that retries (no network yet) would
    # fail the cache's start for good; the install starts it when it's done.
    Wants=crew-cachevm-install.service
    RequiresMountsFor=/srv/crew
    ConditionPathExists=/srv/crew/release/current/bin/crew_cache

    [Service]
    User=crewcache
    Group=crewcache
    LimitNOFILE=65536
    EnvironmentFile=-/run/crew-box/cache.env
    EnvironmentFile=/srv/crew/cachevm/mgmt.env
    Environment=HOME=/srv/crew/cache CREW_DATA_DIR=/srv/crew RELEASE_TMP=/run/crew-cache RELEASE_DISTRIBUTION=none
    Environment=CREW_CACHE_MGMT_LISTEN=10.199.0.1:7780
    RuntimeDirectory=crew-cache
    RuntimeDirectoryMode=0700
    WorkingDirectory=/run/crew-cache
    ExecStart=/srv/crew/release/current/bin/crew_cache start
    Restart=always
    RestartSec=3
    AmbientCapabilities=CAP_NET_BIND_SERVICE
    CapabilityBoundingSet=CAP_NET_BIND_SERVICE
    OOMScoreAdjust=-900
    NoNewPrivileges=true
    ProtectSystem=strict
    ProtectHome=true
    PrivateTmp=true
    ReadWritePaths=/srv/crew/cache

    [Install]
    WantedBy=multi-user.target
    """
  end

  defp cachevm_status do
    """
    [Unit]
    Description=Say on the consoles when the cache answers
    After=crew-cache.service

    [Service]
    Type=oneshot
    ExecStart=/bin/sh /etc/crew-box/cachevm-status.sh

    [Install]
    WantedBy=multi-user.target
    """
  end

  # -- the config ----------------------------------------------------------------

  defp build(opts) do
    provision? = opts.mode == :provision
    {sysext, sysext_link} = tailscale_sysext(opts.arch)

    files =
      [
        text("/etc/hostname", opts.name <> "\n"),
        text("/etc/flatcar/update.conf", "REBOOT_STRATEGY=off\n"),
        text("/etc/default/tailscaled", ~s(PORT="41641"\nFLAGS=""\n)),
        text(
          "/etc/systemd/network/zz-default.network.d/crew-dhcp.conf",
          "[DHCPv4]\nClientIdentifier=mac\n"
        ),
        text(
          "/etc/systemd/network/00-crew.network",
          "[Match]\nName=crewt* crew0\n\n[Link]\nUnmanaged=yes\n"
        ),
        text("/etc/sysctl.d/90-crew.conf", sysctls()),
        # crew-net's ruleset: the connection cap is xt_connlimit through
        # nft_compat (Flatcar's kernel has no nft_connlimit). Cloud
        # Hypervisor needs no module here: tun loads when crew-vmctl
        # first opens /dev/net/tun (ip tuntap) as root, KVM's at boot
        # with the CPU, and its virtio-net is its own, not vhost_net.
        text("/etc/modules-load.d/crew.conf", "nf_conntrack\nnft_compat\nxt_connlimit\ndummy\n"),
        text("/etc/sysupdate.tailscale.d/tailscale.conf", sysupdate()),
        sysext,
        text("/etc/crew-box/uplink", "#{opts[:uplink]}\n"),
        text("/etc/crew-box/extra-blocked", "#{opts[:extra_blocked]}\n"),
        text(
          "/etc/crew-box/network.env",
          env(CREW_UPLINK: opts[:uplink] || "", CREW_EXTRA_BLOCKED: opts[:extra_blocked] || "")
        ),
        text("/etc/crew-box/box.env", env(CREW_BOX_NAME: opts.name, CREW_BOX_TYPE: opts.type))
      ] ++
        for({name, script} <- @scripts, do: text("/etc/crew-box/#{name}", script)) ++
        release_key_file(opts[:release_key]) ++
        if(opts[:release], do: [release_file(opts)], else: []) ++
        if(provision?, do: provision_files(opts), else: []) ++
        if(provision? and one_disk?(opts), do: [fresh_data()], else: [])

    storage =
      %{
        "directories" => [%{"path" => "/etc/crew-box", "mode" => 0o700}],
        "files" => files,
        "links" => [sysext_link, resolv_conf_link()]
      }
      |> then(&if(one_disk?(opts), do: Map.put(&1, "disks", [os_disk(opts)]), else: &1))

    %{
      "ignition" => %{"version" => "3.4.0"},
      "passwd" => passwd(opts.ssh_keys),
      "storage" => storage,
      "systemd" => %{"units" => units(opts, provision?)}
    }
  end

  # Partition 10 after Flatcar's nine, whose table flatcar-install has just
  # written: added at a first boot, and found again (the same start and
  # the rest of the same disk, its contents untouched) after a reinstall.
  # ROOT is left to Flatcar's extend-filesystems, which grows it, and its
  # ext4, up to partition 10 on every boot; resized here, its ext4 would
  # stay at 1.75 GiB (flatcar/Flatcar#462).
  defp os_disk(opts) do
    %{
      "device" => opts.os_disk,
      "wipeTable" => false,
      "partitions" => [
        %{
          "number" => 10,
          "label" => "crew-data",
          "startMiB" => @data_start_mib,
          "sizeMiB" => 0
        }
      ]
    }
  end

  defp fresh_data do
    secret(@fresh_data, """
    # Crew: this box's first boot. crew-format-data formats partition 10
    # whatever is on it, then deletes this.
    """)
  end

  # A first boot's secrets, root's alone, which crew-provision deletes.
  defp provision_files(opts) do
    [
      secret(
        "/etc/crew-box/provision.env",
        env(CREW_URL: opts.url, CREW_JOIN_TOKEN: opts.join_token, CREW_BOX_NAME: opts.name)
      )
    ] ++
      case opts[:tailscale_auth_key] do
        key when is_binary(key) and key != "" -> [secret("/etc/crew-box/tailscale-authkey", key)]
        _ -> []
      end
  end

  # The release agent-install.sh installs: on a first boot, from
  # crew-provision; on any other, from crew-agent-upgrade, only when it's
  # newer than anything the data disk has had. So a reprovision moves the
  # box onto it (a Firecracker box onto Cloud Hypervisor), and the file,
  # which stays on the OS disk, never takes a box back. Nothing in it is
  # secret.
  defp release_file(opts) do
    release = opts.release
    key = opts.release_key

    text(
      "/etc/crew-box/release.env",
      env(
        [
          CREW_VERSION: release.version,
          CREW_TARGET: target(opts.arch),
          CREW_AGENT_URL: release.agent.url,
          CREW_AGENT_SHA256: release.agent.sha256,
          CREW_AGENT_SIG: release.agent.signature,
          CREW_CACHE_URL: release.cache.url,
          CREW_CACHE_SHA256: release.cache.sha256,
          CREW_CACHE_SIG: release.cache.signature,
          CREW_AGENT_SOCKET_URL: socket_url(opts.url),
          CREW_RELEASE_PUBLIC_KEY: Base.encode64(key),
          CREW_RELEASE_KEY_FINGERPRINT: CrewProtocol.Auth.fingerprint(key)
        ] ++ if(dev?(opts), do: [CREW_DEV: "1"], else: [])
      )
    )
  end

  # Root's copy of the release key, root's (Ignition's default) in /etc:
  # the first install checks the tarballs against it, and so does every
  # update's root half (root-install.sh), so a reprovisioned box gets it
  # too. The agent's own copy is CREW_RELEASE_PUBLIC_KEY in agent/env.
  defp release_key_file(<<_::binary-size(32)>> = key),
    do: [text("/etc/crew-box/release-key.pem", public_key_pem(key))]

  defp release_key_file(_), do: []

  # ws:// only for a development control plane on plain HTTP (§5.3): the
  # agent refuses it otherwise.
  defp dev?(opts), do: opts[:dev] == true and String.starts_with?(opts.url, "http://")

  @doc "The agent's socket URL for a control plane's base URL."
  def socket_url(base) do
    base
    |> String.trim_trailing("/")
    |> String.replace_prefix("https://", "wss://")
    |> String.replace_prefix("http://", "ws://")
    |> Kernel.<>("/agent/websocket")
  end

  # An ed25519 SubjectPublicKeyInfo: a fixed 12-byte DER prefix, then the
  # key, as openssl reads it.
  defp public_key_pem(key) do
    der = <<0x30, 0x2A, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x03, 0x21, 0x00>> <> key
    "-----BEGIN PUBLIC KEY-----\n#{Base.encode64(der)}\n-----END PUBLIC KEY-----\n"
  end

  defp sysctls do
    """
    # Crew (docs/crew_spec.md §12.1): job VMs are routed, not bridged.
    net.ipv4.ip_forward = 1
    net.ipv6.conf.all.forwarding = 0
    net.ipv6.conf.default.accept_ra = 0
    # The host VM needs none.
    user.max_user_namespaces = 0
    vm.swappiness = 0
    -net.netfilter.nf_conntrack_max = 262144
    """
  end

  # Flatcar links /etc/resolv.conf to the uplink's servers, and its curl
  # (c-ares) reads that file directly, missing Tailscale's split DNS. With
  # Funnel on, the control plane's name then resolves to its public Funnel
  # address, where 443 isn't served (#31). resolved's stub does the split.
  defp resolv_conf_link do
    %{
      "path" => "/etc/resolv.conf",
      "target" => "/run/systemd/resolve/stub-resolv.conf",
      "overwrite" => true,
      "hard" => false
    }
  end

  defp tailscale_sysext(arch) do
    version = @pins["TAILSCALE_SYSEXT_VERSION"]
    image = "tailscale-#{version}-#{@bakery_arch[arch]}.raw"
    path = "/opt/extensions/tailscale/#{image}"

    file = %{
      "path" => path,
      "mode" => 0o644,
      "contents" => %{
        "source" => "#{@bakery}/#{image}",
        "verification" => %{
          "hash" => "sha256-" <> @pins["TAILSCALE_SYSEXT_SHA256_#{String.upcase(arch)}"]
        }
      }
    }

    {file, %{"path" => "/etc/extensions/tailscale.raw", "target" => path, "hard" => false}}
  end

  defp sysupdate do
    """
    [Transfer]
    Verify=false

    [Source]
    Type=url-file
    Path=#{@bakery}/tailscale/
    MatchPattern=tailscale-@v-%a.raw

    [Target]
    InstancesMax=3
    Type=regular-file
    Path=/opt/extensions/tailscale
    CurrentSymlink=/etc/extensions/tailscale.raw
    """
  end

  defp passwd(ssh_keys) do
    system = %{
      "noCreateHome" => true,
      "shell" => "/usr/sbin/nologin",
      "system" => true,
      "noUserGroup" => true
    }

    users = [
      Map.merge(system, %{
        "name" => "_crewagent",
        "uid" => @agent_uid,
        "primaryGroup" => "_crewagent",
        "groups" => ["crewvm"],
        "homeDir" => "/srv/crew/agent",
        "gecos" => "Crew agent"
      }),
      Map.merge(system, %{
        "name" => "crewcache",
        "uid" => @cache_uid,
        "primaryGroup" => "crewcache",
        "homeDir" => "/srv/crew/cache",
        "gecos" => "Crew registry cache"
      })
    ]

    core = if ssh_keys == [], do: [], else: [%{"name" => "core", "sshAuthorizedKeys" => ssh_keys}]

    %{
      "groups" => [
        %{"name" => "_crewagent", "gid" => @agent_uid, "system" => true},
        %{"name" => "crewcache", "gid" => @cache_uid, "system" => true},
        %{"name" => "crewvm", "gid" => @crewvm_gid, "system" => true}
      ],
      "users" => users ++ core
    }
  end

  # -- units ---------------------------------------------------------------------

  defp units(opts, provision?) do
    {mount, format} =
      if one_disk?(opts),
        do:
          {srv_crew_partition_mount(data_partition(opts)),
           format_data_partition(data_partition(opts))},
        else: {srv_crew_mount(), format_data(data_disk(opts))}

    [
      unit("srv-crew.mount", mount),
      unit("crew-format-data.service", format, enabled: false),
      unit("crew-quota.service", quota()),
      unit("crew-agent-install.service", agent_install(), enabled: false),
      unit("crew-agent-upgrade.service", agent_upgrade()),
      unit("crew-root-units.service", root_units()),
      unit("crew-root-install.path", root_install_path()),
      unit("crew-root-install.service", root_install(), enabled: false),
      unit("crew-agent.service", agent()),
      unit("crew-agent-rollback.service", agent_rollback(), enabled: false),
      unit("crew-cache.service", cache()),
      unit("crew-jobs.slice", jobs_slice(), enabled: false),
      unit("crew-box-status.service", status()),
      %{
        "name" => "tailscaled.service",
        "enabled" => true,
        "dropins" => [%{"name" => "10-crew.conf", "contents" => tailscaled_dropin()}]
      },
      unit("crew-sysext-update.service", sysext_update(), enabled: false),
      unit("crew-sysext-update.timer", sysext_update_timer()),
      unit("crew-flatcar-update.service", flatcar_update(), enabled: false),
      unit("crew-flatcar-update.timer", flatcar_update_timer()),
      unit("crew-clock-sync.service", clock_sync(), enabled: false),
      unit("crew-clock-sync.timer", clock_sync_timer()),
      %{"name" => "docker.socket", "mask" => true},
      %{"name" => "docker.service", "mask" => true},
      %{"name" => "containerd.service", "mask" => true}
    ] ++ if(provision?, do: [unit("crew-provision.service", provision())], else: [])
  end

  # Units without an [Install] section are pulled in by others, and
  # Ignition leaves their enablement alone.
  defp unit(name, contents, opts \\ []) do
    if Keyword.get(opts, :enabled, true),
      do: %{"name" => name, "enabled" => true, "contents" => contents},
      else: %{"name" => name, "contents" => contents}
  end

  # By label, and wanting the formatter rather than requiring it: a disk
  # that comes back under another name still mounts, whatever is at the
  # configured device. After= only so a first boot mounts what was just
  # formatted.
  defp srv_crew_mount do
    """
    [Unit]
    Description=Crew's data disk
    Wants=crew-format-data.service
    After=crew-format-data.service

    [Mount]
    What=/dev/disk/by-label/crew-data
    Where=/srv/crew
    Type=xfs
    Options=defaults,noatime,prjquota,nofail

    [Install]
    WantedBy=local-fs.target
    """
  end

  # A one-disk box's partition 10, by id, which doesn't change, and which
  # a data disk left from a box added with one doesn't share. Requiring
  # the formatter: by id, the mount would take whatever is there, so only
  # once it has formatted a first boot's or found Crew's.
  defp srv_crew_partition_mount(partition) do
    """
    [Unit]
    Description=Crew's data partition
    Requires=crew-format-data.service
    After=crew-format-data.service

    [Mount]
    What=#{partition}
    Where=/srv/crew
    Type=xfs
    Options=defaults,noatime,prjquota,nofail

    [Install]
    WantedBy=local-fs.target
    """
  end

  # Only while no disk has the label; the script waits for the device
  # itself, and scans for the label again before it touches anything.
  defp format_data(disk) do
    """
    [Unit]
    Description=Format Crew's data disk if it's empty
    DefaultDependencies=no
    ConditionPathExists=!/dev/disk/by-label/crew-data
    Before=srv-crew.mount shutdown.target
    Conflicts=shutdown.target

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/bin/sh /etc/crew-box/format-data.sh #{disk}
    """
  end

  # A one-disk box's partition 10, on every boot: on its first (the
  # Ignition's marker), formatted whatever is on it; after, only checked,
  # since a reprovision never formats it.
  defp format_data_partition(partition) do
    """
    [Unit]
    Description=Format Crew's data partition on a first boot
    DefaultDependencies=no
    Before=srv-crew.mount shutdown.target
    Conflicts=shutdown.target

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/bin/sh /etc/crew-box/format-data.sh --partition #{partition}
    """
  end

  @external_resource Path.join(@linux_units, "crew-quota.service")
  @quota_unit File.read!(Path.join(@linux_units, "crew-quota.service"))
  defp quota, do: @quota_unit

  # crew-net (crew0, the ruleset, site4) and crew-vmctl's socket are
  # crew-vmctl's, and their units come with the release
  # (native/crew-vmctl/etc/systemd); this puts them in place from
  # /srv/crew/root, root's copy, at every boot.
  @external_resource Path.join(@linux_units, "crew-root-units.service")
  @root_units_unit File.read!(Path.join(@linux_units, "crew-root-units.service"))
  defp root_units, do: @root_units_unit

  # An agent update's root half (§10.8, §20.2): the agent stages the
  # tarballs and a request in agent/update/, and root installs crew-vmctl,
  # Cloud Hypervisor, the ruleset and the units from them, checked against
  # its own copy of the release key. PathExists, so a request made before
  # a reboot is still acted on; the script takes it, so it can't loop.
  # Not ordered after crew-quota: a path unit comes before paths.target,
  # and so before basic.target, which crew-quota comes after. The service
  # it starts is.
  @external_resource Path.join(@linux_units, "crew-root-install.path")
  @root_install_path_unit File.read!(Path.join(@linux_units, "crew-root-install.path"))
  defp root_install_path, do: @root_install_path_unit

  @external_resource Path.join(@linux_units, "crew-root-install.service")
  @root_install_unit File.read!(Path.join(@linux_units, "crew-root-install.service"))
  defp root_install, do: @root_install_unit

  defp provision do
    """
    [Unit]
    Description=Join the tailnet, install the Crew agent and enroll this box
    ConditionPathExists=/etc/crew-box/provision.env
    Wants=network-online.target tailscaled.service
    After=network-online.target tailscaled.service crew-quota.service
    RequiresMountsFor=/srv/crew
    StartLimitIntervalSec=0

    [Service]
    Type=oneshot
    ExecStart=/bin/sh /etc/crew-box/provision.sh
    Restart=on-failure
    RestartSec=30
    # The script writes its progress to the consoles itself.
    StandardOutput=journal
    StandardError=journal

    [Install]
    WantedBy=multi-user.target
    """
  end

  defp agent_install do
    """
    [Unit]
    Description=Install the Crew agent and crew_cache from the release
    RequiresMountsFor=/srv/crew
    Wants=network-online.target
    After=network-online.target crew-quota.service
    ConditionPathExists=!/srv/crew/agent/current
    ConditionPathExists=/etc/crew-box/release.env

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/bin/sh /etc/crew-box/agent-install.sh
    StandardOutput=journal
    StandardError=journal
    """
  end

  # Every boot but a first (crew-provision's, with its own install): the
  # release in release.env, if it's newer than the agent's and not below
  # root's floor (agent-install.sh decides), before anything runs the
  # agent's or root's half. So a reprovision moves the box onto the
  # release its Ignition brings, which its old OS disk's scripts may not
  # have been able to install (a Firecracker box onto Cloud Hypervisor).
  # One that fails puts root's half back on the agent's release, so the
  # box starts on the pair it had, and the next boot tries the same
  # release again (crew-box-status says so on the consoles, ahead of the
  # agent starting); one a power cut stops is put back by the next boot's
  # run, before anything runs the agent or root's half, whatever release
  # its Ignition brings. It runs without a release.env too (a reprovision
  # when the control plane had no release for the arch), for that alone.
  # One killed part way (at the timeout, or by the OOM killer) skips the
  # script's own cleanup, so ExecStopPost puts root's half back: systemd
  # runs it however ExecStart ended, and the units ordered after this
  # wait for it (systemd.service(5)). Not when the whole unit is killed
  # (systemctl kill -s KILL kills ExecStopPost as it starts), so
  # crew-root-units, which crew-net, the agent and the cache come after,
  # does it again first.
  # Not before crew-vmctl.socket: a socket comes before basic.target,
  # which this comes after; the agent, its only client, is ordered after
  # this.
  defp agent_upgrade do
    """
    [Unit]
    Description=Move the Crew agent to a newer release the OS disk brings
    RequiresMountsFor=/srv/crew
    Wants=network-online.target
    After=network-online.target crew-quota.service tailscaled.service
    Before=crew-root-units.service crew-net.service crew-agent.service crew-cache.service crew-root-install.service
    ConditionPathExists=/srv/crew/agent/current
    ConditionPathExists=!/etc/crew-box/provision.env

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=/bin/sh /etc/crew-box/agent-install.sh
    ExecStopPost=/bin/sh /etc/crew-box/agent-install.sh reconcile
    TimeoutStartSec=30min
    StandardOutput=journal
    StandardError=journal

    [Install]
    WantedBy=multi-user.target
    """
  end

  # Foreman's foreman-agent.service, as _crewagent (§10.8). The release
  # is root's; RELEASE_TMP is where the release writes its runtime config.
  # /srv/crew/jail: the agent caps the console files it owns there
  # (crew-vmctl's README); the directories are root's.
  @external_resource Path.join(@linux_units, "crew-agent.service")
  @agent_unit File.read!(Path.join(@linux_units, "crew-agent.service"))
  defp agent, do: @agent_unit

  @external_resource Path.join(@linux_units, "crew-agent-rollback.service")
  @agent_rollback_unit File.read!(Path.join(@linux_units, "crew-agent-rollback.service"))
  defp agent_rollback, do: @agent_rollback_unit

  @external_resource Path.join(@linux_units, "crew-cache.service")
  @cache_unit File.read!(Path.join(@linux_units, "crew-cache.service"))
  defp cache, do: @cache_unit

  # Where crew-vmctl starts each Cloud Hypervisor VM (systemd-run
  # --slice), and where the agent reads their cgroups
  # (crew.slice/crew-jobs.slice). A native worker's, which
  # crew-worker-enroll writes, caps CPU and memory at the operator's
  # budget; a Flatcar box's has no limit of its own, since placement keeps
  # a Flatcar box's reserve for the host (the box's reserve_vcpus and
  # reserve_memory_mib). Otherwise the same unit. A slice starts with the
  # first unit placed in it.
  defp jobs_slice, do: "[Unit]\nDescription=Crew job VMs\n[Slice]\nMemorySwapMax=0\n"

  # After crew-root-units too: on a new OS disk's first boot the agent
  # isn't in the boot's transaction (it requires crew-net, whose unit
  # crew-root-units installs from the data disk and then starts the agent
  # with), so After=crew-agent.service alone doesn't hold this back, and
  # crew-agent-upgrade's download delays root's units past the sleep.
  defp status do
    """
    [Unit]
    Description=Say how the box's boot went, on the consoles
    After=crew-agent.service crew-agent-upgrade.service crew-root-units.service srv-crew.mount
    ConditionPathExists=!/etc/crew-box/provision.env

    [Service]
    Type=oneshot
    # Give the agent a moment to fail if it's going to.
    ExecStartPre=/bin/sleep 5
    ExecStart=/bin/sh /etc/crew-box/status.sh

    [Install]
    WantedBy=multi-user.target
    """
  end

  defp tailscaled_dropin do
    """
    [Unit]
    # Its state is on the data disk, so a new OS disk keeps the node.
    RequiresMountsFor=/srv/crew
    Requires=crew-quota.service
    After=crew-quota.service

    [Service]
    BindPaths=/srv/crew/tailscale:/var/lib/tailscale
    """
  end

  defp sysext_update do
    """
    [Unit]
    Description=Update the Tailscale system extension
    Wants=network-online.target
    After=network-online.target

    [Service]
    Type=oneshot
    ExecStart=/bin/sh /etc/crew-box/update-sysexts.sh
    """
  end

  defp sysext_update_timer do
    """
    [Unit]
    Description=Update the Tailscale system extension daily

    [Timer]
    OnCalendar=daily
    RandomizedDelaySec=1h
    Persistent=true

    [Install]
    WantedBy=timers.target
    """
  end

  defp flatcar_update do
    """
    [Unit]
    Description=Flag a Flatcar update waiting for a reboot
    After=update-engine.service

    [Service]
    Type=oneshot
    ExecStart=/bin/sh /etc/crew-box/flatcar-update-check
    """
  end

  defp flatcar_update_timer do
    """
    [Unit]
    Description=Check for a Flatcar update waiting for a reboot

    [Timer]
    OnBootSec=1min
    OnUnitActiveSec=1min

    [Install]
    WantedBy=timers.target
    """
  end

  defp clock_sync do
    """
    [Unit]
    Description=Set the clock from the RTC after the Mac sleeps
    ConditionVirtualization=apple

    [Service]
    Type=oneshot
    ExecStart=/bin/sh /etc/crew-box/clock-sync.sh
    """
  end

  defp clock_sync_timer do
    """
    [Unit]
    Description=Check the clock against the RTC
    ConditionVirtualization=apple

    [Timer]
    OnBootSec=10s
    OnUnitActiveSec=10s
    AccuracySec=1s

    [Install]
    WantedBy=timers.target
    """
  end

  # -- files ---------------------------------------------------------------------

  # An env file sourced by sh: inside double quotes only these are special.
  defp env(pairs), do: Enum.map_join(pairs, fn {k, v} -> "#{k}=#{quote_env(v)}\n" end)

  defp quote_env(value),
    do: ~s(") <> String.replace(value, ["\\", "\"", "$", "`"], &("\\" <> &1)) <> ~s(")

  defp text(path, content), do: file(path, content, 0o644)
  defp secret(path, content), do: file(path, content, 0o600)

  defp file(path, content, mode) do
    %{
      "path" => path,
      "mode" => mode,
      "overwrite" => true,
      "contents" => %{"source" => "data:;base64," <> Base.encode64(content)}
    }
  end
end
