"""crew-worker-enroll's decisions on a fake host: no root, network or systemd.

Run with: python3 -B -m unittest discover -s packaging/debian/test
"""
import base64
import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True  # no __pycache__ beside the packaged script
REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / "packaging/debian"))
import enroll  # noqa: E402

URL = "https://crew.example.org"
TOKEN = "cj_" + "a" * 43
NEW_TOKEN = "cj_" + "b" * 43
VM = "crew-vm-0195f3a2-7c4e-7b1a-9f00-0123456789ab.service"
VMCTL = "crew-vmctl@3-4242-999.service"  # Accept=yes: <connection>-<peer pid>-<peer uid>
LIST = ("systemctl", "list-units", "--all", "--plain", "--no-legend", "--no-pager", "--type=service")
JOBS = ("systemctl", "list-jobs", "--no-legend", "--no-pager", "crew-vmctl@*")
JOURNAL = ("journalctl", "-u", "crew-agent.service", "--no-pager", "-o", "cat", "--since")
REFUSED = "12:00:01.000 [error] enrollment refused (HTTP 409): this join token is for another box"
STOP = ("systemctl", "stop", "crew-agent.service")
START = ("systemctl", "start", "crew-agent.service")
RESTART = ("systemctl", "restart", "crew-agent.service")
RESTART_SLICE = ("systemctl", "restart", "crew-jobs.slice")
TRY_RESTART = ("systemctl", "try-restart", "crew-agent.service")
MASK = ("systemctl", "mask", "--runtime", "crew-agent.service")
UNMASK = ("systemctl", "unmask", "--runtime", "crew-agent.service")
IS_ENABLED = ("systemctl", "is-enabled", "crew-agent.service")
AGENT_STARTS = ("systemctl", "enable", "--now", "crew-root-install.path", "crew-agent.service", "crew-cache.service")


class PowerLoss(BaseException):
    """The machine went down: nothing after it runs, not even an except: block's calls."""
REPLACE_BUILD01 = ("--reenroll", "build01")


def live(answer):
    return [line for line in answer if line.split()[2] in ("active", "activating", "deactivating")]


