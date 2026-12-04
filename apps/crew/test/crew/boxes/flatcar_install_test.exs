defmodule Crew.Boxes.FlatcarInstallTest do
  @moduledoc """
  The first install the Ignition carries (crew-agent-install, §12.2),
  run for real: the script and files as the Ignition writes them to
  /etc/crew-box, a data directory standing in for /srv/crew, and signed
  fixture tarballs fetched over file:// URLs. It needs sh, curl, tar and
  an openssl with ed25519 (OpenSSL 3).
  """
  use ExUnit.Case, async: true

  import Crew.AgentReleaseFixtures

  alias Crew.Boxes.Flatcar

  setup do
    key = Crew.ImageFixtures.keypair()
    root = tmp_dir("flatcar-install")
    release_dir = Path.join(root, "release")
    files = write_release(release_dir, key, "0.3.0", "linux-arm64")
    data = Path.join(root, "srv-crew")
    File.mkdir_p!(Path.join(data, "agent"))

    # The machine's arch is STUB_UNAME_M's (aarch64, for the arm64 release
    # here), whatever runs the test.
    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    uname = System.find_executable("uname")

    File.write!(Path.join(bin, "uname"), """
    #!/bin/sh
    if [ "$*" = -m ]; then echo "${STUB_UNAME_M:-aarch64}"; else exec #{uname} "$@"; fi
    """)

    File.chmod!(Path.join(bin, "uname"), 0o755)
    %{key: key, root: root, files: files, data: data, bin: bin}
  end

  defp release(files, overrides \\ %{}) do
    Map.merge(
      %{
        version: "0.3.0",
        agent: %{
          url: "file://" <> files["agent"].path,
          sha256: files["agent"].sha256,
          signature: files["agent"].signature
        },
        cache: %{
          url: "file://" <> files["cache"].path,
          sha256: files["cache"].sha256,
          signature: files["cache"].signature
        }
      },
      overrides
    )
  end

  # Writes the Ignition's /etc/crew-box files into a directory.
  defp render_etc(root, key, release, overrides \\ %{}) do
    {:ok, config} =
      Flatcar.ignition(
        Map.merge(
          %{
            mode: :provision,
            name: "m3max",
            type: "linux-vm",
            arch: "arm64",
            url: "https://crew.tail1234.ts.net",
            join_token: "cj_install-test-token",
            tailscale_auth_key: nil,
            ssh_keys: [],
            release_key: key.public,
            release: release,
            dev: false
          },
          overrides
        )
      )

    etc = Path.join(root, "etc-crew-box-#{System.unique_integer([:positive])}")
    File.mkdir_p!(etc)

    for %{"path" => "/etc/crew-box/" <> name, "contents" => %{"source" => "data:;base64," <> b64}} <-
          config["storage"]["files"] do
      File.write!(Path.join(etc, name), Base.decode64!(b64))
    end

    etc
  end

  defp install(etc, data, env \\ []) do
    bin = Path.join(Path.dirname(data), "bin")

    System.cmd("sh", [Path.join(etc, "agent-install.sh")],
      env:
        [
          {"CREW_BOX_ETC", etc},
          {"CREW_BOX_DATA", data},
          {"PATH", bin <> ":" <> System.get_env("PATH")}
        ] ++ env,
      stderr_to_stdout: true
    )
  end

  test "installs the agent and cache, and writes the agent's settings", ctx do
    etc = render_etc(ctx.root, ctx.key, release(ctx.files))
    assert {out, 0} = install(etc, ctx.data)
    assert out =~ "crew-box: installed the agent 0.3.0"

    agent = Path.join(ctx.data, "agent")
    assert {:ok, "0.3.0"} = File.read_link(Path.join(agent, "current"))
    assert File.read!(Path.join(agent, "0.3.0/bin/crew_agent")) =~ "crew_agent 0.3.0"
    assert File.exists?(Path.join(agent, "0.3.0/bin/crew-vmctl"))
    assert File.exists?(Path.join(agent, "0.3.0/etc/nft.conf"))
    assert File.read!(Path.join(agent, "0.3.0/cache/bin/crew_cache")) =~ "crew_cache 0.3.0"

    env = File.read!(Path.join(agent, "env"))
    assert env =~ "CREW_URL=wss://crew.tail1234.ts.net/agent/websocket\n"
    assert env =~ "CREW_JOIN_TOKEN=cj_install-test-token\n"
    assert env =~ "CREW_BOX_NAME=m3max\n"
    assert env =~ "CREW_DATA_DIR=#{ctx.data}\n"
    # Every Linux box runs Cloud Hypervisor, Flatcar's too.
    assert env =~ "CREW_DRIVER=cloud-hypervisor\n"
    refute env =~ "firecracker"
    # The box cache (crew-cache.service) is managed on loopback (§15.8).
    assert env =~ "CREW_CACHE_MGMT_URL=http://127.0.0.1:7780\n"
    assert env =~ "CREW_RELEASE_PUBLIC_KEY=#{Base.encode64(ctx.key.public)}\n"
    refute env =~ "CREW_DEV"
    assert File.stat!(Path.join(agent, "env")).mode |> Bitwise.band(0o777) == 0o600

    # Nothing left over, and a second run changes nothing.
    assert agent |> File.ls!() |> Enum.sort() == ["0.3.0", "current", "env"]
    assert {out, 0} = install(etc, ctx.data)
    assert out =~ "the agent is installed (0.3.0)"

    # The OS disk's record that its Ignition's release is applied: no
    # later boot of this OS disk moves the box to it again.
    assert File.read!(Path.join(etc, "release-applied")) == "0.3.0\n"
  end

  # What root runs comes from a tree the agent can't write (it owns
  # agent/, to update itself), with the units pointed at it.
  test "puts what root runs in root/, outside the agent's reach", ctx do
    etc = render_etc(ctx.root, ctx.key, release(ctx.files))
    assert {_, 0} = install(etc, ctx.data)

    root = Path.join(ctx.data, "root")
    assert {:ok, "0.3.0"} = File.read_link(Path.join(root, "current"))

    for f <- ~w(bin/crew-vmctl bin/cloud-hypervisor) do
      assert File.read!(Path.join([root, "0.3.0", f])) ==
               File.read!(Path.join([ctx.data, "agent/0.3.0", f]))

      assert Bitwise.band(File.stat!(Path.join([root, "0.3.0", f])).mode, 0o022) == 0, f
    end

    # The release still carries Firecracker; root runs only the VMM it uses.
    assert File.exists?(Path.join(ctx.data, "agent/0.3.0/bin/firecracker"))
    assert Enum.sort(File.ls!(Path.join(root, "0.3.0/bin"))) == ["cloud-hypervisor", "crew-vmctl"]

    assert File.read!(Path.join(root, "0.3.0/etc/nft.conf")) =~ "table inet crew"
    assert File.exists?(Path.join(root, "0.3.0/etc/connlimit.rules"))

    units = File.ls!(Path.join(root, "0.3.0/etc/systemd")) |> Enum.sort()
    assert units == vmctl_units()

    for unit <- units do
      text = File.read!(Path.join([root, "0.3.0/etc/systemd", unit]))
      refute text =~ "/srv/crew/agent/current/bin/", unit

      for line <- String.split(text, "\n"), line =~ ~r/^Exec/ do
        assert line =~ ~r{=/srv/crew/root/current/bin/crew-vmctl }, "#{unit}: #{line}"
      end
    end
  end

  # A release from before Cloud Hypervisor: Flatcar boxes no longer run
  # Firecracker, whatever the box's marker files say.
  test "refuses a release without Cloud Hypervisor", ctx do
    entries =
      Enum.reject(agent_entries("0.3.0"), fn {path, _} -> path == "bin/cloud-hypervisor" end)

    bytes = tarball(entries)
    File.write!(ctx.files["agent"].path, bytes)
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    sig = CrewProtocol.Auth.sign_release("0.3.0", "linux-arm64", sha, ctx.key.private)
    files = ctx.files |> put_in(["agent", :sha256], sha) |> put_in(["agent", :signature], sig)
    etc = render_etc(ctx.root, ctx.key, release(files))

    assert {out, 1} = install(etc, ctx.data)
    assert out =~ "the release has no bin/cloud-hypervisor"
    refute File.exists?(Path.join(ctx.data, "agent/current"))
    refute File.exists?(Path.join(ctx.data, "root/current"))
  end

  test "refuses a release without crew-vmctl's units", ctx do
    entries = Enum.reject(agent_entries("0.3.0"), fn {path, _} -> path =~ "crew-net.service" end)
    bytes = tarball(entries)
    File.write!(ctx.files["agent"].path, bytes)
    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
    sig = CrewProtocol.Auth.sign_release("0.3.0", "linux-arm64", sha, ctx.key.private)
    files = ctx.files |> put_in(["agent", :sha256], sha) |> put_in(["agent", :signature], sig)
    etc = render_etc(ctx.root, ctx.key, release(files))

    assert {out, 1} = install(etc, ctx.data)
    assert out =~ "the release has no etc/systemd/crew-net.service"
    refute File.exists?(Path.join(ctx.data, "agent/current"))
    refute File.exists?(Path.join(ctx.data, "root/current"))
  end

  test "native install under a private umask exposes only its selected VMM in root/current",
       ctx do
    files = write_release(Path.join(ctx.root, "native"), ctx.key, "0.3.0", "linux-amd64")

    etc = render_etc(ctx.root, ctx.key, release(files), %{arch: "amd64"})
    File.write!(Path.join(etc, "native-worker"), "{}")
    File.write!(Path.join(etc, "box.env"), "CREW_BOX_TYPE=linux-native\nCREW_BOX_NAME=test\n")

    {out, status} =
      System.cmd("sh", ["-c", ~S(umask 077; exec sh "$1/agent-install.sh"), "sh", etc],
        env: [
          {"CREW_BOX_ETC", etc},
          {"CREW_BOX_DATA", ctx.data},
          {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
          {"STUB_UNAME_M", "x86_64"}
        ],
        stderr_to_stdout: true
      )

    assert status == 0, out
    bin = Path.join(ctx.data, "root/current/bin")
    assert Enum.sort(File.ls!(bin)) == ["cloud-hypervisor", "crew-vmctl"]
    assert Bitwise.band(File.stat!(bin).mode, 0o001) == 1
    assert File.read!(Path.join(ctx.data, "agent/env")) =~ "CREW_DRIVER=cloud-hypervisor"
  end

  test "refuses a tarball that isn't the one the Ignition names", ctx do
    File.write!(ctx.files["agent"].path, tarball(agent_entries("evil")))
    etc = render_etc(ctx.root, ctx.key, release(ctx.files))

    assert {out, 1} = install(etc, ctx.data)
    assert out =~ "the agent doesn't match its SHA-256"
    refute File.exists?(Path.join(ctx.data, "agent/current"))
    assert File.ls!(Path.join(ctx.data, "agent")) == []
  end

  test "refuses a signature the release key didn't make", ctx do
    other = Crew.ImageFixtures.keypair()

    sig =
      CrewProtocol.Auth.sign_release(
        "0.3.0",
        "linux-arm64",
        ctx.files["cache"].sha256,
        other.private
      )

    files = put_in(ctx.files, ["cache", :signature], sig)
    etc = render_etc(ctx.root, ctx.key, release(files))

    assert {out, 1} = install(etc, ctx.data)
    assert out =~ "the cache's signature doesn't verify against the release key (SHA256:"
    refute File.exists?(Path.join(ctx.data, "agent/current"))
  end

  test "refuses a signature over another target", ctx do
    sig =
      CrewProtocol.Auth.sign_release(
        "0.3.0",
        "linux-amd64",
        ctx.files["agent"].sha256,
        ctx.key.private
      )

    etc = render_etc(ctx.root, ctx.key, release(put_in(ctx.files, ["agent", :signature], sig)))
    assert {out, 1} = install(etc, ctx.data)
    assert out =~ "the agent's signature doesn't verify"
  end

  # An arm64 Ignition on an x86-64 machine would verify and install
  # binaries that can't run there, so nothing is fetched or changed.
  test "refuses a release for another machine's arch", ctx do
    etc = render_etc(ctx.root, ctx.key, release(ctx.files))
    assert {out, 1} = install(etc, ctx.data, [{"STUB_UNAME_M", "x86_64"}])
    assert out =~ "crew-box: the release is for linux-arm64, and this box is linux-amd64"
    refute out =~ "downloading"
    assert File.ls!(Path.join(ctx.data, "agent")) == []
    refute File.exists?(Path.join(ctx.data, "root"))
  end

  # A reprovision's Ignition brings a release (release.env), and the box
  # moves to it at boot (crew-agent-upgrade) when it's newer than anything
  # the data disk has had: how a Firecracker box, whose old OS disk can't
  # install a release without Firecracker, gets onto Cloud Hypervisor.
  # release.env stays on the OS disk and this runs at every boot, so it
  # never takes a box back.
  describe "a reprovision's release" do
    @old_settings "CREW_URL=wss://crew.tail1234.ts.net/agent/websocket\n" <>
                    "CREW_BOX_NAME=m3max\n" <>
                    "CREW_DRIVER=firecracker\n" <>
                    "CREW_CACHE_MGMT_URL=http://127.0.0.1:7780\n" <>
                    "CREW_LOG_LEVEL=debug\n"

    # A box an older release's scripts installed: the agent and root's half
    # at `version`, root running jailer and Firecracker, the settings
    # saying so, and an update that never joined.
    defp firecracker_box(ctx, version) do
      files =
        write_release(Path.join(ctx.root, "rel-#{version}"), ctx.key, version, "linux-arm64")

      etc = render_etc(ctx.root, ctx.key, release(files, %{version: version}))
      assert {_, 0} = install(etc, ctx.data)

      bin = Path.join(ctx.data, "root/#{version}/bin")
      File.rm!(Path.join(bin, "cloud-hypervisor"))
      for b <- ~w(jailer firecracker), do: File.write!(Path.join(bin, b), "#!/bin/sh\n")

      agent = Path.join(ctx.data, "agent")
      File.write!(Path.join(agent, "env"), @old_settings)
      File.ln_s!("0.1.0", Path.join(agent, "previous"))
      File.ln_s!("0.1.0", Path.join(ctx.data, "root/previous"))
      File.write!(Path.join(agent, "update-pending"), ~s({"version":"#{version}"}))
      agent
    end

    # The Ignition's release: ctx.files' (0.3.0), or `files` as a release
    # or `release/2`'s map.
    defp reprovision_etc(ctx, files \\ nil) do
      release =
        case files || ctx.files do
          %{version: _} = release -> release
          files -> release(files)
        end

      render_etc(ctx.root, ctx.key, release, %{mode: :reprovision, join_token: nil})
    end

    # A signed release whose agent tarball lacks `path`.
    defp release_without(ctx, version, path) do
      files =
        write_release(Path.join(ctx.root, "rel-#{version}"), ctx.key, version, "linux-arm64")

      bytes = tarball(Enum.reject(agent_entries(version), fn {p, _} -> p == path end))
      File.write!(files["agent"].path, bytes)
      sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
      sig = CrewProtocol.Auth.sign_release(version, "linux-arm64", sha, ctx.key.private)
      files |> put_in(["agent", :sha256], sha) |> put_in(["agent", :signature], sig)
    end

    test "moves a Firecracker box onto a newer release, and onto Cloud Hypervisor", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      etc = reprovision_etc(ctx)
      refute File.exists?(Path.join(etc, "provision.env"))

      assert {out, 0} = install(etc, ctx.data)
      assert out =~ "crew-box: moving the agent from 0.2.0 to 0.3.0"
      assert out =~ "crew-box: installed the agent 0.3.0"

      root = Path.join(ctx.data, "root")
      assert File.read_link!(Path.join(agent, "current")) == "0.3.0"
      assert File.read_link!(Path.join(root, "current")) == "0.3.0"

      assert Enum.sort(File.ls!(Path.join(root, "0.3.0/bin"))) == [
               "cloud-hypervisor",
               "crew-vmctl"
             ]

      assert File.read!(Path.join(root, "version-floor")) == "0.3.0\n"

      # The box's settings, with only the driver changed.
      assert File.read!(Path.join(agent, "env")) ==
               String.replace(@old_settings, "=firecracker", "=cloud-hypervisor")

      assert Bitwise.band(File.stat!(Path.join(agent, "env")).mode, 0o777) == 0o600

      # Nothing to roll back to, as after a first install: the release it
      # left can't run as this box is set up now.
      for link <- [Path.join(agent, "previous"), Path.join(root, "previous")],
          do: assert({:error, _} = File.read_link(link))

      refute File.exists?(Path.join(agent, "update-pending"))
      # The release it left stays until an update prunes it.
      assert File.dir?(Path.join(agent, "0.2.0"))
      assert File.dir?(Path.join(root, "0.2.0"))

      # The next boot finds it installed, and says so only in the journal.
      assert {out, 0} = install(etc, ctx.data)
      assert out =~ "the agent is installed (0.3.0)"
      refute out =~ "crew-box:"
    end

    # A move sets them after agent/current, so one that stopped in
    # between leaves them to the next boot, which finds the agent on the
    # release.env's release.
    test "sets the driver a move that stopped after agent/current left", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      assert {_, 0} = install(reprovision_etc(ctx), ctx.data)
      File.write!(Path.join(agent, "env"), @old_settings)

      assert {out, 0} = install(reprovision_etc(ctx), ctx.data)
      assert out =~ "the agent is installed (0.3.0)"
      refute out =~ "downloading"

      assert File.read!(Path.join(agent, "env")) ==
               String.replace(@old_settings, "=firecracker", "=cloud-hypervisor")

      assert Enum.sort(File.ls!(agent)) == ["0.2.0", "0.3.0", "current", "env"]
    end

    # The control plane's store had only the release the box already
    # runs, one from before Cloud Hypervisor: its agent knows no
    # cloud-hypervisor driver, so its settings stay as they are.
    test "leaves a Firecracker box on the release.env's release as it is", ctx do
      agent = firecracker_box(ctx, "0.3.0")
      floor = File.read!(Path.join(ctx.data, "root/version-floor"))

      assert {out, 0} = install(reprovision_etc(ctx), ctx.data)
      assert out =~ "the agent is installed (0.3.0)"
      refute out =~ "crew-box:"
      assert File.read!(Path.join(agent, "env")) == @old_settings
      assert File.read_link!(Path.join(agent, "current")) == "0.3.0"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.3.0"
      assert File.read!(Path.join(ctx.data, "root/version-floor")) == floor
      refute Enum.any?(File.ls!(agent), &String.starts_with?(&1, ".install."))
    end

    # The control plane had no release for the arch, so the Ignition has
    # no release.env: crew-agent-upgrade runs anyway, for a move a power
    # cut stopped, and otherwise leaves the box as it is.
    test "an Ignition without a release leaves the box as it is", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      etc = render_etc(ctx.root, ctx.key, nil, %{mode: :reprovision, join_token: nil})
      refute File.exists?(Path.join(etc, "release.env"))

      assert {out, 0} = install(etc, ctx.data)
      refute out =~ "crew-box:"
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.2.0"
      assert File.read!(Path.join(agent, "env")) == @old_settings
    end

    # Neither release has Cloud Hypervisor: root's half refuses the new
    # one before anything moves.
    test "a newer release without Cloud Hypervisor leaves the box as it is", ctx do
      agent = firecracker_box(ctx, "0.3.1")
      floor = File.read!(Path.join(ctx.data, "root/version-floor"))
      files = release_without(ctx, "0.3.2", "bin/cloud-hypervisor")

      assert {out, 1} =
               install(reprovision_etc(ctx, release(files, %{version: "0.3.2"})), ctx.data)

      assert out =~ "crew-box: the release has no bin/cloud-hypervisor"
      assert File.read_link!(Path.join(agent, "current")) == "0.3.1"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.3.1"
      assert File.read!(Path.join(agent, "env")) == @old_settings
      assert File.read!(Path.join(ctx.data, "root/version-floor")) == floor
      refute File.exists?(Path.join(ctx.data, "root/0.3.2"))
      refute File.exists?(Path.join(agent, "0.3.2"))
    end

    # head, stubbed, reads the old settings and fails without a byte, or
    # prints nothing: the box keeps its settings, and the console says the
    # next boot tries again. Whether the box moves or is already on the
    # release.
    @unset "crew-box: couldn't set CREW_DRIVER=cloud-hypervisor in the agent's settings; " <>
             "the next boot tries again"

    for {label, body} <- [{"fails", "exit 1"}, {"reads nothing", "exit 0"}],
        {path, version} <- [{"a move", "0.2.0"}, {"a box on the release", "0.3.0"}] do
      test "a read of the settings that #{label} leaves them, on #{path}", ctx do
        agent = firecracker_box(ctx, unquote(version))
        stub = Path.join(ctx.root, "head-stub")
        File.mkdir_p!(stub)

        File.write!(Path.join(stub, "head"), """
        #!/bin/sh
        case "$*" in -c\\ 6553*) #{unquote(body)} ;; esac
        exec #{System.find_executable("head")} "$@"
        """)

        File.chmod!(Path.join(stub, "head"), 0o755)
        path = Enum.join([stub, ctx.bin, System.get_env("PATH")], ":")

        # On the release already: one with Cloud Hypervisor.
        if unquote(version) == "0.3.0" do
          root_bin = Path.join(ctx.data, "root/0.3.0/bin")
          File.write!(Path.join(root_bin, "cloud-hypervisor"), "#!/bin/sh\n")
          File.chmod!(Path.join(root_bin, "cloud-hypervisor"), 0o755)
        end

        assert {out, 0} = install(reprovision_etc(ctx), ctx.data, [{"PATH", path}])
        assert out =~ @unset
        assert File.read!(Path.join(agent, "env")) == @old_settings
        assert File.read_link!(Path.join(agent, "current")) == "0.3.0"
      end
    end

    # Settings are a few lines: past 64 KiB they're left as they are, not
    # cut there.
    test "settings over 64 KiB are left as they are", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      big = @old_settings <> String.duplicate("# padding\n", 7000)
      File.write!(Path.join(agent, "env"), big)

      assert {out, 0} = install(reprovision_etc(ctx), ctx.data)
      assert out =~ @unset
      assert File.read!(Path.join(agent, "env")) == big
      assert File.read_link!(Path.join(agent, "current")) == "0.3.0"
    end

    test "adds the driver to settings that lack it", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      settings = String.replace(@old_settings, "CREW_DRIVER=firecracker\n", "")
      File.write!(Path.join(agent, "env"), settings)

      assert {_, 0} = install(reprovision_etc(ctx), ctx.data)
      assert File.read!(Path.join(agent, "env")) == settings <> "CREW_DRIVER=cloud-hypervisor\n"
    end

    # The agent owns agent/: root writes its own file there, and never
    # copies what a link the agent left points at.
    test "replaces settings the agent swapped for a link, reading nothing through it", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      secret = Path.join(ctx.root, "root-only.env")
      File.write!(secret, "CREW_SECRET=root-only\n")
      File.rm!(Path.join(agent, "env"))
      File.ln_s!(secret, Path.join(agent, "env"))

      assert {_, 0} = install(reprovision_etc(ctx), ctx.data)
      env = Path.join(agent, "env")
      assert {:error, :einval} = File.read_link(env)
      refute File.read!(env) =~ "root-only"
      assert File.read!(env) =~ "CREW_DRIVER=cloud-hypervisor\n"
      assert File.read!(secret) == "CREW_SECRET=root-only\n"
    end

    # Another account's directory, like crewcache's /srv/crew/cache: root
    # must replace the link, not write a file of its own in there.
    test "replaces settings the agent swapped for a link to a directory", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      cache = Path.join(ctx.root, "cache")
      File.mkdir_p!(cache)
      File.write!(Path.join(cache, "env"), "CREW_CACHE_SECRET=crewcache-only\n")
      File.rm!(Path.join(agent, "env"))
      File.ln_s!(cache, Path.join(agent, "env"))

      assert {_, 0} = install(reprovision_etc(ctx), ctx.data)
      env = Path.join(agent, "env")
      assert {:error, :einval} = File.read_link(env)
      assert File.regular?(env)
      assert File.read!(env) =~ "CREW_DRIVER=cloud-hypervisor\n"
      refute File.read!(env) =~ "crewcache-only"
      assert File.ls!(cache) == ["env"]
      assert File.read!(Path.join(cache, "env")) == "CREW_CACHE_SECRET=crewcache-only\n"
    end

    # The agent swaps the plain file it had for a link between root's
    # look at it and root's read (awk, stubbed, does the swap first): root
    # reads only what it looked at.
    test "reads the settings it looked at, not a link swapped in after", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      env = Path.join(agent, "env")
      secret = Path.join(ctx.root, "root-only.env")
      File.write!(secret, "CREW_SECRET=root-only\n")
      swap = Path.join(ctx.root, "swap")
      File.mkdir_p!(swap)

      File.write!(Path.join(swap, "awk"), """
      #!/bin/sh
      case "$*" in
        *CREW_DRIVER*) rm -f "#{env}"; ln -s "#{secret}" "#{env}" ;;
      esac
      exec #{System.find_executable("awk")} "$@"
      """)

      File.chmod!(Path.join(swap, "awk"), 0o755)
      path = Enum.join([swap, ctx.bin, System.get_env("PATH")], ":")

      assert {_, 0} = install(reprovision_etc(ctx), ctx.data, [{"PATH", path}])
      assert {:error, :einval} = File.read_link(env)
      refute File.read!(env) =~ "root-only"
      assert File.read!(env) == String.replace(@old_settings, "=firecracker", "=cloud-hypervisor")
      assert File.read!(secret) == "CREW_SECRET=root-only\n"
    end

    for {label, version} <- [{"the same release", "0.3.0"}, {"a newer one", "0.4.0"}] do
      test "leaves a box on #{label} as it is", ctx do
        files =
          write_release(Path.join(ctx.root, "rel"), ctx.key, unquote(version), "linux-arm64")

        etc = render_etc(ctx.root, ctx.key, release(files, %{version: unquote(version)}))
        assert {_, 0} = install(etc, ctx.data)
        env = File.read!(Path.join(ctx.data, "agent/env"))

        assert {out, 0} = install(reprovision_etc(ctx), ctx.data)
        assert out =~ "the agent is installed (#{unquote(version)})"
        refute out =~ "downloading"
        assert File.read_link!(Path.join(ctx.data, "agent/current")) == unquote(version)
        assert File.read_link!(Path.join(ctx.data, "root/current")) == unquote(version)
        assert File.read!(Path.join(ctx.data, "agent/env")) == env
      end
    end

    # An admin took the box back to 0.2.0 (allow-downgrade), from 0.3.5:
    # root's floor is still 0.3.5, and a release below it isn't one the
    # box has never had.
    test "doesn't undo a downgrade an admin allowed", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      File.write!(Path.join(ctx.data, "root/version-floor"), "0.3.5\n")

      assert {out, 0} = install(reprovision_etc(ctx), ctx.data)
      assert out =~ "the agent is installed (0.2.0)"
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read!(Path.join(agent, "env")) == @old_settings
    end

    # Moved to 0.3.0, the box is taken back to 0.2.5, a Cloud Hypervisor
    # release, by an update an admin allowed: both halves on 0.2.5, and
    # root's floor still 0.3.0. The OS disk's release.env still says
    # 0.3.0, at the floor, but it's been applied: the boot leaves the box.
    test "doesn't undo a downgrade an admin allowed after the move", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      etc = reprovision_etc(ctx)
      assert {_, 0} = install(etc, ctx.data)

      for half <- [agent, Path.join(ctx.data, "root")] do
        File.cp_r!(Path.join(half, "0.3.0"), Path.join(half, "0.2.5"))
        File.rm!(Path.join(half, "current"))
        File.ln_s!("0.2.5", Path.join(half, "current"))
      end

      assert File.read!(Path.join(ctx.data, "root/version-floor")) == "0.3.0\n"

      assert {out, 0} = install(etc, ctx.data)
      assert out =~ "the agent is installed (0.2.5)"
      refute out =~ "crew-box:"
      assert File.read_link!(Path.join(agent, "current")) == "0.2.5"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.2.5"
    end

    # The record says 0.3.0 is applied, but the data disk lost the move's
    # last rename: the agent is on 0.2.0, root on 0.3.0, and root/moving
    # records the move. The record is written only once agent/current is
    # on the disk, so it can't be so; if it is, the move runs again.
    defp record_outlived_rename(ctx) do
      agent = firecracker_box(ctx, "0.2.0")
      etc = reprovision_etc(ctx)
      root = Path.join(ctx.data, "root")
      File.cp_r!(Path.join(root, "0.2.0"), Path.join(root, "0.3.0"))
      File.rm!(Path.join(root, "current"))
      File.ln_s!("0.3.0", Path.join(root, "current"))
      File.write!(Path.join(root, "moving"), "0.2.0 0.3.0\n")
      File.write!(Path.join(etc, "release-applied"), "0.3.0\n")
      {agent, etc, root}
    end

    defp moved(agent, root) do
      assert File.read_link!(Path.join(agent, "current")) == "0.3.0"
      assert File.read_link!(Path.join(root, "current")) == "0.3.0"
      assert "cloud-hypervisor" in File.ls!(Path.join(root, "0.3.0/bin"))
    end

    test "moves again when the record outlived the move's last rename", ctx do
      {agent, etc, root} = record_outlived_rename(ctx)
      assert {out, 0} = install(etc, ctx.data)
      assert out =~ "crew-box: installed the agent 0.3.0"
      moved(agent, root)
    end

    # Putting the move back takes the record with it, so a boot whose
    # download then fails leaves the next one to move.
    test "a record put back with its move stays gone when the download fails", ctx do
      {agent, etc, root} = record_outlived_rename(ctx)
      net = net_stubs(ctx, List.duplicate("6", 200))
      assert {_, 1} = install(etc, ctx.data, net.env)
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read_link!(Path.join(root, "current")) == "0.2.0"
      refute File.exists?(Path.join(etc, "release-applied"))

      assert {out, 0} = install(etc, ctx.data)
      assert out =~ "crew-box: installed the agent 0.3.0"
      moved(agent, root)
    end

    # The same put back by `agent-install.sh reconcile` alone (ExecStopPost,
    # or crew-root-units' ExecStartPre), which reads no release.env.
    test "a record put back by reconcile alone stays gone", ctx do
      {agent, etc, root} = record_outlived_rename(ctx)
      assert {_, 0} = reconcile_only(etc, ctx.data)
      assert File.read_link!(Path.join(root, "current")) == "0.2.0"
      refute File.exists?(Path.join(etc, "release-applied"))

      assert {out, 0} = install(etc, ctx.data)
      assert out =~ "crew-box: installed the agent 0.3.0"
      moved(agent, root)
    end

    # The record can't be written (a directory where its new copy goes):
    # the move stands, and the next boot, finding the box on the release,
    # writes it.
    test "a record it can't write doesn't fail the move", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      etc = reprovision_etc(ctx)
      File.mkdir_p!(Path.join(etc, "release-applied.new"))

      assert {out, 0} = install(etc, ctx.data)
      assert out =~ "crew-box: installed the agent 0.3.0"
      assert File.read_link!(Path.join(agent, "current")) == "0.3.0"
      refute File.exists?(Path.join(etc, "release-applied"))

      File.rm_rf!(Path.join(etc, "release-applied.new"))
      assert {out, 0} = install(etc, ctx.data)
      refute out =~ "downloading"
      assert File.read!(Path.join(etc, "release-applied")) == "0.3.0\n"
    end

    # The floor is recorded before anything moves: a move that stopped
    # after it is the same release again at the next boot.
    test "moves to the release root's floor already names", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      File.write!(Path.join(ctx.data, "root/version-floor"), "0.3.0\n")

      assert {out, 0} = install(reprovision_etc(ctx), ctx.data)
      assert out =~ "crew-box: installed the agent 0.3.0"
      assert File.read_link!(Path.join(agent, "current")) == "0.3.0"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.3.0"
    end

    # Root's half is copied out of the release (lib.sh's root_half): a
    # copy that fails part way (cp, stubbed, writes half the VMM and
    # fails) stops the move before anything points at it.
    test "a copy of root's half that fails leaves the box on the release it has", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      floor = File.read!(Path.join(ctx.data, "root/version-floor"))
      stub = Path.join(ctx.root, "cp-fails")
      File.mkdir_p!(stub)

      File.write!(Path.join(stub, "cp"), """
      #!/bin/sh
      case "$1" in
        */bin/cloud-hypervisor) head -c 8 "$1" > "$2"; exit 1 ;;
      esac
      exec #{System.find_executable("cp")} "$@"
      """)

      File.chmod!(Path.join(stub, "cp"), 0o755)
      path = Enum.join([stub, ctx.bin, System.get_env("PATH")], ":")

      assert {out, 1} = install(reprovision_etc(ctx), ctx.data, [{"PATH", path}])
      assert out =~ "crew-box: couldn't copy bin/cloud-hypervisor into root's half"
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.2.0"
      assert File.read!(Path.join(agent, "env")) == @old_settings
      assert File.read!(Path.join(ctx.data, "root/version-floor")) == floor
      refute File.exists?(Path.join(ctx.data, "root/0.3.0"))
      refute File.exists?(Path.join(agent, "0.3.0"))
    end

    # grep, stubbed, can't read the copied unit (exit 2): that's no clean
    # bill for it.
    test "a unit root can't check leaves the box on the release it has", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      stub = Path.join(ctx.root, "grep-fails")
      File.mkdir_p!(stub)

      File.write!(Path.join(stub, "grep"), """
      #!/bin/sh
      case "$*" in "-q /srv/crew/agent/ "*) exit 2 ;; esac
      exec #{System.find_executable("grep")} "$@"
      """)

      File.chmod!(Path.join(stub, "grep"), 0o755)
      path = Enum.join([stub, ctx.bin, System.get_env("PATH")], ":")

      assert {out, 1} = install(reprovision_etc(ctx), ctx.data, [{"PATH", path}])
      assert out =~ "crew-box: couldn't check root's etc/systemd/crew-vmctl.socket"
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.2.0"
      refute File.exists?(Path.join(ctx.data, "root/0.3.0"))
    end

    test "a release that doesn't check out leaves the box on the one it has", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      files = put_in(ctx.files, ["agent", :sha256], String.duplicate("0", 64))

      assert {out, 1} = install(reprovision_etc(ctx, files), ctx.data)
      assert out =~ "the agent doesn't match its SHA-256"
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.2.0"
      assert File.read!(Path.join(agent, "env")) == @old_settings
      refute File.exists?(Path.join(ctx.data, "root/0.3.0"))
    end

    test "a release for another arch leaves the box as it is", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      floor = File.read!(Path.join(ctx.data, "root/version-floor"))

      assert {out, 1} = install(reprovision_etc(ctx), ctx.data, [{"STUB_UNAME_M", "x86_64"}])
      assert out =~ "crew-box: the release is for linux-arm64, and this box is linux-amd64"
      refute out =~ "downloading"
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.2.0"
      assert File.read!(Path.join(agent, "env")) == @old_settings
      assert File.read!(Path.join(ctx.data, "root/version-floor")) == floor
      refute File.exists?(Path.join(ctx.data, "root/0.3.0"))
    end

    # At boot the network may still be coming up: a move waits up to 5
    # minutes for it, and for answers worth asking again, and gives up at
    # once on one that can't change, like a 404.
    test "waits for the network to come up, and for a server that's busy", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      net = net_stubs(ctx, ["6", "7", "22:503"])

      assert {out, 0} = install(reprovision_etc(ctx), ctx.data, net.env)
      assert out =~ "crew-box: installed the agent 0.3.0"
      assert File.read_link!(Path.join(agent, "current")) == "0.3.0"
      # Three failures and the agent, then the cache.
      assert length(curl_calls(net)) == 5
      assert File.read!(net.sleeps) == "5\n5\n5\n"
    end

    test "gives up on a 404 at once", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      net = net_stubs(ctx, ["22:404"])

      assert {out, 1} = install(reprovision_etc(ctx), ctx.data, net.env)
      assert out =~ "crew-box: couldn't download the agent"
      # Not curl's own --retry-all-errors either, which retries a 404.
      assert [call] = curl_calls(net)
      refute call =~ "--retry-all-errors"
      assert File.read!(net.sleeps) == ""
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
    end

    test "gives up on a network that doesn't come up within 5 minutes", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      net = net_stubs(ctx, List.duplicate("6", 1000))

      assert {out, 1} = install(reprovision_etc(ctx), ctx.data, net.env)
      assert out =~ "crew-box: couldn't download the agent"
      assert String.to_integer(String.trim(File.read!(net.clock))) in 300..305
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
    end

    test "bounds each transfer", ctx do
      firecracker_box(ctx, "0.2.0")
      net = net_stubs(ctx, [])

      assert {_, 0} = install(reprovision_etc(ctx), ctx.data, net.env)

      for call <- curl_calls(net) do
        assert call =~ "--connect-timeout 20 "
        assert call =~ "--max-time 600 "
        assert call =~ "--speed-limit 1024 --speed-time 60 "
      end
    end
  end

  # A move stopped after each step that changes the data disk, every one
  # an mv, ln, rm or sync: by a power cut (nothing after the step runs,
  # the script's cleanup included) or by the step failing. Either way
  # the box must be left on a pair that runs together, the release it had
  # or the new one, and the next boot must finish the move. After a power
  # cut, the next boot's Ignition may also be another one: one with an
  # older release, the release the move started from, or none. And a
  # power cut may leave the data disk only what was synced, while the OS
  # disk, another filesystem, keeps everything (`lost`), or the other way
  # round (`lost_os`).
  describe "a move that stops part way" do
    @stops [
      failure: :same,
      power_cut: :same,
      lost: :same,
      lost_os: :same,
      power_cut: :older,
      power_cut: :start,
      power_cut: :none
    ]

    @tag timeout: 300_000
    test "leaves the box on one pair or the other, and the next boot moves it", ctx do
      full = scenario(ctx, "full")
      firecracker_box(full, "0.2.0")
      stubs = step_stubs(full, [])
      assert {_, 0} = install(reprovision_etc(full), full.data, stubs.env)
      steps = stubs.log |> File.read!() |> String.split("\n", trim: true)
      assert length(steps) > 10

      # The record is on the OS disk before anything goes on.
      record =
        Enum.find_index(steps, &(&1 =~ ~r{^mv -f \S+/release-applied\.new \S+/release-applied$}))

      assert record && Enum.at(steps, record + 1) =~ ~r/^sync/, inspect(steps)

      problems =
        for(n <- 1..length(steps), {how, next} <- @stops, do: {n, how, next})
        |> Task.async_stream(&stop_at(ctx, &1),
          timeout: :infinity,
          max_concurrency: System.schedulers_online()
        )
        |> Enum.flat_map(fn
          {:ok, :ok} ->
            []

          {:ok, {{n, how, next}, why}} ->
            ["#{how} after step #{n} (#{Enum.at(steps, n - 1)}), then #{next}: #{why}"]
        end)

      assert problems == []
    end
  end

  # systemd kills the install at its timeout, or the OOM killer does,
  # and the shell's cleanup never runs: crew-agent-upgrade's ExecStopPost
  # runs `agent-install.sh reconcile`, before the units ordered after it.
  describe "agent-install.sh reconcile" do
    defp reconcile_only(etc, data, env \\ []) do
      System.cmd("sh", [Path.join(etc, "agent-install.sh"), "reconcile"],
        env: [{"CREW_BOX_ETC", etc}, {"CREW_BOX_DATA", data} | env],
        stderr_to_stdout: true
      )
    end

    test "puts back root's half of a move killed between the links", ctx do
      full = scenario(ctx, "full")
      firecracker_box(full, "0.2.0")
      stubs = step_stubs(full, [])
      assert {_, 0} = install(reprovision_etc(full), full.data, stubs.env)
      steps = stubs.log |> File.read!() |> String.split("\n", trim: true)

      # root/current's relink: GNU mv's -T, or BSD mv's -h on a Mac.
      relink = ~r{^mv -f[Th] \S+/root/\.current\.new \S+/root/current$}
      n = Enum.find_index(steps, &(&1 =~ relink)) + 1

      sc = scenario(ctx, "killed")
      agent = firecracker_box(sc, "0.2.0")
      etc = reprovision_etc(sc)
      install(etc, sc.data, step_stubs(sc, [{"STUB_STOP_AT", "#{n}"}]).env)
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read_link!(Path.join(sc.data, "root/current")) == "0.3.0"
      assert File.read!(Path.join(sc.data, "root/moving")) == "0.2.0 0.3.0\n"

      # Only that: it fetches nothing, though release.env is there.
      net = net_stubs(sc, [])
      assert {out, 0} = reconcile_only(etc, sc.data, net.env)
      assert out =~ "root's half is back on 0.2.0"
      assert curl_calls(net) == []
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read_link!(Path.join(sc.data, "root/current")) == "0.2.0"
      refute File.exists?(Path.join(sc.data, "root/moving"))
      assert File.read!(Path.join(agent, "env")) == @old_settings
    end

    # Root ahead of the agent without a record of this script's: an
    # online update's (root-install.sh), which has its own way back.
    test "does nothing without a record", ctx do
      agent = firecracker_box(ctx, "0.2.0")
      etc = reprovision_etc(ctx)
      assert {"", 0} = reconcile_only(etc, ctx.data)
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.2.0"

      File.cp_r!(Path.join(ctx.data, "root/0.2.0"), Path.join(ctx.data, "root/0.2.5"))
      File.rm!(Path.join(ctx.data, "root/current"))
      File.ln_s!("0.2.5", Path.join(ctx.data, "root/current"))

      # And it needs no release.env.
      File.rm!(Path.join(etc, "release.env"))
      assert {"", 0} = reconcile_only(etc, ctx.data)
      assert File.read_link!(Path.join(agent, "current")) == "0.2.0"
      assert File.read_link!(Path.join(ctx.data, "root/current")) == "0.2.5"
      refute File.exists?(Path.join(etc, "release-applied"))
    end
  end

  defp stop_at(ctx, {n, how, next}) do
    sc = scenario(ctx, "#{how}-#{next}-#{n}")
    agent = firecracker_box(sc, "0.2.0")
    etc = reprovision_etc(sc)
    status = cut(sc, etc, agent, n, how)
    pair = next_boot(sc, etc, agent, status, how, next)

    # Once the box is on the Ignition's release, a boot of the same OS
    # disk has recorded it, a cut before that included.
    if pair == :new and how != :failure and next == :same,
      do: assert(File.read(Path.join(etc, "release-applied")) == {:ok, "0.3.0\n"})

    # And the boot after that, with the network, finishes the move, or
    # finds it finished and installs nothing again.
    assert {out, 0} = install(etc, sc.data)
    if pair == :new, do: refute(out =~ "downloading", out)
    assert File.read!(Path.join(etc, "release-applied")) == "0.3.0\n"
    assert File.read_link!(Path.join(agent, "current")) == "0.3.0", out
    assert File.read_link!(Path.join(sc.data, "root/current")) == "0.3.0"

    assert Enum.sort(File.ls!(Path.join(sc.data, "root/0.3.0/bin"))) ==
             ["cloud-hypervisor", "crew-vmctl"]

    assert File.read!(Path.join(agent, "0.3.0/bin/crew_agent")) =~ "crew_agent 0.3.0"

    assert File.read!(Path.join(agent, "env")) ==
             String.replace(@old_settings, "=firecracker", "=cloud-hypervisor")

    assert File.read!(Path.join(sc.data, "root/version-floor")) == "0.3.0\n"
    # Nothing to roll back to, and nothing left over.
    assert Enum.sort(File.ls!(agent)) == ["0.2.0", "0.3.0", "current", "env"]

    assert Enum.sort(File.ls!(Path.join(sc.data, "root"))) == [
             "0.2.0",
             "0.3.0",
             "current",
             "version-floor"
           ]

    :ok
  rescue
    e in ExUnit.AssertionError -> {{n, how, next}, Exception.message(e)}
  end

  # The move, stopped after step n: by a failure, a power cut, or a power
  # cut after which one disk has only what was synced. Its status.
  defp cut(sc, etc, agent, n, how) do
    {disk, durable} = losing(sc, etc, how)
    if disk, do: {_, 0} = System.cmd("cp", ["-a", disk, durable])
    {_, status} = install(etc, sc.data, step_stubs(sc, cut_env(how, n, durable)).env)

    # One disk comes back with what was synced, the other with all of it.
    # The OS disk's record of the release must never be ahead of the move.
    if disk do
      File.rm_rf!(disk)
      File.rename!(durable, disk)

      refute File.read(Path.join(etc, "release-applied")) == {:ok, "0.3.0\n"} and
               File.read_link(Path.join(agent, "current")) == {:ok, "0.2.0"},
             "the record says applied, and the agent is on the release it had"
    end

    status
  end

  # The disk a cut loses unsynced writes on, and where the sync stub
  # keeps what was synced of it.
  defp losing(sc, _etc, :lost), do: {sc.data, Path.join(sc.root, "durable")}
  defp losing(sc, etc, :lost_os), do: {etc, Path.join(sc.root, "durable-etc")}
  defp losing(_sc, _etc, _how), do: {nil, nil}

  defp cut_env(:failure, n, _durable), do: [{"STUB_FAIL_AT", "#{n}"}]
  defp cut_env(:power_cut, n, _durable), do: [{"STUB_STOP_AT", "#{n}"}]
  defp cut_env(:lost, n, durable), do: [{"STUB_STOP_AT", "#{n}"}, {"STUB_DURABLE", durable}]

  defp cut_env(:lost_os, n, durable),
    do: [{"STUB_STOP_AT", "#{n}"}, {"STUB_DURABLE_ETC", durable}]

  # After a power cut, the next boot runs this before the agent or root's
  # half, and here the network isn't up. Its Ignition is the same one, or
  # one that moves nothing. The pair it leaves.
  defp next_boot(sc, _etc, agent, status, :failure, :same), do: runs_together(sc, agent, status)

  defp next_boot(sc, etc, agent, _status, _cut, :same) do
    {_, status} = install(etc, sc.data, offline(sc))
    runs_together(sc, agent, status)
  end

  defp next_boot(sc, _etc, agent, _status, :power_cut, next) do
    {out, status} = install(next_etc(sc, next), sc.data, offline(sc))
    assert status == 0, out
    pair(sc, agent)
  end

  defp offline(sc), do: net_stubs(sc, List.duplicate("6", 200)).env

  # The next boot's Ignition: an older release than the one the move
  # started from, that release, or no release at all (a control plane
  # with none for the arch).
  defp next_etc(sc, :older), do: reprovision_etc(sc, release(sc.files, %{version: "0.1.0"}))
  defp next_etc(sc, :start), do: reprovision_etc(sc, release(sc.files, %{version: "0.2.0"}))

  defp next_etc(sc, :none),
    do: render_etc(sc.root, sc.key, nil, %{mode: :reprovision, join_token: nil})

  # The pair runs together, and the run's status says which it is: a
  # move that failed, or one that finished.
  defp runs_together(sc, agent, status) do
    case pair(sc, agent) do
      :old -> assert status != 0, "it didn't move, and didn't fail"
      :new -> assert status == 0, "it moved, and failed"
    end

    pair(sc, agent)
  end

  # The links name one release, and what it needs is there: the release
  # the box had (:old) or the new one (:new).
  defp pair(sc, agent) do
    root = Path.join(sc.data, "root")

    case {File.read_link(Path.join(agent, "current")), File.read_link(Path.join(root, "current"))} do
      {{:ok, "0.2.0"}, {:ok, "0.2.0"}} ->
        assert File.read!(Path.join(agent, "0.2.0/bin/crew_agent")) =~ "crew_agent 0.2.0"
        assert "firecracker" in File.ls!(Path.join(root, "0.2.0/bin"))
        assert File.read!(Path.join(agent, "env")) == @old_settings
        :old

      {{:ok, "0.3.0"}, {:ok, "0.3.0"}} ->
        assert File.read!(Path.join(agent, "0.3.0/bin/crew_agent")) =~ "crew_agent 0.3.0"
        assert "cloud-hypervisor" in File.ls!(Path.join(root, "0.3.0/bin"))
        # Its settings may still say firecracker, which it reads as
        # cloud-hypervisor.
        assert File.read!(Path.join(agent, "env")) =~
                 ~r/CREW_DRIVER=(firecracker|cloud-hypervisor)\n/

        :new

      pair ->
        flunk("the box would start on agent and root #{inspect(pair)}")
    end
  end

  # A box of its own under the test's directory.
  defp scenario(ctx, name) do
    root = Path.join(ctx.root, name)
    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)
    File.cp!(Path.join(ctx.bin, "uname"), Path.join(bin, "uname"))
    data = Path.join(root, "srv-crew")
    File.mkdir_p!(Path.join(data, "agent"))
    %{ctx | root: root, data: data, bin: bin}
  end

  # mv, ln, rm and sync, counted: the nth call is the script's last
  # (STUB_STOP_AT, after it runs) or fails (STUB_FAIL_AT, instead).
  defp step_stubs(ctx, env) do
    dir = Path.join(ctx.root, "steps")
    File.mkdir_p!(dir)
    count = Path.join(dir, "count")
    log = Path.join(dir, "log")
    File.write!(count, "0\n")
    File.write!(log, "")

    # sync, with STUB_DURABLE set, copies the data directory there (with
    # STUB_DURABLE_ETC, /etc/crew-box's): what that disk keeps of a power
    # cut, if it keeps only what was synced.
    durable =
      for {var, dir} <- [{"STUB_DURABLE", "CREW_BOX_DATA"}, {"STUB_DURABLE_ETC", "CREW_BOX_ETC"}],
          into: "" do
        """
        if [ -n "${#{var}:-}" ]; then
          #{System.find_executable("rm")} -rf "$#{var}"
          #{System.find_executable("cp")} -a "$#{dir}" "$#{var}"
        fi
        """
      end

    for name <- ~w(mv ln rm sync) do
      real = if name == "sync", do: ":", else: System.find_executable(name)

      File.write!(Path.join(dir, name), """
      #!/bin/sh
      if [ "$1" = --version ]; then exec #{real} "$@"; fi
      n=$(($(cat "#{count}") + 1))
      echo "$n" > "#{count}"
      echo "#{name} $*" >> "#{log}"
      if [ "$n" = "${STUB_FAIL_AT:-}" ]; then exit 1; fi
      status=0
      #{real} "$@" || status=$?
      #{if name == "sync", do: durable, else: ""}
      if [ "$n" = "${STUB_STOP_AT:-}" ]; then kill -KILL "$PPID"; fi
      exit "$status"
      """)

      File.chmod!(Path.join(dir, name), 0o755)
    end

    %{env: [{"PATH", Enum.join([dir, ctx.bin, System.get_env("PATH")], ":")} | env], log: log}
  end

  # curl, sleep and date for the downloads: each curl call takes the next
  # of `plan`'s outcomes ("<exit>" or "<exit>:<HTTP code>"), and then runs
  # the real curl; sleep moves date's clock on instead of sleeping.
  defp net_stubs(ctx, plan) do
    dir = Path.join(ctx.root, "net-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    files = for f <- ~w(plan curl.log sleeps clock), into: %{}, do: {f, Path.join(dir, f)}
    File.write!(files["plan"], Enum.map_join(plan, &(&1 <> "\n")))
    File.write!(files["clock"], "0\n")
    for f <- ~w(curl.log sleeps), do: File.write!(files[f], "")

    stubs = [
      {"curl",
       """
       echo "$*" >> "#{files["curl.log"]}"
       next=$(head -n 1 "#{files["plan"]}")
       tail -n +2 "#{files["plan"]}" > "#{files["plan"]}.rest"
       #{System.find_executable("mv")} "#{files["plan"]}.rest" "#{files["plan"]}"
       case "$next" in
         "") exec #{System.find_executable("curl")} "$@" ;;
         *:*) printf '%s' "${next#*:}"; exit "${next%%:*}" ;;
         *) printf 000; exit "$next" ;;
       esac
       """},
      {"sleep",
       """
       echo "$1" >> "#{files["sleeps"]}"
       echo $(($(cat "#{files["clock"]}") + $1)) > "#{files["clock"]}"
       """},
      {"date", ~s(cat "#{files["clock"]}"\n)}
    ]

    for {name, body} <- stubs do
      File.write!(Path.join(dir, name), "#!/bin/sh\n" <> body)
      File.chmod!(Path.join(dir, name), 0o755)
    end

    %{
      env: [{"PATH", Enum.join([dir, ctx.bin, System.get_env("PATH")], ":")}],
      curl_log: files["curl.log"],
      sleeps: files["sleeps"],
      clock: files["clock"]
    }
  end

  defp curl_calls(net), do: net.curl_log |> File.read!() |> String.split("\n", trim: true)

  # crew-format-data's script, with blkid, blockdev, wipefs, mkfs.xfs and
  # udevadm stubbed. blkid finds a crew-data disk with STUB_LABELLED and
  # probes STUB_PROBE's lines on any device; blockdev's size is STUB_SIZE.
  defp format_stubs(root) do
    bin = Path.join(root, "format-stubs")
    log = Path.join(root, "format.log")
    File.mkdir_p!(bin)
    File.write!(log, "")

    for {name, body} <- [
          {"blkid",
           """
           echo "blkid $*" >> "#{log}"
           case "$*" in
             *LABEL=crew-data*) if [ -n "${STUB_LABELLED:-}" ]; then echo "$STUB_LABELLED"; exit 0; fi ;;
             -p*) if [ -n "${STUB_PROBE:-}" ]; then
                    case "$*" in
                      *"-s LABEL -o value"*) printf '%s\n' "$STUB_PROBE" | sed -n 's/^LABEL=//p' ;;
                      *) printf '%s\n' "$STUB_PROBE" ;;
                    esac
                    exit 0
                  fi ;;
           esac
           exit 2
           """},
          {"blockdev", ~s(echo "blockdev $*" >> "#{log}"\necho "${STUB_SIZE:?}"\n)},
          {"wipefs", ~s(echo "wipefs $*" >> "#{log}"\n[ -z "${STUB_WIPEFS_FAILS:-}" ]\n)},
          {"mkfs.xfs", ~s(echo "mkfs.xfs $*" >> "#{log}"\n[ -z "${STUB_MKFS_FAILS:-}" ]\n)},
          {"sync", ~s(echo "sync $*" >> "#{log}"\n)},
          {"udevadm", "exit 0\n"}
        ] do
      File.write!(Path.join(bin, name), "#!/bin/sh\n" <> body)
      File.chmod!(Path.join(bin, name), 0o755)
    end

    %{bin: bin, log: log}
  end

  defp format(ctx, args, env) do
    System.cmd("sh", [Path.join(ctx.etc, "format-data.sh") | List.wrap(args)],
      env:
        [
          {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
          {"CREW_BOX_ETC", ctx.etc},
          {"CREW_BOX_DEVICE_WAIT", "2"}
        ] ++ env,
      stderr_to_stdout: true
    )
  end

  # A crew-data disk under any name is left alone, and with none, the
  # configured device is what's formatted, or nothing is.
  # crew-box-status's line on the consoles, after the agent starts. Every
  # launcher's `crew-box reimage` follows the console until a line like
  # these, and one installed before this release stops at the first
  # "crew-box: the agent ..." line.
  describe "the boot's status line" do
    setup ctx do
      etc =
        render_etc(ctx.root, ctx.key, release(ctx.files), %{mode: :reprovision, join_token: nil})

      agent = Path.join(ctx.data, "agent")
      File.mkdir_p!(Path.join(agent, "0.2.0"))
      File.ln_s!("0.2.0", Path.join(agent, "current"))
      File.write!(Path.join(agent, "identity.json"), "{}")

      for {name, body} <- [
            {"mountpoint", "exit 0\n"},
            {"systemctl",
             """
             case "$*" in
               "is-failed --quiet crew-agent-upgrade.service") [ -n "${STUB_UPGRADE_FAILED:-}" ] ;;
               "is-active --quiet crew-agent.service") [ -z "${STUB_AGENT_DOWN:-}" ] ;;
               *) exit 1 ;;
             esac
             """}
          ] do
        File.write!(Path.join(ctx.bin, name), "#!/bin/sh\n" <> body)
        File.chmod!(Path.join(ctx.bin, name), 0o755)
      end

      %{etc: etc}
    end

    defp status(ctx, env) do
      {out, 0} =
        System.cmd("sh", [Path.join(ctx.etc, "status.sh")],
          env:
            [
              {"CREW_BOX_ETC", ctx.etc},
              {"CREW_BOX_DATA", ctx.data},
              {"PATH", ctx.bin <> ":" <> System.get_env("PATH")}
            ] ++ env,
          stderr_to_stdout: true
        )

      String.split(out, "\n", trim: true)
    end

    # What linux-vm.sh's follow stops at.
    @end_line ~r/^crew-box: (enrolled|agent started|there.s no agent|the agent|the data disk)/

    test "says the agent started", ctx do
      assert status(ctx, []) == ["crew-box: agent started (0.2.0)"]
    end

    # The move failed, so the release the box had started: every launcher
    # stops at the failure, ahead of "agent started".
    test "says a move that failed first, with where to look", ctx do
      lines = status(ctx, [{"STUB_UPGRADE_FAILED", "1"}])

      assert lines == [
               "crew-box: the agent couldn't move to 0.3.0 and is still on 0.2.0; " <>
                 "the next boot tries again (journalctl -u crew-agent-upgrade)",
               "crew-box: agent started (0.2.0)"
             ]

      assert [first | _] = Enum.filter(lines, &(&1 =~ @end_line))
      assert first =~ "crew-box: the agent couldn't move"
    end

    test "and that the agent didn't start either", ctx do
      lines = status(ctx, [{"STUB_UPGRADE_FAILED", "1"}, {"STUB_AGENT_DOWN", "1"}])
      assert [failed, "crew-box: the agent didn't start (journalctl -u crew-agent)"] = lines
      assert failed =~ "couldn't move to 0.3.0"
    end

    # The install was killed just after agent/current moved: the unit
    # failed, but the box is on the Ignition's release, so it moved.
    test "says nothing of a failed move when the box is on the release", ctx do
      agent = Path.join(ctx.data, "agent")
      File.mkdir_p!(Path.join(agent, "0.3.0"))
      File.rm!(Path.join(agent, "current"))
      File.ln_s!("0.3.0", Path.join(agent, "current"))

      assert status(ctx, [{"STUB_UPGRADE_FAILED", "1"}]) == ["crew-box: agent started (0.3.0)"]

      assert status(ctx, [{"STUB_UPGRADE_FAILED", "1"}, {"STUB_AGENT_DOWN", "1"}]) ==
               ["crew-box: the agent didn't start (journalctl -u crew-agent)"]
    end
  end

  describe "formatting the data disk" do
    setup ctx do
      Map.put(format_stubs(ctx.root), :etc, render_etc(ctx.root, ctx.key, release(ctx.files)))
    end

    test "leaves a crew-data disk alone, whatever it's called now", ctx do
      # Added as /dev/sdb; it's /dev/sdc this boot, and /dev/sdb is gone.
      assert {_, 0} = format(ctx, "/dev/crew-test-sdb", [{"STUB_LABELLED", "/dev/sdc"}])
      refute File.read!(ctx.log) =~ "mkfs.xfs"
    end

    test "with no crew-data disk and no device, formats nothing and says why", ctx do
      assert {out, 1} = format(ctx, "/dev/crew-test-sdb", [])

      assert out =~
               "crew-box: there's no data disk at /dev/crew-test-sdb, and no disk is labelled crew-data"

      refute File.read!(ctx.log) =~ "mkfs.xfs"
    end
  end

  # A one-disk box's partition 10 (§12.2), a regular file standing in for
  # it (CREW_BOX_FAKE_DEVICES): its first boot formats it whatever is on
  # it, and nothing after that ever does.
  describe "formatting a one-disk box's data partition" do
    # A 2 TB disk's partition 10: 1,875,350 MiB and a bit.
    @size 1_966_446_919_168

    setup ctx do
      opts = %{
        type: "linux-metal",
        disk_layout: "one",
        os_disk: "/dev/disk/by-id/nvme-Samsung_SSD_990_PRO_2TB_S7KHNJ0W"
      }

      etc = render_etc(ctx.root, ctx.key, release(ctx.files), opts)
      part = Path.join(ctx.root, "part10")
      File.write!(part, "")

      Map.merge(format_stubs(ctx.root), %{etc: etc, part: part})
    end

    defp format_partition(ctx, env) do
      format(ctx, ["--partition", ctx.part], [{"CREW_BOX_FAKE_DEVICES", "1"} | env])
    end

    defp fresh?(ctx), do: File.exists?(Path.join(ctx.etc, "fresh-data"))

    test "a first boot formats it, 16 MiB short of its end", ctx do
      assert fresh?(ctx)
      assert {out, 0} = format_partition(ctx, [{"STUB_SIZE", "#{@size}"}])
      assert out =~ "crew-box: formatting the data partition #{ctx.part}"

      log = File.read!(ctx.log)
      assert log =~ "wipefs -a #{ctx.part}"

      assert log =~
               "mkfs.xfs -q -K -f -L crew-data -m reflink=1 -d size=#{div(@size, 1_048_576) - 16}m #{ctx.part}"

      # wipefs first: mkfs.xfs mustn't find anything to refuse.
      assert :binary.match(log, "wipefs") < :binary.match(log, "mkfs.xfs")
      refute fresh?(ctx)
      # The marker's deletion is on disk before the box writes anything:
      # back after a power cut, it would format the box's data.
      assert log =~ ~r/mkfs\.xfs .*\nsync/
    end

    # The partition outlives a reinstall: a machine added again has the
    # box it was on it, which it mustn't come back as.
    test "a first boot formats it even when it's an old box's", ctx do
      env = [
        {"STUB_SIZE", "#{@size}"},
        {"STUB_LABELLED", ctx.part},
        {"STUB_PROBE", "LABEL=crew-data\nTYPE=xfs"}
      ]

      assert {_, 0} = format_partition(ctx, env)
      assert File.read!(ctx.log) =~ "mkfs.xfs"
      refute fresh?(ctx)
    end

    for {what, env, says} <- [
          {"wipefs", "STUB_WIPEFS_FAILS", "couldn't wipe the data partition"},
          {"mkfs.xfs", "STUB_MKFS_FAILS", "couldn't format the data partition"}
        ] do
      test "a first boot says why when #{what} fails, and keeps the marker", ctx do
        env = [{"STUB_SIZE", "#{@size}"}, {unquote(env), "1"}]
        assert {out, 1} = format_partition(ctx, env)
        assert out =~ "crew-box: #{unquote(says)} #{ctx.part}"
        assert fresh?(ctx)
      end
    end

    test "a first boot refuses a disk under 128 GiB", ctx do
      # A "128 GB" disk: 119 GiB, so a partition 10 of 87 GiB.
      size = 128_000_000_000 - 32 * 1_073_741_824

      assert {out, 1} = format_partition(ctx, [{"STUB_SIZE", "#{size}"}])
      assert out =~ "crew-box: the OS disk is under 128 GiB"
      log = File.read!(ctx.log)
      refute log =~ "wipefs"
      refute log =~ "mkfs.xfs"
    end

    test "a first boot takes a disk of 128 GiB", ctx do
      # Partition 10 ends at the last usable sector, 33 short of the end.
      size = 96 * 1_073_741_824 - 33 * 512
      assert {_, 0} = format_partition(ctx, [{"STUB_SIZE", "#{size}"}])
      assert File.read!(ctx.log) =~ "mkfs.xfs"
    end

    test "after that, keeps its crew-data filesystem", ctx do
      File.rm!(Path.join(ctx.etc, "fresh-data"))
      env = [{"STUB_PROBE", "LABEL=crew-data\nTYPE=xfs"}, {"STUB_SIZE", "#{@size}"}]

      assert {_, 0} = format_partition(ctx, env)
      log = File.read!(ctx.log)
      refute log =~ "wipefs"
      refute log =~ "mkfs.xfs"
    end

    # A reprovision whose partition 10 lost its filesystem: formatting it
    # would make a box with no identity under the old one's name.
    for {what, probe} <- [{"nothing", []}, {"another filesystem", ["LABEL=data\nTYPE=ext4"]}] do
      test "after that, never formats it, even with #{what} on it", ctx do
        File.rm!(Path.join(ctx.etc, "fresh-data"))
        env = [{"STUB_SIZE", "#{@size}"} | Enum.map(unquote(probe), &{"STUB_PROBE", &1})]

        assert {out, 1} = format_partition(ctx, env)

        assert out =~
                 "crew-box: the data partition #{ctx.part} has no crew-data filesystem"

        assert out =~ "add the box again"
        log = File.read!(ctx.log)
        refute log =~ "wipefs"
        refute log =~ "mkfs.xfs"
      end
    end

    test "says so when the partition isn't there", ctx do
      File.rm!(ctx.part)
      assert {out, 1} = format_partition(ctx, [{"STUB_SIZE", "#{@size}"}])
      assert out =~ "crew-box: there's no data partition at #{ctx.part}"
      refute File.read!(ctx.log) =~ "mkfs.xfs"
      assert fresh?(ctx)
    end
  end
end
