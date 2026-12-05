defmodule CrewAgent.SiteTest do
  @moduledoc "site4 (§14.2): the site's own addresses a guest mustn't reach."
  use ExUnit.Case, async: false

  alias CrewAgent.{Config, Site}

  test "connected subnets come from the interfaces, without loopback or Crew's own ranges" do
    ifaddrs = [
      {~c"lo0", [flags: [:up, :loopback], addr: {127, 0, 0, 1}, netmask: {255, 0, 0, 0}]},
      {~c"en0",
       [
         flags: [:up],
         addr: {192, 168, 1, 20},
         netmask: {255, 255, 255, 0},
         addr: {0xFE80, 0, 0, 0, 0, 0, 0, 1},
         netmask: {65_535, 65_535, 65_535, 65_535, 0, 0, 0, 0}
       ]},
      {~c"en1", [flags: [:up], addr: {203, 0, 113, 77}, netmask: {255, 255, 255, 248}]},
      {~c"utun3",
       [flags: [:up, :pointtopoint], addr: {100, 101, 102, 103}, netmask: {255, 255, 255, 255}]},
      {~c"bridge100", [flags: [:up], addr: {10, 200, 0, 1}, netmask: {255, 255, 255, 252}]},
      {~c"en5", [flags: [], addr: {198, 51, 100, 9}, netmask: {255, 255, 255, 0}]}
    ]

    assert Site.connected(ifaddrs, "10.200.0.0/16") == [
             "192.168.1.0/24",
             "203.0.113.72/29",
             "100.101.102.103/32"
           ]
  end

  test "site4 is the connected subnets, the egress address and CREW_EXTRA_BLOCKED, once each" do
    config = %{Config.get() | extra_blocked: ["198.51.100.0/24", "192.168.1.0/24"]}

    assert Site.site4(config, ["192.168.1.0/24"], "198.51.100.200") == [
             "192.168.1.0/24",
             "198.51.100.200/32",
             "198.51.100.0/24"
           ]

    assert Site.site4(config, [], nil) == ["198.51.100.0/24", "192.168.1.0/24"]
  end

  test "the echo service's answer is an IPv4 address or nothing" do
    assert Site.parse_egress("203.0.113.9\n") == "203.0.113.9"
    assert Site.parse_egress("<html>nope</html>") == nil
    assert Site.parse_egress("2001:db8::1") == nil
  end

  @tag :tmp_dir
  test "on a Linux box the egress address is kept for crew-net (agent/egress4)", %{
    tmp_dir: dir
  } do
    config = %{Config.get() | driver: "cloud-hypervisor", data_dir: dir}
    # No crew-vmctl answers here to refill site4 (the next test's).
    ExUnit.CaptureLog.capture_log(fn -> Site.record_egress(config, "198.51.100.20") end)
    assert Site.egress() == "198.51.100.20"
    assert File.read!(Path.join([dir, "agent", "egress4"])) == "198.51.100.20\n"

    # vz restores the last address before its first guest starts.
    other = Path.join(dir, "vz")
    Site.record_egress(%{config | driver: "vz", data_dir: other}, "198.51.100.21")
    :persistent_term.erase({Site, :egress})
    Site.load_egress(%{config | driver: "vz", data_dir: other})
    assert Site.egress() == "198.51.100.21"
  after
    :persistent_term.erase({Site, :egress})
  end

  @tag :tmp_dir
  test "a Cloud Hypervisor box asks crew-vmctl to refill site4 with a new egress address", %{
    tmp_dir: dir
  } do
    config = %{Config.get() | driver: "cloud-hypervisor", data_dir: dir}

    # No crew-vmctl answers here, so the attempt shows up as its warning.
    log =
      ExUnit.CaptureLog.capture_log(fn -> Site.record_egress(config, "198.51.100.30") end)

    assert log =~ "site4 wasn't refilled with the new egress address"
    assert File.read!(Path.join([dir, "agent", "egress4"])) == "198.51.100.30\n"
  after
    :persistent_term.erase({Site, :egress})
  end
end