class FakeHost(unittest.TestCase):
    """enroll.py's paths in a temp dir, and fakes for systemd, curl and the agent."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        lib, etc, data, units = root / "lib", root / "etc/crew-box", root / "srv/crew", root / "units"
        lib.mkdir()
        etc.parent.mkdir()
        (data / "agent").mkdir(parents=True)
        (lib / "version").write_text("1.2.3\n")
        (lib / "release-key.pub").write_text("# test key\n" + base64.b64encode(bytes(32)).decode() + "\n")
        for script in ("lib.sh", "agent-install.sh"):
            (lib / script).write_text("")
        self.etc, self.data, self.units = etc, data, units
        self.identity = data / "agent/identity.json"
        self.calls = []
        # Each systemctl list-units answer in turn; the last one repeats. An exception is raised.
        self.vms = [[]]
        self.vmctl = [[]]
        self.jobs = [[]]
        self.journal = []
        self.started_at = int(time.time())
        self.agent_running = False
        self.agent_enrolls = True
        self.start_fails = False
        self.masked = False  # systemctl mask --runtime: nothing can start the agent
        # crew-agent-rollback's transient timer (systemd-run --on-active=60s systemctl start
        # crew-agent.service), firing just before enroll.py writes the named env file.
        self.timer_before = None
        self.timer_refused = 0
        self.unmasked_with = []  # join.env's token, if any, each time the agent was unmasked
        self.stop_fails = False
        self.at_token_prompt = None  # runs while the operator types the token
        self.enrolling = None  # the token a started agent is enrolling with
        self.agent_env = None  # what the running agent read when it started
        self.spent = set()  # tokens the control plane has taken
        self.on_disk_at_join = None  # what the agent would read, when join.env was written
        self.dead = False
        # systemd 257 as measured: daemon-reload loads the slice unit, but a live slice keeps
        # its cgroup limits until it is stopped and started.
        self.slice_loaded = self.slice_live = None
        self.stopped_with = []
        self.written = []
        self.synced = []
        self.token = mock.Mock(return_value=TOKEN)
        self.check_host = mock.Mock()
        self.real_env_file, self.real_sync_dir = enroll.env_file, enroll.sync_dir
        for name, value in (("LIB", lib), ("ETC", etc), ("DATA", data), ("UNITS", units),
                            ("run", self.fake_run), ("output", self.fake_output),
                            ("check_host", self.check_host), ("env_file", self.env_file),
                            ("sync_dir", self.sync_dir)):
            self.patch(mock.patch.object(enroll, name, value))
        self.patch(mock.patch.object(enroll.getpass, "getpass", self.prompt))
        self.patch(mock.patch.object(enroll.time, "sleep", self.agent_enrolled))
        self.patch(mock.patch.object(enroll.subprocess, "run", self.fake_subprocess_run))

    def patch(self, patcher):
        patcher.start()
        self.addCleanup(patcher.stop)

    def alive(self):
        if self.dead:
            raise PowerLoss

    def fake_subprocess_run(self, args, **_kwargs):
        self.alive()
        if tuple(args) == IS_ENABLED:
            # Exits non-zero when masked; the state is what it prints (systemctl(1), is-enabled).
            self.calls.append(IS_ENABLED)
            return subprocess.CompletedProcess(args, 1 if self.masked else 0,
                                               stdout="masked-runtime\n" if self.masked else "enabled\n")
        return subprocess.CompletedProcess(args, 0)  # getent: the service users and groups are there

    def prompt(self, text):
        self.alive()
        if self.at_token_prompt:
            self.at_token_prompt()
        return self.token(text)

    def env_file(self, path, values):
        self.alive()
        if path.name == self.timer_before:
            self.timer_fires()
        if path.name == "join.env":
            self.on_disk_at_join = self.on_disk()
        self.written.append(path.name)
        return self.real_env_file(path, values)

    def on_disk(self):
        """What a starting agent would read, and the settings around it."""
        read = lambda name: (self.etc / name).read_text() if (self.etc / name).exists() else None  # noqa: E731
        return {"marker": read("native-worker") and self.marker(), "box": read("box.env"),
                "budget": read("budget.env"), "cache_auth": read("cache-auth.env") is not None,
                "slice": self.slice_live, "join": read("join.env")}

    def timer_fires(self):
        if self.masked:
            self.timer_refused += 1
        elif not self.agent_running:
            self.agent_running = True
            self.agent_started()

    def sync_dir(self, path):
        self.alive()
        marker = self.etc / "native-worker"
        self.synced.append((path, self.identity.exists(), marker.exists() and self.marker()["name"],
                            (self.etc / "join.env").exists()))
        self.real_sync_dir(path)

    def fake_run(self, *args):
        self.alive()
        args = tuple(str(arg) for arg in args)
        self.calls.append(args)
        if args == TRY_RESTART:
            args = RESTART if self.agent_running else ()
        starts = args in (RESTART, START) or (args[:3] == ("systemctl", "enable", "--now") and
                                              "crew-agent.service" in args)
        if args[:2] == ("/bin/sh", str(self.etc / "agent-install.sh")):
            (self.data / "agent/current").mkdir(exist_ok=True)
        elif args == ("systemctl", "enable", "--now", "crew-quota.service"):
            (self.data / "agent").mkdir(exist_ok=True)  # quota.sh lays out the data disk
        elif args in (MASK, UNMASK):
            self.masked = args == MASK
            if args == UNMASK:
                join = self.etc / "join.env"
                self.unmasked_with.append(join.read_text().strip().split("=", 1)[1] if join.exists() else None)
        elif args == STOP and self.stop_fails:
            raise subprocess.CalledProcessError(1, args)
        elif args == STOP:
            self.stopped_with.append(self.agent_id())
            self.agent_running, self.enrolling = False, None
        elif starts and (self.masked or (args == START and self.start_fails)):
            raise subprocess.CalledProcessError(1, args)  # "Unit crew-agent.service is masked."
        elif starts and (args == RESTART or not self.agent_running):
            self.agent_running = True
            self.agent_started()
        elif args == ("systemctl", "daemon-reload"):
            self.slice_loaded = (self.units / "crew-jobs.slice").read_text()
        elif args == RESTART_SLICE:
            # Stopping the slice stops every VM in it: only safe with none, and no agent to start one.
            self.assertFalse(self.agent_running)
            self.assertEqual(live(self.vms[0]), [])
            self.slice_live = self.slice_loaded

    def agent_started(self):
        """Without an identity the agent enrolls with join.env's token (CrewAgent.Connection)."""
        join = self.etc / "join.env"
        self.enrolling = None
        token = join.read_text().strip().split("=", 1)[1] if join.exists() else None
        budget = self.etc / "budget.env"
        self.agent_env = {"budget": budget.read_text() if budget.exists() else None, "token": token}
        if self.agent_enrolls and token and not self.identity.exists():
            self.enrolling = token

    def agent_enrolled(self, _seconds):
        """Enrollment takes a while: it lands while crew-worker-enroll waits. A token enrolls once."""
        if self.enrolling and self.agent_running:
            if self.enrolling not in self.spent:
                self.spent.add(self.enrolling)
                self.identity.write_text(json.dumps({"agent_id": "agent-" + self.enrolling[3:8]}))
            self.enrolling = None

    def boot(self):
        """Power comes back: the enabled agent starts with whatever join.env holds."""
        self.masked = False  # a runtime mask lives in /run
        self.agent_running = True
        self.agent_started()
        self.agent_enrolled(0)

    def fake_output(self, *args):
        self.alive()
        args = tuple(str(arg) for arg in args)
        self.calls.append(args)
        queues = {LIST + ("crew-vm-*",): self.vms, LIST + ("crew-vmctl@*",): self.vmctl, JOBS: self.jobs}
        if args in queues:
            answers = queues[args]
            answer = answers.pop(0) if len(answers) > 1 else answers[0]
            if isinstance(answer, Exception):
                raise answer
            return "\n".join(answer)
        if args[:-1] == JOURNAL:
            # Only this run's lines: nothing the agent logged before crew-worker-enroll started.
            self.assertTrue(args[-1].startswith("@"))
            self.assertTrue(self.started_at - 1 <= int(args[-1][1:]) <= time.time())
            if isinstance(self.journal, Exception):
                raise self.journal
            return "\n".join(self.journal)
        if args[0] == "curl":
            return "c2lnbmF0dXJl  file"
        raise AssertionError(f"unexpected command {args}")

    def queries(self):
        return [call[-1] if call[1] == "list-units" else "jobs"
                for call in self.calls if call[:2] in (LIST[:2], JOBS[:2])]

    def enroll(self, *argv, token=TOKEN, url=URL):
        self.token.return_value = token
        self.calls.clear()
        self.written.clear()
        self.synced.clear()
        self.unmasked_with.clear()
        with contextlib.redirect_stdout(io.StringIO()) as out:
            enroll.enroll(enroll.arguments([url, *argv]))
        return out.getvalue()

    def refused(self, *argv, token=NEW_TOKEN, url=URL):
        with self.assertRaises(SystemExit) as refusal:
            self.enroll(*argv, token=token, url=url)
        return str(refusal.exception.code)

    def install(self, name="build01", *budget):
        self.assertEqual(self.enroll(name, *budget), f"{name} enrolled\n")
        self.assertEqual(self.agent_id(), "agent-aaaaa")
        self.assertFalse(self.ran(*RESTART_SLICE))
        self.slice_live = self.slice_loaded  # jobs have run: the slice is live with this budget

    def assert_slice_enforces(self, cpus, memory_mib):
        limits = f"CPUQuota={100 * cpus}%\nMemoryMax={memory_mib}M\n"
        self.assertIn(limits, (self.units / "crew-jobs.slice").read_text())
        self.assertIn(limits, self.slice_live)

    def agent_id(self):
        return json.loads(self.identity.read_text())["agent_id"] if self.identity.exists() else None

    def marker(self):
        return json.loads((self.etc / "native-worker").read_text())

    def env(self, name):
        return (self.etc / name).read_text()

    def mode(self, name):
        return (self.etc / name).stat().st_mode & 0o777

    def ran(self, *args):
        return tuple(args) in self.calls

    @property
    def pending(self):
        return self.etc / "reenroll-pending"

    def state(self):
        """Everything a refused command must leave as it was."""
        return dict(self.on_disk(), identity=self.agent_id(), pending=self.pending.exists(),
                    masked=self.masked, running=self.agent_running)

    def lose_power_at(self, target, when, *argv, token=NEW_TOKEN, name="build02"):
        """Runs --reenroll build01 … until when(*args) holds for a call to enroll.<target>."""
        real = getattr(enroll, target)

        def cut(*args):
            self.alive()
            if when(*args):
                self.dead = True
                raise PowerLoss
            return real(*args)
        with mock.patch.object(enroll, target, cut), self.assertRaises(PowerLoss):
            self.enroll(name, *REPLACE_BUILD01, *argv, token=token)
        self.dead = False

    def assert_untouched(self):
        self.assertEqual(self.agent_id(), "agent-aaaaa")
        self.assertEqual(self.marker()["name"], "build01")
        self.assertIn("CREW_BOX_NAME=build01\n", self.env("box.env"))
        self.assertFalse((self.etc / "join.env").exists())
        self.assertFalse(self.ran(*STOP))


