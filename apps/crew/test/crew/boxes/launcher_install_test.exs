defmodule Crew.Boxes.LauncherInstallTest do
  @moduledoc """
  The launchers' install paths (§12.3), run for real against stubs: the
  machine's paths under a directory of the test's own (`CREW_BOX_ROOT`),
  and stand-ins on PATH for what a Mac or a Linux host would run
  (vfkit, launchctl, hdiutil, sysctl, sw_vers; qemu, systemctl, useradd)
  and for the network (curl serves the control plane and the downloads).
  """
  use ExUnit.Case, async: true

  alias Crew.Boxes.{Flatcar, Launcher}

  @url "http://crew.test"

  setup do
    root = Crew.AgentReleaseFixtures.tmp_dir("launcher-root")
    bin = Path.join(root, "stubs")
    state = Path.join(root, "state")
    File.mkdir_p!(bin)
    File.mkdir_p!(state)

    # What curl hands out: Flatcar's image and kernel, and vfkit.
    image = Path.join(state, "image.bin")
    File.write!(image, :binary.copy("flatcar", 4096))
    {_, 0} = System.cmd("bzip2", ["-k", image])
    kernel = Path.join(state, "vmlinuz")
    File.write!(kernel, "a kernel")
    File.write!(Path.join(state, "ignition.json"), ~s({"ignition":{"version":"3.4.0"}}))

    %{root: root, bin: bin, state: state, image: image <> ".bz2", kernel: kernel}
  end

  defp stub(ctx, name, body) do
    path = Path.join(ctx.bin, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  defp sha(path, bits), do: :crypto.hash(bits, File.read!(path)) |> Base.encode16(case: :lower)

  # curl: the control plane (the Ignition, the launcher) and downloads.
  defp stub_curl(ctx, served) do
    cases =
      Enum.map_join(served, "\n", fn {pattern, file} ->
        ~s|  #{pattern}) cp "#{file}" "$out" ;;|
      end)

    stub(ctx, "curl", """
    out="" hdr="" fmt="" url=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -o) out=$2; shift 2 ;;
        -D) hdr=$2; shift 2 ;;
        -w) fmt=$2; shift 2 ;;
        -X | -H | --max-time | --retry | --retry-delay | --unix-socket) shift 2 ;;
        --data-urlencode)
          case "$2" in *@*) cp "${2#*@}" "#{ctx.state}/sent.${2%%@*}" ;; esac
          echo "data $2" >> "#{ctx.state}/curl.log"; shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
      esac
    done
    echo "get $url" >> "#{ctx.state}/curl.log"
    case "$url" in
      */agent/flatcar/ignition)
        code=${STUB_IGNITION_CODE:-200}
        if [ "$code" = 200 ]; then cp "#{ctx.state}/ignition.json" "$out"; else echo '{"error":"join token is invalid"}' > "$out"; fi
        printf 'HTTP/1.1 %s OK\\r\\nX-Crew-Box: devbox\\r\\n\\r\\n' "$code" > "$hdr"
        [ -z "$fmt" ] || printf '%s' "$code"
        exit 0 ;;
      */agent/flatcar/cachevm/ignition)
        code=${STUB_IGNITION_CODE:-200}
        if [ "$code" = 200 ]; then cp "#{ctx.state}/ignition.json" "$out"; else echo '{"error":"only a mac-vz box has a cache VM"}' > "$out"; fi
        printf 'HTTP/1.1 %s OK\\r\\nX-Crew-Box: m1ultra\\r\\nX-Crew-Cache-Token: cm_cache-token-0123456789abcdef0123456789\\r\\n\\r\\n' "$code" > "$hdr"
        [ -z "$fmt" ] || printf '%s' "$code"
        exit 0 ;;
      http://*:7780/host)
        [ -z "${STUB_HOST_DOWN:-}" ] || exit 7
        printf '{"boot_id":"%s","packages":[],"reboot_required":false}' "${STUB_BOOT:-c1c1c1c1-1111-4111-8111-111111111111}"
        exit 0 ;;
      */agent/*.sh) echo '#!/bin/sh' > "$out" ;;
    #{cases}
      *) echo "curl stub: no $url" >&2; exit 22 ;;
    esac
    """)
  end

  describe "mac-cache-vm.sh" do
    setup ctx do
      vfkit =
        stub(ctx, "vfkit-served", """
        echo "$*" >> "#{ctx.state}/vfkit.log"
        # The prep boot stages the config and powers off.
        for a in "$@"; do
          case "$a" in *logFilePath=*) log=${a#*logFilePath=} ;; esac
        done
        case "$*" in *--kernel*) echo "crew-box: config staged" >> "$log" ;; esac
        exit 0
        """)

      {:ok, script} = Launcher.script("mac-cache-vm", @url)
      pins = Flatcar.pins()

      script =
        script
        |> String.replace(pins["FLATCAR_IMAGE_SHA512_ARM64"], sha(ctx.image, :sha512))
        |> String.replace(pins["FLATCAR_KERNEL_SHA512_ARM64"], sha(ctx.kernel, :sha512))
        |> String.replace(pins["VFKIT_SHA256"], sha(vfkit, :sha256))

      launcher = Path.join(ctx.state, "mac-cache-vm.sh")
      File.write!(launcher, script)

      stub_curl(ctx, [
        {"*/vfkit", vfkit},
        {"*/flatcar_production_image.bin.bz2", ctx.image},
        {"*/flatcar_production_image.vmlinuz", ctx.kernel}
      ])

      stub(ctx, "uname", ~s|case "$1" in -m) echo arm64 ;; *) echo Darwin ;; esac\n|)
      stub(ctx, "id", ~s(if [ "$1" = -u ]; then echo 0; else exec /usr/bin/id "$@"; fi\n))
      stub(ctx, "sw_vers", "echo 15.1\n")

      stub(ctx, "sysctl", """
      case "$2" in
        machdep.cpu.brand_string) echo "${STUB_CHIP:-Apple M3 Max}" ;;
        hw.ncpu) echo 16 ;;
        hw.memsize) echo 68719476736 ;;
      esac
      """)

      # Loading a box's job boots it, and the box enrolls.
      stub(ctx, "launchctl", """
      echo "launchctl $*" >> "#{ctx.state}/launchctl.log"
      case "$1" in
        print) exit 1 ;;
        bootstrap)
          box=$(sed -n 's|.*<key>StandardOutPath</key><string>\\(.*\\)/vfkit.log</string>.*|\\1|p' "$3")
          case "$box" in
            */cachevm) echo "crew-box: cache ready" >> "$box/serial.log" ;;
            *) echo "crew-box: enrolled" >> "$box/serial.log" ;;
          esac ;;
      esac
      """)

      stub(ctx, "hdiutil", ~s(while [ $# -gt 1 ]; do [ "$1" = -o ] && : > "$2"; shift; done\n))
      stub(ctx, "cpio", "cat > /dev/null\n")
      stub(ctx, "pmset", "echo 'sleep 0'\n")
      stub(ctx, "chown", "exit 0\n")
      File.mkdir_p!(Path.join(ctx.root, "Library/LaunchDaemons"))
      %{launcher: launcher}
    end

    defp mac_install(ctx, env \\ []) do
      System.cmd(
        "sh",
        [ctx.launcher, "--token", "cj_test", "--cpus", "2", "--memory", "4", "--data", "100"],
        env:
          [{"PATH", ctx.bin <> ":" <> System.get_env("PATH")}, {"CREW_BOX_ROOT", ctx.root}] ++ env,
        stderr_to_stdout: true
      )
    end

    test "the former worker installation command points to mac-vz before touching the host",
         ctx do
      {out, status} = mac_install(ctx)
      assert status != 0
      assert out =~ "mac-vz"
      refute File.exists?(Path.join(ctx.root, "Library/Application Support/Crew"))
    end

    defp cache_install(ctx, env \\ []) do
      System.cmd("sh", [ctx.launcher, "--role", "cache", "--token", "cj_test"],
        env:
          [{"PATH", ctx.bin <> ":" <> System.get_env("PATH")}, {"CREW_BOX_ROOT", ctx.root}] ++ env,
        stderr_to_stdout: true
      )
    end

    # The launcher is crew-box (the stub control plane serves an empty one).
    defp crew_box(ctx, args, env \\ []) do
      System.cmd("sh", [ctx.launcher | args],
        env:
          [{"PATH", ctx.bin <> ":" <> System.get_env("PATH")}, {"CREW_BOX_ROOT", ctx.root}] ++ env,
        stderr_to_stdout: true
      )
    end

    test "the cache VM's join token stays off curl's command line, and can come from a file",
         ctx do
      file = Path.join(ctx.state, "token")
      File.write!(file, "cj_test\n")

      {out, status} =
        System.cmd("sh", [ctx.launcher, "--role", "cache", "--token-file", file],
          env: [
            {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
            {"CREW_BOX_ROOT", ctx.root},
            {"STUB_CHIP", "Apple M1 Ultra"}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, out
      log = File.read!(Path.join(ctx.state, "curl.log"))
      assert log =~ ~r/data join_token@\S+/
      refute log =~ "cj_test"
    end

    test "--role cache makes a mac-vz box's cache VM, on any Apple silicon", ctx do
      {out, status} = cache_install(ctx, [{"STUB_CHIP", "Apple M1 Ultra"}])
      assert status == 0, out
      assert out =~ "crew-box: cache ready"
      assert out =~ "crew-box: done: m1ultra's cache VM is up"

      box = Path.join(ctx.root, "Library/Application Support/Crew/hostvm/cachevm")
      conf = File.read!(Path.join(box, "box.conf"))
      assert conf =~ "name=cachevm\n"
      assert conf =~ "role=cache\n"
      assert conf =~ "cpus=2\n"
      assert conf =~ "memory=4\n"
      assert conf =~ ~r/^mac=52:54:00(:[0-9a-f]{2}){3}$/m

      # The management token, for the box's agent, root's alone.
      token = Path.join(box, "mgmt-token")
      assert File.read!(token) == "cm_cache-token-0123456789abcdef0123456789\n"
      assert Bitwise.band(File.stat!(token).mode, 0o777) == 0o600

      curl = File.read!(Path.join(ctx.state, "curl.log"))
      assert curl =~ "get http://crew.test/agent/flatcar/cachevm/ignition"
      refute curl =~ "data arch="

      assert File.exists?(
               Path.join(ctx.root, "Library/LaunchDaemons/com.crew.hostvm.cachevm.plist")
             )

      hostvm = Path.join(ctx.root, "Library/Application Support/Crew/hostvm")
      assert File.read!(Path.join(hostvm, "cachevm.conf")) == "memory_mib=4096\n"
      {_, 0} = crew_box(ctx, ["uninstall", "--yes", "cachevm"])
      refute File.exists?(Path.join(hostvm, "cachevm.conf"))
    end

    test "the cache VM boots without nested virtualization", ctx do
      {_, 0} = cache_install(ctx)
      File.write!(Path.join(ctx.state, "vfkit.log"), "")
      {out, _} = crew_box(ctx, ["run", "cachevm"])
      args = File.read!(Path.join(ctx.state, "vfkit.log"))
      assert args =~ "--restful-uri", out
      refute args =~ "--nested"
    end

    # vmnet's lease for the cache VM, so crew-box can ask it its boot.
    defp lease(ctx) do
      conf =
        File.read!(
          Path.join(ctx.root, "Library/Application Support/Crew/hostvm/cachevm/box.conf")
        )

      [_, mac] = Regex.run(~r/^mac=(.*)$/m, conf)
      short = mac |> String.split(":") |> Enum.map_join(":", &String.replace(&1, ~r/^0(?=.)/, ""))
      File.mkdir_p!(Path.join(ctx.root, "var/db"))

      File.write!(
        Path.join(ctx.root, "var/db/dhcpd_leases"),
        "{\n\tip_address=192.168.64.9\n\thw_address=1,#{short}\n\tlease=0x1\n}\n"
      )
    end

    test "restart --role cache --trigger restarts it once, for the agent's request", ctx do
      {_, 0} = cache_install(ctx)
      lease(ctx)
      trigger = Path.join(ctx.root, "restart-cachevm")
      File.write!(Path.join(ctx.state, "launchctl.log"), "")

      # launchd also runs it when the file goes away: then it does nothing.
      assert {_, 0} = crew_box(ctx, ["restart", "--role", "cache", "--trigger", trigger])
      refute File.read!(Path.join(ctx.state, "launchctl.log")) =~ "bootstrap"

      File.write!(trigger, "c1c1c1c1-1111-4111-8111-111111111111\n")
      assert {out, 0} = crew_box(ctx, ["restart", "--role", "cache", "--trigger", trigger])
      refute File.exists?(trigger)
      log = File.read!(Path.join(ctx.state, "launchctl.log"))
      assert log =~ "bootstrap system", out
      assert log =~ "com.crew.hostvm.cachevm"
    end

    test "a request for a boot the cache VM has left changes nothing", ctx do
      {_, 0} = cache_install(ctx)
      lease(ctx)
      trigger = Path.join(ctx.root, "restart-cachevm")
      File.write!(Path.join(ctx.state, "launchctl.log"), "")

      # Two requests for the same boot: the second finds the new one.
      File.write!(trigger, "c1c1c1c1-1111-4111-8111-111111111111\n")
      env = [{"STUB_BOOT", "c2c2c2c2-2222-4222-8222-222222222222"}]
      assert {out, 0} = crew_box(ctx, ["restart", "--role", "cache", "--trigger", trigger], env)
      assert out =~ "already restarted"
      refute File.exists?(trigger)
      refute File.read!(Path.join(ctx.state, "launchctl.log")) =~ "bootstrap"

      # A cache VM that doesn't answer is restarted, as asked.
      File.write!(trigger, "c1c1c1c1-1111-4111-8111-111111111111\n")

      assert {_, 0} =
               crew_box(ctx, ["restart", "--role", "cache", "--trigger", trigger], [
                 {"STUB_HOST_DOWN", "1"}
               ])

      assert File.read!(Path.join(ctx.state, "launchctl.log")) =~ "bootstrap"
    end

    test "a second request for a boot it acted on waits for nothing, even while the VM boots",
         ctx do
      {_, 0} = cache_install(ctx)
      lease(ctx)
      trigger = Path.join(ctx.root, "restart-cachevm")
      down = [{"STUB_HOST_DOWN", "1"}]

      File.write!(trigger, "c1c1c1c1-1111-4111-8111-111111111111\n")
      assert {_, 0} = crew_box(ctx, ["restart", "--role", "cache", "--trigger", trigger], down)
      File.write!(Path.join(ctx.state, "launchctl.log"), "")

      # The same boot again, the VM not answering yet: nothing.
      File.write!(trigger, "c1c1c1c1-1111-4111-8111-111111111111\n")
      assert {out, 0} = crew_box(ctx, ["restart", "--role", "cache", "--trigger", trigger], down)
      assert out =~ "already restarted"
      refute File.read!(Path.join(ctx.state, "launchctl.log")) =~ "bootstrap"
    end

    test "reimage gives the cache VM a new OS disk and waits for its cache", ctx do
      {_, 0} = cache_install(ctx)
      ign = Path.join(ctx.state, "cachevm-reprovision.ign")
      File.write!(ign, ~s({"ignition":{"version":"3.4.0"}}))
      assert {out, 0} = crew_box(ctx, ["reimage", ign, "cachevm"])
      assert out =~ "crew-box: cache ready"
      assert out =~ "reimaged cachevm"
    end

    test "a token that isn't a mac-vz box's gets no cache VM, and leaves nothing", ctx do
      {out, status} = cache_install(ctx, [{"STUB_IGNITION_CODE", "400"}])
      assert status == 1
      assert out =~ "Crew said 400"
      refute File.exists?(Path.join(ctx.root, "Library/Application Support/Crew"))
    end

    test "updating cachevm leaves a legacy worker and its installed launcher alone", ctx do
      hostvm = Path.join(ctx.root, "Library/Application Support/Crew/hostvm")
      worker = Path.join(hostvm, "old-worker")
      old_launcher = Path.join(hostvm, "bin/crew-box")
      File.mkdir_p!(Path.dirname(old_launcher))
      File.write!(old_launcher, "legacy launcher")
      File.mkdir_p!(worker)
      File.write!(Path.join(worker, "box.conf"), "name=old-worker\nmemory=8\n")
      {_, 0} = cache_install(ctx)
      cache = Path.join(hostvm, "cachevm")
      File.write!(Path.join(cache, "data.img"), "cached layers")
      token = File.read!(Path.join(cache, "mgmt-token"))
      assert {_, 0} = crew_box(ctx, ["--role", "cache", "--memory", "5"])
      assert File.read!(Path.join(cache, "data.img")) == "cached layers"
      assert File.read!(Path.join(cache, "mgmt-token")) == token
      assert File.read!(Path.join(hostvm, "cachevm.conf")) == "memory_mib=5120\n"
      assert File.read!(old_launcher) == "legacy launcher"
      refute File.read!(Path.join(ctx.state, "launchctl.log")) =~ "old-worker"
      assert {_, 1} = crew_box(ctx, ["uninstall", "--yes", "old-worker"])
      assert File.exists?(Path.join(worker, "box.conf"))
    end
  end

  describe "linux-vm.sh" do
    setup ctx do
      {:ok, script} = Launcher.script("linux-vm", @url)

      script =
        String.replace(
          script,
          Flatcar.pins()["FLATCAR_IMAGE_SHA512_AMD64"],
          sha(ctx.image, :sha512)
        )

      launcher = Path.join(ctx.state, "linux-vm.sh")
      File.write!(launcher, script)

      # The machine: KVM with nested virtualization, OVMF, 32 GB.
      for {path, body} <- [
            {"sys/module/kvm_intel/parameters/nested", "Y\n"},
            {"proc/cpuinfo", "vendor_id : GenuineIntel\n"},
            {"proc/meminfo", "MemTotal:       32000000 kB\n"},
            {"proc/cmdline", "root=/dev/sda1\n"},
            {"usr/share/OVMF/OVMF_CODE_4M.fd", "code"},
            {"usr/share/OVMF/OVMF_VARS_4M.fd", "vars"}
          ] do
        File.mkdir_p!(Path.dirname(Path.join(ctx.root, path)))
        File.write!(Path.join(ctx.root, path), body)
      end

      File.mkdir_p!(Path.join(ctx.root, "dev"))
      File.ln_s!("/dev/null", Path.join(ctx.root, "dev/kvm"))
      File.mkdir_p!(Path.join(ctx.root, "etc/systemd/system"))
      File.mkdir_p!(Path.join(ctx.root, "usr/local/sbin"))

      stub_curl(ctx, [{"*/flatcar_production_image.bin.bz2", ctx.image}])
      stub(ctx, "uname", ~s|case "$1" in -m) echo x86_64 ;; *) echo Linux ;; esac\n|)

      stub(ctx, "id", """
      case "$1" in
        -u) echo 0 ;;
        crew-box) [ -e "#{ctx.state}/user" ] ;;
        *) exec /usr/bin/id "$@" ;;
      esac
      """)

      stub(ctx, "useradd", ~s(touch "#{ctx.state}/user"\n))
      stub(ctx, "usermod", "exit 0\n")
      stub(ctx, "userdel", "exit 0\n")
      stub(ctx, "getent", "exit 0\n")
      stub(ctx, "nproc", "echo 8\n")
      stub(ctx, "chown", "exit 0\n")
      stub(ctx, "setpriv", "exit 1\n")
      stub(ctx, "timeout", "shift; exec \"$@\"\n")
      stub(ctx, "qemu-system-x86_64", "exit 0\n")
      stub(ctx, "journalctl", "exit 0\n")
      stub(ctx, "apt-get", ~s(echo "apt-get stub: not expected" >&2; exit 1\n))
      # GNU dd's flags aren't BSD's: the stub just copies.
      stub(ctx, "dd", ~s|for a in "$@"; do case "$a" in of=*) cat > "${a#of=}" ;; esac; done\n|)
      # install -o and -g need root.
      stub(ctx, "install", """
      set --  $(for a in "$@"; do printf '%s\\n' "$a"; done | awk 'skip { skip = 0; next } $0 == "-o" || $0 == "-g" { skip = 1; next } { print }')
      exec /usr/bin/install "$@"
      """)

      # Starting the box boots it, and it enrolls.
      # Or says STUB_BOOT's lines.
      stub(ctx, "systemctl", """
      echo "systemctl $*" >> "#{ctx.state}/systemctl.log"
      case "$1" in
        restart | start) printf '%s\\n' "${STUB_BOOT:-crew-box: enrolled}" >> "$STUB_BOX_DIR/serial.log" ;;
      esac
      exit 0
      """)

      %{launcher: launcher, box: Path.join(ctx.root, "var/lib/crew-box")}
    end

    defp linux_install(ctx, env \\ []) do
      System.cmd(
        "sh",
        [ctx.launcher, "--token", "cj_test", "--cpus", "2", "--memory", "4", "--data", "100"],
        env:
          [
            {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
            {"CREW_BOX_ROOT", ctx.root},
            {"STUB_BOX_DIR", ctx.box}
          ] ++ env,
        stderr_to_stdout: true
      )
    end

    test "a first install makes the box and its unit", ctx do
      {out, status} = linux_install(ctx)
      assert status == 0, out
      assert out =~ "crew-box: done: devbox is on the Boxes page in Crew"

      for f <- ~w(os.img data.img box.conf efi-vars.fd id_ed25519),
          do: assert(File.exists?(Path.join(ctx.box, f)), f)

      assert File.read!(Path.join(ctx.box, "box.conf")) =~ "data=100"
      unit = File.read!(Path.join(ctx.root, "etc/systemd/system/crew-box.service"))
      assert unit =~ "ExecStart=#{ctx.root}/usr/local/sbin/crew-box run"
      assert File.exists?(Path.join(ctx.root, "usr/local/sbin/crew-box"))
      assert File.read!(Path.join(ctx.state, "curl.log")) =~ "data arch=amd64"
      # Spent: the token and the Tailscale key.
      refute File.exists?(Path.join(ctx.box, "config.ign"))
    end

    test "the join token stays off every command line", ctx do
      {out, status} = linux_install(ctx)
      assert status == 0, out
      log = File.read!(Path.join(ctx.state, "curl.log"))
      assert log =~ ~r/data join_token@\S+/
      refute log =~ "cj_test"
      assert File.read!(Path.join(ctx.state, "sent.join_token")) == "cj_test"
    end

    test "--token-file reads the token from a file", ctx do
      file = Path.join(ctx.state, "token")
      File.write!(file, "cj_test\n")

      {out, status} =
        System.cmd("sh", [ctx.launcher, "--token-file", file, "--data", "100"],
          env: [
            {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
            {"CREW_BOX_ROOT", ctx.root},
            {"STUB_BOX_DIR", ctx.box}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, out
      assert out =~ "done: devbox"
      assert File.read!(Path.join(ctx.state, "sent.join_token")) == "cj_test"
    end

    test "without --token it asks for it on the terminal", ctx do
      File.mkdir_p!(Path.join(ctx.root, "dev"))
      File.write!(Path.join(ctx.root, "dev/tty"), "cj_test\n")

      {out, status} =
        System.cmd("sh", [ctx.launcher, "--data", "100"],
          env: [
            {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
            {"CREW_BOX_ROOT", ctx.root},
            {"STUB_BOX_DIR", ctx.box}
          ],
          stderr_to_stdout: true
        )

      assert status == 0, out
      assert out =~ "Join token"
      assert out =~ "done: devbox"
      refute File.read!(Path.join(ctx.state, "curl.log")) =~ "cj_test"
      assert File.read!(Path.join(ctx.state, "sent.join_token")) == "cj_test"
    end

    for shell <- ["sh", "dash"] do
      test "with no token and nowhere to ask for one, #{shell} says how to give it", ctx do
        {out, status} =
          System.cmd(unquote(shell), [ctx.launcher, "--data", "100"],
            env: [
              {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
              {"CREW_BOX_ROOT", ctx.root},
              {"STUB_BOX_DIR", ctx.box}
            ],
            stderr_to_stdout: true
          )

        assert status == 1
        assert out =~ "--token-file"
      end
    end

    test "a bad token fails before anything is downloaded, and leaves nothing", ctx do
      {out, status} = linux_install(ctx, [{"STUB_IGNITION_CODE", "401"}])
      assert status == 1
      assert out =~ "Crew said 401"
      refute File.exists?(ctx.box)
      refute File.exists?(Path.join(ctx.root, "etc/systemd/system/crew-box.service"))
      refute File.exists?(Path.join(ctx.root, "usr/local/sbin/crew-box"))
      refute File.read!(Path.join(ctx.state, "curl.log")) =~ "flatcar_production_image"
    end

    # The installer may be gone (a closed terminal, its 10 minutes up)
    # when the box enrolls: the box's own service deletes the config, with
    # the join token and the Tailscale key, while the box keeps running.
    defp reimage(ctx, boot) do
      {out, 0} = linux_install(ctx)
      assert out =~ "done: devbox"
      ign = Path.join(ctx.state, "reprovision.ign")
      File.write!(ign, ~s({"ignition":{"version":"3.4.0"}}))

      System.cmd("sh", [ctx.launcher, "reimage", ign],
        env: [
          {"PATH", ctx.bin <> ":" <> System.get_env("PATH")},
          {"CREW_BOX_ROOT", ctx.root},
          {"STUB_BOX_DIR", ctx.box},
          {"STUB_BOOT", Enum.join(boot, "\n")}
        ],
        stderr_to_stdout: true
      )
    end

    test "reimage waits for the agent to start", ctx do
      assert {out, 0} = reimage(ctx, ["crew-box: agent started (0.3.0)"])
      assert out =~ "crew-box: agent started (0.3.0)"
      assert out =~ "crew-box: reimaged devbox"
    end

    # sleep, stubbed, takes no time: the follow's 2-second polls are
    # counted, and after `n` of them the box says `line`.
    defp box_says_after(ctx, n, line) do
      stub(ctx, "sleep", """
      n=$(($(cat "#{ctx.state}/sleeps" 2>/dev/null || echo 0) + 1))
      echo "$n" > "#{ctx.state}/sleeps"
      if [ "$n" = #{n} ]; then echo "#{line}" >> "$STUB_BOX_DIR/serial.log"; fi
      """)
    end

    # A reprovision whose boot moves the box to the Ignition's release
    # downloads it first: crew-agent-upgrade may take up to 30 minutes.
    test "reimage waits past 10 minutes for a move, and says it's still waiting", ctx do
      box_says_after(ctx, 400, "crew-box: agent started (0.4.0)")

      assert {out, 0} = reimage(ctx, ["crew-box: moving the agent from 0.3.2 to 0.4.0"])
      assert out =~ "crew-box: agent started (0.4.0)"
      assert out =~ "crew-box: reimaged devbox"
      assert [_] = Regex.scan(~r/crew-box: still waiting for the box after 10 minutes/, out)
    end

    test "a first boot still gives up after 10 minutes", ctx do
      box_says_after(ctx, 0, "")
      assert {out, 1} = linux_install(ctx, [{"STUB_BOOT", "crew-box: joining the tailnet"}])
      assert out =~ "the box didn't finish within 10 minutes"
      refute out =~ "still waiting"
      assert File.read!(Path.join(ctx.state, "sleeps")) == "300\n"
    end

    # The box's line about a move to the Ignition's release that failed
    # comes first, ahead of the release it had starting.
    test "reimage fails on the box's own failure, and shows it", ctx do
      failed =
        "crew-box: the agent couldn't move to 0.4.0 and is still on 0.3.2; " <>
          "the next boot tries again (journalctl -u crew-agent-upgrade)"

      assert {out, 1} = reimage(ctx, [failed, "crew-box: agent started (0.3.2)"])
      assert out =~ failed
      refute out =~ "crew-box: reimaged devbox"

      assert out =~
               "crew-box: devbox's new OS disk booted, but the box says what went wrong above"
    end

    test "the box's service deletes the first-boot config once the box has enrolled", ctx do
      qemu =
        stub(ctx, "qemu-enrolls", """
        for a in "$@"; do case "$a" in *path=*serial.log) log=${a##*path=} ;; esac; done
        sleep 1
        echo "crew-box: enrolled" >> "$log"
        sleep 8
        """)

      File.mkdir_p!(ctx.box)

      File.write!(Path.join(ctx.box, "box.conf"), """
      name=devbox
      cpus=2
      memory=4
      mac=52:54:00:00:00:01
      ssh_port=2222
      qemu=#{qemu}
      firmware=/nonexistent/OVMF_CODE.fd
      aio=threads
      """)

      config = Path.join(ctx.box, "config.ign")
      File.write!(config, ~s({"ignition":{"version":"3.4.0"}}))

      run =
        Task.async(fn ->
          System.cmd("sh", [ctx.launcher, "run"],
            env: [{"CREW_BOX_DIR", ctx.box}],
            stderr_to_stdout: true
          )
        end)

      deadline = System.monotonic_time(:millisecond) + 7_000

      gone =
        Stream.repeatedly(fn -> Process.sleep(200) end)
        |> Enum.find_value(fn _ ->
          cond do
            not File.exists?(config) -> true
            System.monotonic_time(:millisecond) > deadline -> false
            true -> nil
          end
        end)

      assert gone, "config.ign was still there with the box enrolled and running"
      assert {_, 0} = Task.await(run, 15_000)
    end

    test "refuses a host without nested virtualization, and says how to turn it on", ctx do
      File.write!(Path.join(ctx.root, "sys/module/kvm_intel/parameters/nested"), "N\n")
      {out, 1} = linux_install(ctx)
      assert out =~ "options kvm_intel nested=1"
    end
  end
end
