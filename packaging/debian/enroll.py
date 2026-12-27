#!/usr/bin/python3
"""Enroll an existing Debian or Ubuntu host using the installed release bootstrap."""
import argparse
import base64
import contextlib
import fcntl
import getpass
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import re
import secrets
import shlex
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

LIB = Path("/usr/lib/crew-worker")
ETC = Path("/etc/crew-box")
DATA = Path("/srv/crew")
UNITS = Path("/etc/systemd/system")
VM_IDS = range(200001, 216384)


def run(*args):
    subprocess.run(args, check=True)


def output(*args):
    return subprocess.check_output(args, text=True).strip()


def sync_dir(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    except FileNotFoundError:
        return  # nothing in it to make durable
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def write(path, contents, mode=0o600):
    # Durable before it is visible, and the rename durable before anything after it.
    # True when the contents changed.
    path.parent.mkdir(parents=True, exist_ok=True)
    changed = not path.is_file() or path.read_text() != contents
    temp = path.with_suffix(path.suffix + ".new")
    with open(temp, "w") as file:
        file.write(contents)
        file.flush()
        os.fsync(file.fileno())
    temp.chmod(mode)
    temp.replace(path)
    sync_dir(path.parent)
    return changed


def remove(path):
    path.unlink(missing_ok=True)
    sync_dir(path.parent)


def env_file(path, values):
    return write(path, "".join(f"{key}={shlex.quote(value)}\n" for key, value in values.items()))


def require(ok, message):
    if not ok:
        sys.exit(message)


def check_identities():
    for database in ("passwd", "group"):
        for line in output("getent", database).splitlines():
            fields = line.split(":")
            ids = fields[2:4] if database == "passwd" else fields[2:3]
            require(all(int(value) not in VM_IDS for value in ids),
                    f"{database} entry {fields[0]} uses a Crew VM identity")
    for file in ("/etc/subuid", "/etc/subgid"):
        path = Path(file)
        for line in path.read_text().splitlines() if path.exists() else []:
            if not line.strip() or line.startswith("#"):
                continue
            _, first, count = line.rsplit(":", 2)
            require(int(first) >= VM_IDS.stop or int(first) + int(count) <= VM_IDS.start,
                    f"Crew's VM identity range overlaps {file}")


def check_listeners():
    # IP_FREEBIND lets Linux test the exact service address before crew0 exists.
    for kind, address, ports in (
        (socket.SOCK_STREAM, "10.199.0.1", (53, 80, 443, 7777)),
        (socket.SOCK_DGRAM, "10.199.0.1", (53,)),
        (socket.SOCK_STREAM, "127.0.0.1", (7780,)),
    ):
        for port in ports:
            with socket.socket(socket.AF_INET, kind) as sock:
                sock.setsockopt(socket.IPPROTO_IP, getattr(socket, "IP_FREEBIND", 15), 1)
                if kind == socket.SOCK_STREAM:
                    # A stopped listener can leave recently closed connections in TIME_WAIT.
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                try:
                    sock.bind((address, port))
                    if kind == socket.SOCK_STREAM:
                        sock.listen(1)
                except OSError as err:
                    sys.exit(f"Crew cannot bind {address}:{port}: {err.strerror}")


def check_firewall():
    # Every table's base chain has to pass a packet: an accept in Crew's own can't undo another's drop.
    # Docker drops forwarded traffic if it was the one to turn forwarding on, and ufw drops input.
    ruleset = json.loads(output("nft", "-j", "list", "ruleset"))["nftables"]
    rules = {}
    for rule in (item["rule"] for item in ruleset if "rule" in item):
        rules.setdefault((rule["family"], rule["table"], rule["chain"]), []).append(rule["expr"])

    def names_crew(family, table, name, seen):
        if name in seen:
            return False
        seen.add(name)
        exprs = [expr for rule in rules.get((family, table, name), []) for expr in rule]
        targets = [expr[verdict]["target"] for expr in exprs for verdict in ("jump", "goto") if verdict in expr]
        return ("crewt" in json.dumps(exprs) or "10.200.0.0" in json.dumps(exprs)
                or any(names_crew(family, table, target, seen) for target in targets))

    for chain in (item["chain"] for item in ruleset if "chain" in item):
        family, table, name = chain["family"], chain["table"], chain["name"]
        traffic = {"forward": "forwarded", "input": "incoming"}.get(chain.get("hook"))
        if traffic and chain.get("policy") == "drop" and family in ("ip", "inet") and table != "crew":
            require(names_crew(family, table, name, set()),
                    f"The host's firewall drops {traffic} traffic by default ({family} {table} {name}), so job "
                    "VMs would have no network. Accept it there for the crewt* interfaces, then rerun.")


def check_host(fresh):
    require(platform.machine() == "x86_64" and Path("/dev/kvm").is_char_device()
            and Path("/dev/net/tun").is_char_device(), "An x86-64 KVM host with TUN is required")
    require(os.path.ismount(DATA), "Mount a dedicated XFS filesystem at /srv/crew before enrollment")
    mount = output("findmnt", "-n", "-M", str(DATA), "-o", "FSTYPE,OPTIONS").split()
    require(mount[0] == "xfs" and {"prjquota", "pquota"} & set(mount[1].split(",")),
            "/srv/crew must be a dedicated XFS mount with project quotas")
    require("reflink=1" in output("xfs_info", str(DATA)), "Enable reflinks on Crew's volume")
    require(output("findmnt", "-n", "-M", str(DATA), "-o", "FSROOT") == "/",
            "/srv/crew must be the root of its own filesystem")
    require(not DATA.is_symlink() and DATA.stat().st_uid == 0 and not DATA.stat().st_mode & 0o022,
            "/srv/crew must be root-owned and writable only by root")
    controllers = Path("/sys/fs/cgroup/cgroup.controllers")
    require(controllers.is_file() and {"cpu", "memory"} <= set(controllers.read_text().split()),
            "Crew needs cgroup v2 with the CPU and memory controllers")
    require(Path("/run/systemd/system").is_dir(), "Systemd must be running on this host")
    lsm = Path("/sys/kernel/security/lsm")
    require(lsm.is_file() and "landlock" in lsm.read_text().strip().split(","),
            "Enable Landlock on the worker kernel for VM filesystem isolation")
    require(Path("/proc/sys/net/ipv4/ip_forward").read_text().strip() == "1",
            "Enable IPv4 forwarding in the host's network configuration before enrollment")
    check_firewall()
    check_identities()
    if fresh:
        require(not any(DATA.iterdir()), "/srv/crew already holds data from another install")
        require(not ETC.exists(), "/etc/crew-box already exists; inspect the existing installation")
        ranges = [ipaddress.ip_network(net) for net in ("10.199.0.1/32", "10.200.0.0/16")]
        for route in json.loads(output("ip", "-j", "-4", "route", "show", "table", "all")):
            dst = route.get("dst", "default")
            if dst != "default" and any(ipaddress.ip_network(dst, strict=False).overlaps(n) for n in ranges):
                sys.exit(f"Crew addresses overlap the host route {dst}")
        links = json.loads(output("ip", "-j", "link"))
        require(not any(i["ifname"] == "crew0" or i["ifname"].startswith("crewt") for i in links),
                "A Crew network interface already exists")
        tables = json.loads(output("nft", "-j", "list", "tables"))["nftables"]
        require(not any(t.get("table", {}).get("name") == "crew" and
                        t["table"]["family"] == "inet" for t in tables),
                "The host already owns the inet crew firewall table")
        mangle = output("iptables-nft-save", "-t", "mangle")
        require(not any(line.startswith(":CREW-CONNLIMIT ") for line in mangle.splitlines()),
                "The host already owns the CREW-CONNLIMIT firewall chain")
        # Even an unconfigured slice has LoadState=loaded. Check unit files,
        # drop-ins and activity, resolving the socket template as an instance.
        for unit in ("crew-jobs.slice", "crew-vmctl.socket", "crew-vmctl@preflight.service",
                     "crew-net.service", "crew-net-site4.service", "crew-net-site4.timer"):
            state = output("systemctl", "show", "-p", "ActiveState,FragmentPath,DropInPaths", unit)
            require(set(state.splitlines()) == {"ActiveState=inactive", "FragmentPath=", "DropInPaths="},
                    f"The host already has a {unit} unit")
        check_listeners()
        for name in ("_crewagent", "crewcache", "crewvm"):
            require(subprocess.run(["getent", "group", name], stdout=subprocess.DEVNULL).returncode == 2,
                    f"The group {name} already exists")
            require(subprocess.run(["getent", "passwd", name], stdout=subprocess.DEVNULL).returncode == 2,
                    f"The account {name} already exists")


def live_units(pattern):
    units = output("systemctl", "list-units", "--all", "--plain", "--no-legend", "--no-pager",
                   "--type=service", pattern)
    return [f[0] for f in map(str.split, units.splitlines())
            if len(f) > 2 and f[2] in ("active", "activating", "deactivating", "reloading")]


def agent_masked():
    # is-enabled prints masked or masked-runtime, and exits non-zero for both (systemctl(1)).
    state = subprocess.run(["systemctl", "is-enabled", "crew-agent.service"], capture_output=True, text=True)
    return state.stdout.strip().startswith("masked")


def require_idle():
    # Job VMs are crew-vmctl's transient crew-vm-<id>.service units; a new identity would orphan them.
    live = live_units("crew-vm-*")
    require(not live, f"Job VMs are still running: {' '.join(live)}. Rerun once they finish.")


def vmctl_busy():
    # Jobs first: a queued start becomes a live unit, and a live unit never goes back to a job.
    jobs = output("systemctl", "list-jobs", "--no-legend", "--no-pager", "crew-vmctl@*")
    queued = [f[1] for f in map(str.split, jobs.splitlines()) if len(f) > 1 and f[1].startswith("crew-vmctl@")]
    return queued + live_units("crew-vmctl@*")


def wait_for_vmctl():
    # crew-vmctl.socket (Accept=yes) runs a crew-vmctl@<n>-<pid>-<uid> per agent connection. One
    # may still be starting a VM for the stopped agent: crew-vm-<id> appears only at its systemd-run.
    for _ in range(30):
        if not vmctl_busy():
            return
        time.sleep(1)
    sys.exit("crew-vmctl is still handling the stopped agent's requests. Rerun in a few minutes.")


def agent_refusal(since):
    # The agent logs why it couldn't enroll (CrewAgent.Identity); the reason never holds the token.
    try:
        log = output("journalctl", "-u", "crew-agent.service", "--no-pager", "-o", "cat", "--since", f"@{since}")
    except (OSError, subprocess.CalledProcessError):
        return ""
    reasons = [line[line.find("enrollment refused"):] for line in log.splitlines() if "enrollment refused" in line]
    return reasons[-1] if reasons else ""


def write_slice(settings):
    write(UNITS / "crew-jobs.slice", "[Unit]\nDescription=Crew job VMs\n[Slice]\n"
          f"CPUQuota={100 * settings['cpus']}%\nMemoryMax={settings['memory_mib']}M\nMemorySwapMax=0\n",
          0o644)
    run("systemctl", "daemon-reload")


def enroll(args):
    started = int(time.time())
    url = args.url.rstrip("/")
    require(re.fullmatch(r"https://[A-Za-z0-9.-]+(:[0-9]+)?", url), "Use the control plane's HTTPS origin")
    require(re.fullmatch(r"[a-z0-9][a-z0-9-]{0,38}[a-z0-9]|[a-z0-9]", args.name), "Invalid box name")
    marker = ETC / "native-worker"
    fresh = not marker.exists()
    reenroll = args.reenroll is not None
    require(not (fresh and reenroll), "This host has no Crew installation to re-enroll")
    # A replacement that hasn't finished. Its agent stays masked until it does, and that mask
    # is the only one this command lifts: any other is an administrator's.
    pending_file = ETC / "reenroll-pending"
    pending = json.loads(pending_file.read_text()) if pending_file.exists() else None
    held = agent_masked()
    require(pending or not held, "crew-agent is masked; unmask it first "
            "(systemctl unmask crew-agent.service, with --runtime for a runtime mask)")
    if pending and not reenroll:
        target = pending["settings"]
        sys.exit(f"Re-enrolling this host as {target['name']} hasn't finished. Finish it with: "
                 f"crew-worker-enroll --reenroll {pending['from']} {target['url']} {target['name']} "
                 f"--cpus {target['cpus']} --memory-mib {target['memory_mib']}")
    old = {"cpus": 2, "memory_mib": 8192} if fresh else json.loads(marker.read_text())
    # Budget flags left out keep the installation's budget, or the one an unfinished
    # re-enrollment was given; a fresh one starts from the defaults.
    base = pending["settings"] if pending else old
    cpus = base["cpus"] if args.cpus is None else args.cpus
    memory_mib = base["memory_mib"] if args.memory_mib is None else args.memory_mib
    require(cpus > 0 and memory_mib >= 4096, "Reserve at least 1 CPU and 4096 MiB for Crew")
    settings = {"url": url, "name": args.name, "cpus": cpus, "memory_mib": memory_mib}
    check_host(fresh)
    identity = DATA / "agent/identity.json"
    if reenroll:
        require(old["url"] == url, f"Re-enrollment keeps this host's control plane, {old['url']}")
        # The marker names the new box already when this reruns a re-enrollment that got that far.
        require(old["name"] in (args.reenroll, args.name),
                f"This host is enrolled as {old['name']}, not {args.reenroll}")
        # The control plane never issues a second token for a box's name.
        require(old["name"] != args.name or old == settings or not identity.exists(),
                f"This host is already enrolled as {args.name}. Re-enroll under the new box's name.")
        require_idle()
    elif not fresh:
        require(old == settings, "This host already has different Crew settings. To enroll it as "
                f"a new box, add one in Crew and rerun with --reenroll {old['name']}.")
    version = (LIB / "version").read_text().strip()
    key = next(line for line in (LIB / "release-key.pub").read_text().splitlines() if not line.startswith("#") and line)
    keep = identity.exists() and not reenroll
    token = "" if keep else getpass.getpass("Crew join token: ")
    require(not token or re.fullmatch(r"cj_[A-Za-z0-9_-]{43}", token), "Invalid join token")
    require(token or keep, "Enrollment needs a token")
    release = dict(CREW_VERSION=version, CREW_TARGET="linux-amd64", CREW_RELEASE_PUBLIC_KEY=key,
                   CREW_AGENT_SOCKET_URL=f"wss://{urlsplit(url).netloc}/agent/websocket")
    if not (DATA / "agent/current").exists():
        for component in ("agent", "cache"):
            asset = f"crew-{component}-{version}-linux-amd64.tar.gz"
            endpoint = f"{url}/agent/releases/{version}/linux-amd64/{asset}"
            prefix = "CREW_" + component.upper()
            release[prefix + "_URL"] = endpoint
            for suffix, field in ((".sha256", "_SHA256"), (".sig", "_SIG")):
                release[prefix + field] = output("curl", "-fsS", "--max-time", "30", endpoint + suffix).split()[0]

    replace = reenroll and (old != settings or pending is not None)
    if replace:
        # Everything is checked. Stop the old agent so it starts no VM, then drop its identity
        # before the marker names the new box: a marker never sits beside another box's identity.
        # Masked, nothing (crew-agent-rollback's timer, root-units.sh) can start it until all it
        # reads is on disk. The state file, durable first, makes that mask this command's.
        write(pending_file, json.dumps({"from": old["name"], "settings": settings}))
        try:
            run("systemctl", "mask", "--runtime", "crew-agent.service")
            run("systemctl", "stop", "crew-agent.service")
            wait_for_vmctl()
            require_idle()
            # With the agent stopped, whether it has enrolled can't change any more. An
            # identity for this same name appeared while this ran: that box is enrolled.
            require(old["name"] != args.name or old == settings or not identity.exists(),
                    f"{args.name} finished enrolling while this ran, so this host is already enrolled as "
                    f"{args.name}. Rerun without --reenroll to finish its install, or re-enroll under a new name.")
        except BaseException:
            # Back as it was: the agent this run stopped, or the unfinished replacement it found.
            with contextlib.suppress(Exception):  # best effort: report the first failure
                if not held:
                    run("systemctl", "unmask", "--runtime", "crew-agent.service")
                if pending:
                    write(pending_file, json.dumps(pending))
                else:
                    remove(pending_file)
                if not held:
                    run("systemctl", "start", "crew-agent.service")
            raise
        if old != settings:  # otherwise the marker names this box already, and so does any identity
            remove(identity)  # on /srv/crew, which the marker's rename doesn't flush
        # An unfinished enrollment's token would make the host the old box under the new marker.
        remove(ETC / "join.env")
    if fresh:
        # Publish the marker and its directory together so a retry sees a complete record.
        with tempfile.TemporaryDirectory(dir=ETC.parent, prefix=".crew-enroll-") as tmp:
            write(Path(tmp) / marker.name, json.dumps(settings))
            Path(tmp).rename(ETC)
    for name in ("_crewagent", "crewcache", "crewvm"):
        if subprocess.run(["getent", "group", name], stdout=subprocess.DEVNULL).returncode:
            run("groupadd", "--system", name)
    for name in ("_crewagent", "crewcache"):
        if subprocess.run(["getent", "passwd", name], stdout=subprocess.DEVNULL).returncode:
            run("useradd", "--system", "--no-create-home", "--gid", name, "--shell", "/usr/sbin/nologin", name)
    for script in LIB.glob("*.sh"):
        (ETC / script.name).unlink(missing_ok=True)
        (ETC / script.name).symlink_to(script)
    raw_key = base64.b64decode(key, validate=True)
    public_der = bytes.fromhex("302a300506032b6570032100") + raw_key
    pem = base64.encodebytes(public_der).decode()
    write(ETC / "release-key.pem", f"-----BEGIN PUBLIC KEY-----\n{pem}-----END PUBLIC KEY-----\n")
    release["CREW_RELEASE_KEY_FINGERPRINT"] = "SHA256:" + base64.b64encode(hashlib.sha256(raw_key).digest()).decode().rstrip("=")
    # All a starting agent reads, then join.env last: no agent starts with a new token beside
    # stale settings.
    changed = [env_file(ETC / "box.env", {"CREW_BOX_NAME": args.name, "CREW_BOX_TYPE": "linux-native"})]
    if not (DATA / "agent/current").exists():
        env_file(ETC / "release.env", release)
    changed.append(env_file(ETC / "budget.env", {"CREW_WORKER_VCPUS": str(cpus),
                                                 "CREW_WORKER_MEMORY_MIB": str(memory_mib)}))
    # systemd reads this as root for both services. Keep the credential on retries.
    if not (ETC / "cache-auth.env").exists():
        changed.append(env_file(ETC / "cache-auth.env", {"CREW_CACHE_MGMT_TOKEN": secrets.token_urlsafe(32)}))
    write_slice(settings)
    if replace:
        # daemon-reload leaves a live slice's limits as they were. It holds no VM and no agent
        # can start one, so restart it, before the marker records the budget. An unfinished
        # replacement may have restarted it with a budget the marker never recorded.
        if pending is not None or (old["cpus"], old["memory_mib"]) != (cpus, memory_mib):
            run("systemctl", "restart", "crew-jobs.slice")
        write(marker, json.dumps(settings))
    if token and not identity.exists():
        env_file(ETC / "join.env", {"CREW_JOIN_TOKEN": token})
    if replace:
        # Released with all it reads in place, then no longer an unfinished replacement.
        run("systemctl", "unmask", "--runtime", "crew-agent.service")
        remove(pending_file)
    elif not fresh and (any(changed) or (token and not identity.exists())):
        # A running agent read what this run rewrote before it did. Restarted before anything
        # below starts it, so it starts once.
        run("systemctl", "try-restart", "crew-agent.service")
    run("systemctl", "enable", "--now", "crew-quota.service")
    run("/bin/sh", ETC / "agent-install.sh")
    run("systemctl", "enable", "--now", "crew-root-units.service")
    run("systemctl", "enable", "--now", "crew-root-install.path", "crew-agent.service", "crew-cache.service")
    for _ in range(90):
        if identity.is_file():
            (ETC / "join.env").unlink(missing_ok=True)
            print(f"{args.name} enrolled")
            return
        time.sleep(2)
    reason = agent_refusal(started)
    sys.exit(f"Agent has not enrolled: {reason}. Rerun with a valid token for {args.name}." if reason else
             "Agent has not enrolled. Inspect journalctl -u crew-agent and rerun with a valid token.")


def arguments(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("url", metavar="URL", help="the control plane's HTTPS origin")
    parser.add_argument("name", metavar="NAME", help="the box's name, as added in Crew")
    parser.add_argument("--cpus", type=int,
                        help="CPUs for job VMs (default: this host's current budget, or 2)")
    parser.add_argument("--memory-mib", type=int,
                        help="memory for job VMs (default: this host's current budget, or 8192)")
    parser.add_argument("--reenroll", metavar="OLD_NAME",
                        help="replace OLD_NAME, the box this host is enrolled as, with the new box "
                        "NAME, using NAME's join token")
    return parser.parse_args(argv)


if __name__ == "__main__":
    args = arguments()
    require(os.geteuid() == 0, "Run crew-worker-enroll as root")
    os.umask(0o077)
    with open("/run/crew-worker-enroll.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        enroll(args)