class HostFirewall(unittest.TestCase):
    """What check_firewall makes of `nft -j list ruleset`. An accept in Crew's own table can't undo another's drop."""

    def check(self, *items):
        with mock.patch.object(enroll, "output", return_value=json.dumps({"nftables": list(items)})):
            enroll.check_firewall()

    def chain(self, name, hook=None, policy=None, table="filter", family="ip"):
        base = {"type": "filter", "hook": hook, "prio": 0, "policy": policy} if hook else {}
        return {"chain": {"family": family, "table": table, "name": name, **base}}

    def rule(self, chain, *expr, table="filter", family="ip"):
        return {"rule": {"family": family, "table": table, "chain": chain, "expr": list(expr)}}

    def iface(self, name, key="iifname"):
        return {"match": {"op": "==", "left": {"meta": {"key": key}}, "right": name}}

    def test_accepting_policies_pass(self):
        self.check(self.chain("FORWARD", "forward", "accept"), self.chain("INPUT", "input", "accept"))

    def test_a_forward_policy_of_drop_is_refused(self):
        with self.assertRaisesRegex(SystemExit, "forwarded traffic.*ip filter FORWARD"):
            self.check(self.chain("FORWARD", "forward", "drop"))

    def test_an_input_policy_of_drop_is_refused(self):
        with self.assertRaisesRegex(SystemExit, "incoming traffic.*inet filter input"):
            self.check(self.chain("input", "input", "drop", family="inet"))

    def test_rules_for_other_interfaces_do_not_count(self):
        with self.assertRaises(SystemExit):
            self.check(self.chain("FORWARD", "forward", "drop"),
                       self.rule("FORWARD", self.iface("fm-*"), {"accept": None}))

    def test_an_accept_for_crews_interfaces_in_a_chain_it_jumps_to_passes(self):
        self.check(self.chain("FORWARD", "forward", "drop"), self.chain("DOCKER-USER"),
                   self.rule("FORWARD", {"jump": {"target": "DOCKER-USER"}}),
                   self.rule("DOCKER-USER", self.iface("crewt*"), {"accept": None}))

    def test_a_forward_accept_does_not_cover_input(self):
        with self.assertRaisesRegex(SystemExit, "incoming traffic"):
            self.check(self.chain("FORWARD", "forward", "drop"), self.chain("INPUT", "input", "drop"),
                       self.rule("FORWARD", self.iface("crewt*"), {"accept": None}))

    def test_chains_that_jump_to_each_other_end(self):
        with self.assertRaises(SystemExit):
            self.check(self.chain("FORWARD", "forward", "drop"), self.chain("a"), self.chain("b"),
                       self.rule("FORWARD", {"jump": {"target": "a"}}), self.rule("a", {"goto": {"target": "b"}}),
                       self.rule("b", {"jump": {"target": "a"}}))

    def test_crews_own_table_and_ipv6_are_ignored(self):
        self.check(self.chain("forward", "forward", "drop", table="crew", family="inet"),
                   self.chain("FORWARD", "forward", "drop", family="ip6"))


