defmodule CrewAgent.Config do
  @moduledoc """
  Agent configuration (§21.2), read once at boot from the application
  environment, which `config/runtime.exs` fills from `CREW_*` variables
  (`${CREW_DATA_DIR}/agent/env` on a box).

  All agent state lives under `data_dir` (§10.1): `agent/identity.json`,
  `vms/<vm_id>/`, `images/<image_id>/`.
  """

  @derive {Inspect, except: [:join_token, :cache_mgmt_token]}
  defstruct url: nil,
            join_token: nil,
            box_name: nil,
            driver: "null",
            # A native worker's job budget (CREW_WORKER_VCPUS and
            # CREW_WORKER_MEMORY_MIB); nil advertises the whole host.
            worker: %{vcpus: nil, memory_mib: nil},
            data_dir: "/srv/crew",
            service_ip: "10.199.0.1",
            vm_net: "10.200.0.0/16",
            uplink: nil,
            extra_blocked: [],
            guest_api_ip: nil,
            guest_api_port: 7777,
            vzd_socket: nil,
            vmctl_socket: "/run/crew/vmctl.sock",
            vz_host_reserve: %{vcpus: 2, mib: 8192},
            vz_vm_area_gib: 400,
            # A mac-vz box's cache VM (§15.6, CrewAgent.CacheVM): its address
            # (CREW_VZ_CACHE_ADDR), or its MAC (CREW_VZ_CACHE_MAC) to look
            # the address up in vmnet's DHCP leases; management on mgmt_port.
            vz_cache: %{addr: nil, mac: nil, mgmt_port: 7780, leases: "/var/db/dhcpd_leases"},
            vz_dns_fallback: nil,
            vz_mtu: 1500,
            vz_max_conns: 1024,
            dev_image_dir: nil,
            cache_mgmt_url: nil,
            cache_mgmt_token: nil,
            release_public_key: nil,
            null_guest_cmd: nil,
            # CREW_CONFORMANCE=1: guests run the image's conformance checks
            # instead of the runner (§11.6, CrewAgent.Conformance).
            conformance: false,
            dev: false,
            connect: true,
            proc: "/proc",
            sys: "/sys",
            devfs: "/dev"

  @type t :: %__MODULE__{}

  @spec load() :: t()
  def load do
    env = Application.get_all_env(:crew_agent)

    __MODULE__
    |> struct(Keyword.take(env, Map.keys(%__MODULE__{}) -- [:__struct__]))
    |> Map.update!(:box_name, &(&1 || hostname()))
    |> Map.update!(:driver, &linux_vmm/1)
    |> Map.update!(:release_public_key, &decode_key/1)
  end

  # Every Linux box runs Cloud Hypervisor. A Flatcar box enrolled before
  # that may still say CREW_DRIVER=firecracker in agent/env; crew-vmctl
  # only starts Cloud Hypervisor there now, and that's what it reports.
  defp linux_vmm("firecracker"), do: "cloud-hypervisor"
  defp linux_vmm(driver), do: driver

  @doc "The loaded config. Loaded on first use and cached."
  @spec get() :: t()
  def get do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        config = load()
        :persistent_term.put(__MODULE__, config)
        config

      config ->
        config
    end
  end

  def put(%__MODULE__{} = config), do: :persistent_term.put(__MODULE__, config)

  @doc """
  Checks the control plane URL: `wss://` only, unless `CREW_DEV=1`
  allows `ws://` (§5.3).
  """
  @spec check_url(t()) :: :ok | {:error, String.t()}
  def check_url(%__MODULE__{url: url, dev: dev}) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: "wss", host: host} when is_binary(host) -> :ok
      %URI{scheme: "ws", host: host} when is_binary(host) and dev -> :ok
      %URI{scheme: "ws"} -> {:error, "CREW_URL must be wss:// (ws:// only with CREW_DEV=1)"}
      _ -> {:error, "CREW_URL must be a wss:// URL"}
    end
  end

  def check_url(_config), do: {:error, "CREW_URL isn't set"}

  @doc ~S"""
  The guests' architecture, "x64" or "arm64": this machine's. Tests set
  another with the application environment's `:guest_arch`.
  """
  def guest_arch do
    case Application.get_env(:crew_agent, :guest_arch) do
      arch when arch in ["x64", "arm64"] ->
        arch

      _ ->
        if :erlang.system_info(:system_architecture)
           |> to_string()
           |> String.starts_with?("aarch64"),
           do: "arm64",
           else: "x64"
    end
  end

  def agent_dir(%__MODULE__{data_dir: d}), do: Path.join(d, "agent")
  def vms_dir(%__MODULE__{data_dir: d}), do: Path.join(d, "vms")
  def images_dir(%__MODULE__{data_dir: d}), do: Path.join(d, "images")
  def vm_dir(config, vm_id), do: Path.join(vms_dir(config), vm_id)

  @doc "The driver module for the configured driver."
  def driver_module(%__MODULE__{driver: "vz"}), do: CrewAgent.Driver.VZ

  def driver_module(%__MODULE__{driver: driver})
      when driver in ["firecracker", "cloud-hypervisor"], do: CrewAgent.Driver.Firecracker

  def driver_module(%__MODULE__{driver: "null"}) do
    # Compiled only in dev and test (§11.5); a release refuses it.
    if Code.ensure_loaded?(CrewAgent.Driver.Null),
      do: CrewAgent.Driver.Null,
      else: raise("the null driver isn't in this build (it's for development only)")
  end

  def hostname do
    {:ok, name} = :inet.gethostname()
    name |> to_string() |> String.downcase() |> String.split(".") |> hd()
  end

  defp decode_key(nil), do: nil
  defp decode_key(""), do: nil
  defp decode_key(key) when byte_size(key) == 32, do: key
  defp decode_key(key) when is_binary(key), do: Base.decode64!(String.trim(key))
end