class WithoutReenroll(FakeHost):
    def test_a_fresh_enrollment_without_budget_flags_takes_the_defaults(self):
        self.install()
        self.assertEqual(self.marker(), {"url": URL, "name": "build01", "cpus": 2, "memory_mib": 8192})
        self.assertEqual(self.env("budget.env"), "CREW_WORKER_VCPUS=2\nCREW_WORKER_MEMORY_MIB=8192\n")

    def test_a_rerun_with_the_same_settings_resumes_without_a_token(self):
        self.install()
        self.assertEqual(self.enroll("build01"), "build01 enrolled\n")
        self.token.assert_called_once()  # by install() only
        self.check_host.assert_called_with(False)
        self.assertEqual(self.agent_id(), "agent-aaaaa")
        self.assertFalse(self.ran(*RESTART_SLICE))
        self.assertFalse(self.ran(*TRY_RESTART))  # nothing the agent reads changed

    def test_a_rerun_restarts_an_agent_whose_settings_it_rewrote(self):
        self.install()
        (self.etc / "budget.env").write_text("CREW_WORKER_VCPUS=2\nCREW_WORKER_MEMORY_MIB=16384\n")
        self.agent_started()  # the agent read that before this run
        self.assertEqual(self.enroll("build01"), "build01 enrolled\n")
        self.assertTrue(self.ran(*TRY_RESTART))
        self.assertIn("CREW_WORKER_MEMORY_MIB=8192", self.agent_env["budget"])

    def test_an_administrators_mask_makes_every_run_refuse_and_change_nothing(self):
        self.install()
        self.agent_running, self.masked = False, True  # stopped and masked for maintenance
        before = self.state()
        for argv in (("build01",), ("build02",), ("build02", *REPLACE_BUILD01),
                     ("build02", "--reenroll", "build09"), ("build01", "--cpus", "4")):
            with self.subTest(argv=argv):
                self.assertIn("crew-agent is masked", self.refused(*argv))
                self.assertEqual(self.calls, [IS_ENABLED])
                self.assertEqual(self.state(), before)
        self.token.assert_called_once()  # by install() only
        self.timer_fires()  # a rollback timer still pending
        self.assertFalse(self.agent_running)

    def test_a_rerun_without_budget_flags_keeps_the_budget(self):
        self.install("build01", "--cpus", "8", "--memory-mib", "16384")
        self.assertEqual(self.enroll("build01"), "build01 enrolled\n")
        self.assertEqual(self.marker()["cpus"], 8)
        self.assertEqual(self.env("budget.env"), "CREW_WORKER_VCPUS=8\nCREW_WORKER_MEMORY_MIB=16384\n")

    def test_a_new_name_is_refused(self):
        self.install()
        self.assertIn("--reenroll build01", self.refused("build02"))
        self.token.assert_called_once()
        self.assert_untouched()

    def test_an_agent_that_never_enrolls_says_why(self):
        self.agent_enrolls = False
        self.journal = ["12:00:00.000 [error] enrollment refused (HTTP 401): join token is invalid",
                        REFUSED, "12:00:02.000 [info] retrying in 30 s"]
        why = self.refused("build01", token=TOKEN)
        # The latest reason, without the logger's prefix or the token.
        self.assertIn("has not enrolled: enrollment refused (HTTP 409): this join token is for another box",
                      why)
        self.assertNotIn("401", why)
        self.assertNotIn(TOKEN, why)

    def test_an_agent_that_never_enrolls_without_a_reason_points_at_the_journal(self):
        self.agent_enrolls = False
        self.assertIn("has not enrolled. Inspect journalctl -u crew-agent", self.refused("build01", token=TOKEN))

    def test_an_unreadable_journal_still_points_at_it(self):
        self.agent_enrolls = False
        self.journal = subprocess.CalledProcessError(1, "journalctl")
        self.assertIn("has not enrolled. Inspect journalctl -u crew-agent", self.refused("build01", token=TOKEN))

    def test_a_new_budget_is_refused(self):
        self.install()
        self.assertIn("different Crew settings", self.refused("build01", "--cpus", "4"))
        self.assert_untouched()


class Reenroll(FakeHost):
    def test_needs_an_installation(self):
        self.assertIn("no Crew installation", self.refused("build02", *REPLACE_BUILD01))
        self.check_host.assert_not_called()
        self.token.assert_not_called()

    def test_needs_the_name_this_host_is_enrolled_as(self):
        self.install()
        self.assertIn("enrolled as build01, not build09",
                      self.refused("build02", "--reenroll", "build09"))
        self.token.assert_called_once()  # by install() only
        self.assert_untouched()

    def test_always_asks_for_a_token(self):
        self.install()
        self.assertIn("needs a token", self.refused("build02", *REPLACE_BUILD01, token=""))
        self.assertEqual(self.token.call_count, 2)
        self.assert_untouched()

    def test_refuses_a_malformed_token(self):
        self.install()
        self.assertIn("Invalid join token", self.refused("build02", *REPLACE_BUILD01, token="cj_short"))
        self.assert_untouched()

    def test_refuses_while_a_job_vm_runs(self):
        self.install()
        self.vms = [[f"{VM} loaded active running crew-vm"]]
        self.assertIn(VM, self.refused("build02", *REPLACE_BUILD01))
        self.token.assert_called_once()  # by install() only
        self.assert_untouched()

    def test_ignores_job_vms_that_have_exited(self):
        self.install()
        self.vms = [[f"{VM} loaded failed failed crew-vm"]]
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")

    def assert_refused_with_the_agent_back(self, *argv, why=VM):
        self.assertIn(why, self.refused("build02", *REPLACE_BUILD01, *argv))
        self.assertTrue(self.ran(*STOP))
        self.assertFalse(self.masked)
        self.assertFalse(self.pending.exists())
        self.assertTrue(self.agent_running)  # the old agent is back to look after the VM
        self.assertEqual(self.agent_id(), "agent-aaaaa")
        self.assertEqual(self.marker()["name"], "build01")
        self.assertFalse((self.etc / "join.env").exists())

    def test_refuses_a_job_vm_that_started_before_the_agent_stopped(self):
        self.install()
        self.vms = [[], [f"{VM} loaded activating start crew-vm"]]
        self.assert_refused_with_the_agent_back()

    def test_refuses_a_late_job_vm_before_the_slice_restarts(self):
        self.install()
        self.vms = [[], [f"{VM} loaded activating start crew-vm"]]
        self.assert_refused_with_the_agent_back("--cpus", "4")
        self.assertFalse(self.ran(*RESTART_SLICE))
        self.assert_slice_enforces(2, 8192)

    def test_waits_for_crew_vmctl_to_finish_a_request_before_the_last_check(self):
        self.install()
        busy = [f"{VMCTL} loaded active running crew-vmctl"]
        self.vmctl = [busy, busy, []]
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        # The idle check before the token, then crew-vmctl's jobs before its units (a queued job
        # becomes a live unit, never the other way) until both are done, then the last check.
        self.assertEqual(self.queries(), ["crew-vm-*"] + ["jobs", "crew-vmctl@*"] * 3 + ["crew-vm-*"])

    def test_waits_for_a_queued_crew_vmctl_start(self):
        self.install()
        self.jobs = [[f"4711 {VMCTL} start waiting"], []]
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        self.assertEqual(self.queries(), ["crew-vm-*"] + ["jobs", "crew-vmctl@*"] * 2 + ["crew-vm-*"])

    def test_ignores_other_units_jobs(self):
        self.install()
        self.jobs = [["12 apt-daily.service start waiting"]]
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")

    def test_refuses_when_crew_vmctl_never_finishes(self):
        self.install()
        self.vmctl = [[f"{VMCTL} loaded activating start crew-vmctl"]]
        self.assert_refused_with_the_agent_back(why="crew-vmctl")
        self.assertFalse(self.ran(*RESTART_SLICE))

    def test_refuses_when_a_crew_vmctl_start_stays_queued(self):
        self.install()
        self.jobs = [[f"4711 {VMCTL} start waiting"]]
        self.assert_refused_with_the_agent_back(why="crew-vmctl")
        self.assertEqual(self.queries().count("jobs"), 30)
        self.assertFalse(self.ran(*RESTART_SLICE))

    def test_restarts_the_agent_when_a_check_fails_and_keeps_its_error(self):
        self.install()
        self.vms = [[], subprocess.CalledProcessError(1, "systemctl")]
        with self.assertRaises(subprocess.CalledProcessError):
            self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN)
        self.assertTrue(self.ran(*START))
        self.assertFalse(self.masked)
        self.assertFalse(self.pending.exists())
        self.assertTrue(self.agent_running)
        self.assertEqual(self.agent_id(), "agent-aaaaa")

    def test_a_failed_stop_leaves_the_agent_unmasked(self):
        self.install()
        self.stop_fails = True
        with self.assertRaises(subprocess.CalledProcessError):
            self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN)
        self.assertFalse(self.masked)
        self.assertFalse(self.pending.exists())
        self.assertTrue(self.agent_running)
        self.assertEqual(self.agent_id(), "agent-aaaaa")

    def test_a_failed_restart_keeps_the_refusal(self):
        self.install()
        self.vms = [[], [f"{VM} loaded active running crew-vm"]]
        self.start_fails = True
        self.assertIn(VM, self.refused("build02", *REPLACE_BUILD01))
        self.assertTrue(self.ran(*START))
        self.assertFalse(self.masked)
        self.assertFalse(self.pending.exists())
        self.assertEqual(self.agent_id(), "agent-aaaaa")

    def test_the_rollback_timer_cannot_start_the_agent_mid_replacement(self):
        self.install()
        self.timer_before = "box.env"  # after the old identity is gone, before the new token is written
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        self.assertEqual(self.timer_refused, 1)
        self.assertLess(self.calls.index(MASK), self.calls.index(STOP))
        self.assertEqual(self.unmasked_with, [NEW_TOKEN])  # released only with the new token on disk
        self.assertFalse(self.masked)
        self.assertFalse(self.pending.exists())
        self.assertEqual(self.agent_id(), "agent-bbbbb")

    def test_the_state_file_holds_the_target_before_the_mask(self):
        self.install()
        seen = []
        self.timer_before = None
        real = enroll.run

        def run(*args):
            if args == MASK:
                seen.append(json.loads(self.pending.read_text()))
                seen.append(self.pending.stat().st_mode & 0o777)
            return real(*args)
        with mock.patch.object(enroll, "run", run):
            self.enroll("build02", *REPLACE_BUILD01, "--memory-mib", "4096", token=NEW_TOKEN)
        target = {"url": URL, "name": "build02", "cpus": 2, "memory_mib": 4096}
        self.assertEqual(seen, [{"from": "build01", "settings": target}, 0o600])
        self.assertFalse(self.pending.exists())

    def test_converges_after_a_crash_while_the_agent_is_masked(self):
        self.install()
        self.crash_once("env_file", lambda path, _values: path.name == "join.env")
        self.assertTrue(self.masked)
        self.assertTrue(self.pending.exists())
        self.assert_converges()
        self.assertFalse(self.masked)

    def test_a_plain_run_refuses_while_a_replacement_is_unfinished(self):
        self.install()
        self.lose_power_at("env_file", lambda path, _values: path.name == "box.env")
        before = self.state()
        why = self.refused("build01", token=TOKEN)
        self.assertIn("Re-enrolling this host as build02 hasn't finished", why)
        self.assertIn(f"--reenroll build01 {URL} build02 --cpus 2 --memory-mib 8192", why)
        self.assertEqual(self.state(), before)
        self.assertTrue(self.masked)

    def test_a_retry_cannot_enroll_with_the_old_budget(self):
        # Codex: a 8192 -> 4096 MiB replacement stops before budget.env, and the rollback timer
        # fires while the retry waits for the token.
        self.install()
        self.lose_power_at("env_file", lambda path, _values: path.name == "budget.env", "--memory-mib", "4096")
        self.at_token_prompt = self.timer_fires
        self.assert_converges("--memory-mib", "4096")
        self.assertEqual(self.timer_refused, 1)
        self.assertEqual(self.agent_env, {"budget": "CREW_WORKER_VCPUS=2\nCREW_WORKER_MEMORY_MIB=4096\n",
                                          "token": NEW_TOKEN})

    def test_join_env_comes_last_so_a_reboot_midway_cannot_enroll(self):
        self.install()
        self.lose_power_at("env_file", lambda path, _values: path.name == "budget.env", "--memory-mib", "4096")
        self.boot()  # the runtime mask is gone; the agent starts with what is on disk
        self.assertIsNone(self.agent_id())
        self.assertIsNone(self.agent_env["token"])
        self.assert_converges("--memory-mib", "4096")
        self.assertEqual(self.agent_env["budget"], "CREW_WORKER_VCPUS=2\nCREW_WORKER_MEMORY_MIB=4096\n")

    def test_everything_the_agent_reads_is_in_place_before_join_env(self):
        self.install()
        self.enroll("build02", *REPLACE_BUILD01, "--memory-mib", "4096", token=NEW_TOKEN)
        self.assertEqual(self.written[-1], "join.env")
        target = {"url": URL, "name": "build02", "cpus": 2, "memory_mib": 4096}
        self.assertEqual(self.on_disk_at_join["marker"], target)
        self.assertIn("CREW_BOX_NAME=build02\n", self.on_disk_at_join["box"])
        self.assertEqual(self.on_disk_at_join["budget"], "CREW_WORKER_VCPUS=2\nCREW_WORKER_MEMORY_MIB=4096\n")
        self.assertIn("MemoryMax=4096M", self.on_disk_at_join["slice"])
        self.assertTrue(self.on_disk_at_join["cache_auth"])
        self.assertIsNone(self.on_disk_at_join["join"])

    def test_a_fresh_install_writes_join_env_last(self):
        self.assertEqual(self.enroll("build01"), "build01 enrolled\n")
        self.assertEqual(self.written[-1], "join.env")
        self.assertIn("CREW_BOX_NAME=build01\n", self.on_disk_at_join["box"])
        self.assertTrue(self.on_disk_at_join["budget"] and self.on_disk_at_join["cache_auth"])

    def test_a_rerun_keeps_the_new_box_that_enrolled_after_a_reboot(self):
        self.install()
        self.lose_power_at("run", lambda *args: args == UNMASK)  # all on disk, still masked
        self.boot()  # no mask after a reboot: the agent enrolls as build02, spending its token
        self.assertEqual(self.agent_id(), "agent-bbbbb")
        self.assert_converges()
        self.assertFalse(self.pending.exists())

    def test_a_refusal_while_finishing_keeps_the_replacement_pending(self):
        self.install()
        self.lose_power_at("sync_dir", lambda path: path == self.data / "agent")  # identity gone
        self.vmctl = [[f"{VMCTL} loaded active running crew-vmctl"]]
        self.assertIn("crew-vmctl", self.refused("build02", *REPLACE_BUILD01))
        self.assertTrue(self.masked)
        self.assertTrue(self.pending.exists())
        self.assertFalse(self.agent_running)
        self.vmctl = [[]]
        self.assert_converges()

    def test_a_replacement_can_be_retargeted_while_unfinished(self):
        # build02's token was spent and its key lost, so the host goes on to build03.
        self.install()
        self.lose_power_at("env_file", lambda path, _values: path.name == "join.env")
        self.assertEqual(self.marker()["name"], "build02")
        third = "cj_" + "c" * 43
        out = self.enroll("build03", "--reenroll", "build02", token=third)
        self.assertEqual(out, "build03 enrolled\n")
        self.assertEqual(self.agent_id(), "agent-ccccc")
        self.assertFalse(self.pending.exists())
        self.assertFalse(self.masked)

    def enrollment_lands_during_the_prompt(self):
        """build01's first enrollment timed out; its agent retries and succeeds at the prompt."""
        self.agent_enrolls = False
        self.assertIn("has not enrolled", self.refused("build01", token=TOKEN))
        self.agent_enrolls = True
        self.at_token_prompt = lambda: (self.agent_started(), self.agent_enrolled(0))

    def test_keeps_a_same_name_enrollment_that_lands_during_the_prompt(self):
        self.enrollment_lands_during_the_prompt()
        why = self.refused("build01", *REPLACE_BUILD01, "--cpus", "4")
        self.assertIn("build01 finished enrolling while this ran", why)
        self.assertIn("already enrolled as build01", why)
        self.assertEqual(self.agent_id(), "agent-aaaaa")
        self.assertEqual(self.marker()["cpus"], 2)
        self.assertFalse(self.masked)
        self.assertTrue(self.agent_running)
        self.assertFalse(self.ran(*RESTART_SLICE))
        # Finishing its install keeps that identity and drops the spent token.
        self.at_token_prompt = None
        self.assertEqual(self.enroll("build01"), "build01 enrolled\n")
        self.assertEqual(self.agent_id(), "agent-aaaaa")
        self.assertFalse((self.etc / "join.env").exists())

    def test_replaces_an_enrollment_that_lands_during_the_prompt_under_a_new_name(self):
        # The operator named build01 as the box to replace; it enrolling meanwhile changes nothing.
        self.enrollment_lands_during_the_prompt()
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        self.assertEqual(self.stopped_with, ["agent-aaaaa"])
        self.assertEqual(self.agent_id(), "agent-bbbbb")

    def test_reenrolls_a_first_install_that_stopped_before_its_data_disk_was_laid_out(self):
        (self.data / "agent").rmdir()
        real = enroll.run

        def crash(*args):
            if args == ("systemctl", "daemon-reload"):
                raise subprocess.CalledProcessError(1, args)
            return real(*args)
        with mock.patch.object(enroll, "run", crash), self.assertRaises(subprocess.CalledProcessError):
            self.enroll("build01")
        self.assertTrue((self.etc / "native-worker").exists())
        self.assertFalse((self.data / "agent").exists())
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        self.assertEqual(self.agent_id(), "agent-bbbbb")

    def test_keeps_the_old_identity_when_validation_fails(self):
        self.install()
        for url, argv, why in ((URL.replace("crew.", "other."), ("build02",), "keeps this host's"),
                               (URL, ("Build02",), "Invalid box name"),
                               (URL, ("build02", "--memory-mib", "1024"), "at least 1 CPU")):
            with self.subTest(argv=argv):
                self.assertIn(why, self.refused(*argv, *REPLACE_BUILD01, url=url))
                self.assert_untouched()

    def test_keeps_an_enrolled_name(self):
        self.install()
        self.assertIn("already enrolled as build01",
                      self.refused("build01", *REPLACE_BUILD01, "--cpus", "4"))
        self.assert_untouched()

    def test_enrolls_the_installation_as_a_new_box(self):
        self.install()
        out = self.enroll("build02", *REPLACE_BUILD01, "--cpus", "4", "--memory-mib", "12288",
                          token=NEW_TOKEN)
        self.assertEqual(out, "build02 enrolled\n")
        self.assertEqual(self.stopped_with, ["agent-aaaaa"])  # stopped before the identity went
        self.assertEqual(self.agent_id(), "agent-bbbbb")
        self.assertEqual(self.marker(), {"url": URL, "name": "build02", "cpus": 4, "memory_mib": 12288})
        self.assertEqual(self.mode("native-worker"), 0o600)
        self.assertIn("CREW_BOX_NAME=build02\n", self.env("box.env"))
        self.assertEqual(self.env("budget.env"), "CREW_WORKER_VCPUS=4\nCREW_WORKER_MEMORY_MIB=12288\n")
        # Restarted after the new unit was written and reloaded, while the agent was stopped.
        self.assertEqual(self.calls.count(RESTART_SLICE), 1)
        self.assert_slice_enforces(4, 12288)
        self.assertFalse((self.etc / "join.env").exists())
        # Started once with the new token, never restarted mid-enrollment.
        self.assertFalse(self.ran(*RESTART) or self.ran(*TRY_RESTART))
        self.assertTrue(all(NEW_TOKEN not in " ".join(call) for call in self.calls))
        self.check_host.assert_called_with(False)

    def test_the_identity_is_gone_on_disk_before_the_marker_changes(self):
        self.install()
        self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN)
        agent = [i for i, (path, *_) in enumerate(self.synced) if path == self.data / "agent"]
        renamed = [i for i, (path, _, name, _) in enumerate(self.synced)
                   if path == self.etc and name == "build02"]
        self.assertTrue(agent and renamed)
        self.assertLess(agent[0], renamed[0])
        self.assertEqual(self.synced[agent[0]][1:3], (False, "build01"))

    def test_a_stale_join_token_cannot_enroll_the_old_box_under_the_new_marker(self):
        # build01's enrollment never finished, and join.env still holds its good token.
        self.agent_enrolls = False
        self.assertIn("has not enrolled", self.refused("build01", token=TOKEN))
        self.agent_enrolls = True
        # Power goes after build02's marker is on disk, before join.env holds build02's token.
        self.crash_once("env_file", lambda path, _values: path.name == "join.env")
        self.assertEqual(self.marker()["name"], "build02")
        # The old token's removal reached the disk before the marker did.
        self.assertIn((self.etc, False, "build01", False), self.synced)
        self.boot()
        self.assertIsNone(self.agent_id())
        self.assert_converges()

    def test_keeps_the_budget_when_no_budget_flag_is_given(self):
        self.install("build01", "--cpus", "8", "--memory-mib", "16384")
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        self.assertEqual(self.marker(), {"url": URL, "name": "build02", "cpus": 8, "memory_mib": 16384})
        self.assertEqual(self.env("budget.env"), "CREW_WORKER_VCPUS=8\nCREW_WORKER_MEMORY_MIB=16384\n")
        self.assertFalse(self.ran(*RESTART_SLICE))
        self.assert_slice_enforces(8, 16384)

    def test_a_new_name_alone_leaves_the_slice_running(self):
        self.install()
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        self.assertFalse(self.ran(*RESTART_SLICE))
        self.assert_slice_enforces(2, 8192)

    def test_changes_the_budget_of_an_install_that_never_enrolled(self):
        self.agent_enrolls = False
        self.assertIn("has not enrolled", self.refused("build01", token=TOKEN))
        self.slice_live = self.slice_loaded
        self.agent_enrolls = True
        out = self.enroll("build01", *REPLACE_BUILD01, "--cpus", "4", token=NEW_TOKEN)
        self.assertEqual(out, "build01 enrolled\n")
        self.assertEqual(self.agent_id(), "agent-bbbbb")
        self.assert_slice_enforces(4, 8192)

    def test_converges_when_rerun_after_the_agent_failed_to_enroll(self):
        self.install()
        self.agent_enrolls = False
        self.assertIn("has not enrolled", self.refused("build02", *REPLACE_BUILD01))
        self.assertIsNone(self.agent_id())
        self.assertEqual(self.marker()["name"], "build02")
        self.assertEqual(self.mode("join.env"), 0o600)

        self.agent_enrolls = True
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        # The running agent picks up the new token, restarted before anything starts it.
        self.assertTrue(self.ran(*TRY_RESTART))
        self.assertLess(self.calls.index(TRY_RESTART), self.calls.index(AGENT_STARTS))
        self.assertEqual(self.agent_id(), "agent-bbbbb")
        self.assertFalse((self.etc / "join.env").exists())

    def crash_once(self, target, when, *budget):
        """Makes enroll.<target> fail the first time when(*args) holds, then rerun it."""
        real = getattr(enroll, target)

        def crash(*args):
            if when(*args):
                setattr(enroll, target, real)
                raise subprocess.CalledProcessError(1, args)
            return real(*args)
        self.patch(mock.patch.object(enroll, target, crash))
        with self.assertRaises(subprocess.CalledProcessError):
            self.enroll("build02", *REPLACE_BUILD01, *budget, token=NEW_TOKEN)
        self.assertIsNone(self.agent_id())

    def assert_converges(self, *budget):
        out = self.enroll("build02", *REPLACE_BUILD01, *budget, token=NEW_TOKEN)
        self.assertEqual(out, "build02 enrolled\n")
        self.assertEqual(self.agent_id(), "agent-bbbbb")
        self.assertEqual(self.marker()["name"], "build02")
        self.assertIn("CREW_BOX_NAME=build02\n", self.env("box.env"))
        self.assertFalse((self.etc / "join.env").exists())

    def test_converges_after_a_crash_between_the_identity_and_the_marker(self):
        self.install()
        self.crash_once("write", lambda path, *_: path.name == "native-worker")
        self.assertEqual(self.marker()["name"], "build01")
        self.assert_converges()

    def test_converges_after_a_crash_before_the_slice_took_a_new_budget(self):
        self.install()
        budget = ("--cpus", "4", "--memory-mib", "12288")
        self.crash_once("run", lambda *args: args == RESTART_SLICE, *budget)
        self.assertEqual(self.marker()["cpus"], 2)  # the rerun still sees a budget to apply
        self.assert_converges(*budget)
        self.assert_slice_enforces(4, 12288)

    def test_converges_after_a_crash_once_the_token_is_written(self):
        self.install()
        self.crash_once("run", lambda *args: args == UNMASK)
        self.assertEqual(self.marker()["name"], "build02")
        self.assertEqual(self.mode("join.env"), 0o600)
        self.assert_converges()

    def slice_restarted_then_marker_failed(self):
        """Codex: build01 at 8192 MiB, replaced by build02 at 4096; the marker write fails after
        the slice restart, so the live slice enforces 4096 while the marker still says 8192."""
        self.install()
        self.crash_once("write", lambda path, *_: path.name == "native-worker", "--memory-mib", "4096")
        self.assertEqual(self.marker()["memory_mib"], 8192)
        self.assertIn("MemoryMax=4096M", self.slice_live)

    def assert_in_step(self, name, memory_mib):
        target = {"url": URL, "name": name, "cpus": 2, "memory_mib": memory_mib}
        self.assertEqual(self.marker(), target)
        self.assertEqual(self.env("budget.env"), f"CREW_WORKER_VCPUS=2\nCREW_WORKER_MEMORY_MIB={memory_mib}\n")
        self.assertEqual(self.agent_env["budget"], self.env("budget.env"))
        self.assert_slice_enforces(2, memory_mib)

    def test_a_retarget_without_budget_flags_keeps_the_unfinished_budget(self):
        self.slice_restarted_then_marker_failed()
        third = "cj_" + "c" * 43
        self.assertEqual(self.enroll("build03", *REPLACE_BUILD01, token=third), "build03 enrolled\n")
        self.assert_in_step("build03", 4096)

    def test_a_retarget_to_the_markers_budget_restarts_the_slice_too(self):
        self.slice_restarted_then_marker_failed()
        third = "cj_" + "c" * 43
        out = self.enroll("build03", *REPLACE_BUILD01, "--memory-mib", "8192", token=third)
        self.assertEqual(out, "build03 enrolled\n")
        self.assert_in_step("build03", 8192)

    def test_a_rerun_after_it_enrolled_keeps_the_new_identity(self):
        self.install()
        self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN)
        (self.etc / "join.env").write_text(f"CREW_JOIN_TOKEN={NEW_TOKEN}\n")  # cleanup cut short
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        self.assertEqual(self.token.call_count, 3)
        self.assertNotIn("join.env", self.written)  # the agent has its identity; the token is unused
        self.assertFalse(self.ran(*STOP))
        self.assertEqual(self.agent_id(), "agent-bbbbb")
        self.assertFalse((self.etc / "join.env").exists())

    def test_recovers_an_enrollment_that_never_wrote_an_identity(self):
        self.install()
        self.identity.unlink()  # the control plane spent the token; the agent died before saving
        self.assertEqual(self.enroll("build02", *REPLACE_BUILD01, token=NEW_TOKEN), "build02 enrolled\n")
        self.assertEqual(self.agent_id(), "agent-bbbbb")
        self.assertEqual(self.marker()["name"], "build02")

    def assert_converges_with_the_agent_held(self, *budget):
        """The rerun keeps the agent masked until everything is on disk, then releases it."""
        self.at_token_prompt = self.timer_fires
        self.assert_converges(*budget)
        self.assertTrue(all(token == NEW_TOKEN for token in self.unmasked_with), self.unmasked_with)
        self.assertEqual(self.agent_env, {"budget": "CREW_WORKER_VCPUS=2\nCREW_WORKER_MEMORY_MIB=4096\n",
                                          "token": NEW_TOKEN})
        self.assertFalse(self.masked)
        self.assertFalse(self.pending.exists())
        self.assert_slice_enforces(2, 4096)


# Every step of a replacement (8192 -> 4096 MiB) the power can go after; a rerun finishes it.
POWER_CUTS = {
    "the_state_file": ("write", lambda host, path, *_: path.name == "reenroll-pending"),
    "the_mask": ("run", lambda host, *args: args == MASK),
    "the_stop": ("run", lambda host, *args: args == STOP),
    "crew_vmctls_drain": ("output", lambda host, *args: args == JOBS),
    "the_identitys_removal": ("sync_dir", lambda host, path: path == host.data / "agent"),
    "the_old_tokens_removal": ("sync_dir", lambda host, path: path == host.etc and not host.identity.exists()
                               and not (host.etc / "join.env").exists() and host.marker()["name"] == "build01"),
    "box_env": ("env_file", lambda host, path, _values: path.name == "box.env"),
    "budget_env": ("env_file", lambda host, path, _values: path.name == "budget.env"),
    "the_slice_unit": ("run", lambda host, *args: args == ("systemctl", "daemon-reload")),
    "the_slice_restart": ("run", lambda host, *args: args == RESTART_SLICE),
    "the_marker": ("write", lambda host, path, *_: path.name == "native-worker"),
    "join_env": ("env_file", lambda host, path, _values: path.name == "join.env"),
    "the_release": ("run", lambda host, *args: args == UNMASK),
    "the_state_files_removal": ("sync_dir", lambda host, path: path == host.etc and not host.pending.exists()
                                and host.marker()["name"] == "build02"),
    "the_agents_start": ("run", lambda host, *args: args == AGENT_STARTS),
}


def power_cut_test(target, when):
    def test(self):
        self.install()
        self.lose_power_at(target, lambda *args: when(self, *args), "--memory-mib", "4096")
        self.assert_converges_with_the_agent_held("--memory-mib", "4096")
    return test


for _name, (_target, _when) in POWER_CUTS.items():
    setattr(Reenroll, f"test_converges_after_power_is_lost_at_{_name}", power_cut_test(_target, _when))


class Write(unittest.TestCase):
    def test_syncs_the_file_before_the_rename_and_the_directory_after(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "box.env"
            path.write_text("old")
            seen, fsync = [], os.fsync
            with mock.patch.object(enroll.os, "fsync",
                                   lambda fd: (seen.append(path.read_text()), fsync(fd))):
                enroll.write(path, "new")
            self.assertEqual(seen, ["old", "new"])
            self.assertEqual(path.read_text(), "new")

    def test_a_directory_that_isnt_there_has_nothing_to_sync(self):
        with tempfile.TemporaryDirectory() as tmp:
            enroll.sync_dir(Path(tmp) / "agent")


class AgentUnit(unittest.TestCase):
    def test_box_env_comes_after_the_agents_own_env(self):
        """systemd reads a drop-in's EnvironmentFile= after the unit's, and a later file wins.

        This checks what the two files say, not systemd itself: the unit reads agent/env,
        the packaged drop-in adds box.env, and nothing in the drop-in resets the list.
        """
        unit = (REPO / "apps/crew/priv/linux/systemd/crew-agent.service").read_text().splitlines()
        drop_in = (REPO / "packaging/debian/crew-agent.conf").read_text().splitlines()
        self.assertIn("EnvironmentFile=/srv/crew/agent/env", unit)
        self.assertNotIn("EnvironmentFile=/etc/crew-box/box.env", unit)
        self.assertIn("EnvironmentFile=/etc/crew-box/box.env", drop_in)
        self.assertNotIn("EnvironmentFile=", drop_in)


if __name__ == "__main__":
    unittest.main()
