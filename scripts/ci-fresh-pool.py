#!/usr/bin/env python3
"""Admit repo-local ephemeral review runners from a single host-wide queue."""
from collections import Counter, defaultdict, deque
from datetime import datetime
import fcntl
import json
import os
from pathlib import Path
from typing import NamedTuple
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time

from ci_fresh_reader import BalanceRefused, QueueReader, ReaderError, admin_token, github, repo_ok


HERE = Path(__file__).resolve().parent
DEPLOY = sys.argv[1:2] == ["--deploy"]
LANE = "deploy" if DEPLOY else "fresh"
PREFIX = LANE + "-pool-"
# Fresh developer guests time-share host CPUs, so memory is their hard limit;
# rollout guests and the deploy lane reserve host CPUs 1:1 so background rollouts never overcommit CPUs.
CPU_OVERCOMMIT = 1 if DEPLOY else 2
ROLLOUT_CPU_OVERCOMMIT = 1
CONFIG = Path(os.environ.get("FRESH_CFG_DIR", Path.home() / f".config/shipyard-{LANE}")).resolve()
STATE = Path(os.environ.get("XDG_STATE_HOME", Path.home() / ".local/state")) / f"shipyard-{LANE}-pool"
JOBS = STATE / "jobs"
WAKES = Path(os.environ.get("FRESH_WAKE_DIR", "/var/lib/shipyard-review-wakes"))
RECONCILE_INTERVAL = 3600
READ_TIMEOUT = 120
SNAPSHOT_TTL = 120
VISIBILITY_DELAY = 5
CAPACITY_RECHECK = 5
TRANSIENT_RETRY = 3
TRANSIENT_REASONS = frozenset({"actions_listing_incomplete", "actions_run_inconsistent", "actions_job_inconsistent"})
UNKNOWN_RETRY = 30
# Queued work that has waited this long without admission, or a read failing this long, alerts the owner.
STALL_ALERT = 3600
ALERT_RETRY = 300
GIB = 1024**3
UNIT = "shipyard-"
IDENTITY = ("repository", "job_id", "run_id", "attempt")
# CPU count, memory GiB and disk GiB for workers admitted by this host.
GUEST_LIMITS = {"ci-deploy-vm-02": (2, 4, 24)} if DEPLOY else {"ci-fresh": (4, 4, 10), "ci-fresh-vm": (4, 6, 24)}


class AbsentRegistrations(NamedTuple):
    # A complete runner list contained neither these claim names nor their recorded IDs.
    names: frozenset[str]


class Unknown(Exception):
    """Safe to log: all messages are host-authored."""


OBSERVATION_ERRORS = (ReaderError, Unknown, OSError, ValueError, KeyError, TypeError, subprocess.TimeoutExpired)


class StallAlarm:
    """Run the owner's stall-alert hook once work has waited STALL_ALERT seconds, and on recovery."""

    def __init__(self, hook):
        self.hook = hook
        # (repository, job ID) -> (monotonic start, last sighting or None while ongoing, reason).
        # A failed read has job None; the dispatcher loop is repository "" and a host without capacity is "host".
        self.since = {}
        self.alerted = False
        self.retry_at = 0

    def failed(self, repo, reason):
        self.since.setdefault((repo, None), (time.monotonic(), None, reason))

    def cleared(self, repo):
        self.since.pop((repo, None), None)

    def observed(self, repo, jobs):
        # A successful read replaces the repository's entries. A job counts only for the time between
        # its first and latest sightings, so a later failed read cannot age a job that has since started.
        old = self.since
        self.since = {key: value for key, value in old.items() if key[0] != repo}
        now = time.monotonic()
        for job in jobs:
            key = (repo, job["job_id"])
            start = old[key][0] if key in old else now
            self.since[key] = (start, now, f"{repo} {job['runner_label']} job {job['job_id']} is queued")

    def check(self):
        now = time.monotonic()
        waited, reason = max(((now if last is None else last) - start, reason)
                             for start, last, reason in self.since.values()) if self.since else (0, "")
        stalled = waited >= STALL_ALERT
        if stalled == self.alerted or now < self.retry_at:
            return
        message = (f"{LANE} pool stalled for {int(waited) // 60} min: {reason}" if stalled
                   else f"{LANE} pool recovered")
        print("stall alert: " + message, file=sys.stderr, flush=True)
        if self.notify(message):
            self.alerted = stalled
        else:
            self.retry_at = now + ALERT_RETRY

    def notify(self, message):
        try:
            info = self.hook.lstat()
        except FileNotFoundError:
            print(f"stall alert: no hook at {self.hook}", file=sys.stderr, flush=True)
            return False
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
            print("stall alert: the hook must be a regular file only its owner can write", file=sys.stderr, flush=True)
            return False
        # Discard the hook's output: decoding it could raise, and a pipe held by its children would block.
        try:
            ok = subprocess.run([self.hook], input=(message + "\n").encode(), stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, timeout=30).returncode == 0
        except (OSError, subprocess.TimeoutExpired):
            ok = False
        if not ok:
            print("stall alert: hook failed", file=sys.stderr, flush=True)
        return ok


def require(ok, message):
    if not ok:
        raise Unknown(message)


def positive(value):
    return type(value) is int and value > 0


def timestamp(value):
    require(isinstance(value, str), "invalid timestamp")
    stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    require(stamp.tzinfo is not None, "timestamp has no timezone")
    return stamp.timestamp()


def invoke(args, data=None, timeout=30):
    return subprocess.run(args, stdin=subprocess.DEVNULL if data is None else None,
                          input=data, capture_output=True, text=True, timeout=timeout,
                          env={**os.environ, "LC_ALL": "C"})


def output(*args):
    proc = invoke(args)
    require(proc.returncode == 0, f"{Path(args[0]).name} query failed")
    return proc.stdout


def fsync_dir(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def read_roster():
    repos = json.loads((HERE / f"ci-{LANE}-repos.json").read_bytes())
    require(isinstance(repos, list) and 0 < len(repos) <= 64 and all(map(repo_ok, repos))
            and len(set(r.lower() for r in repos)) == len(repos), "invalid repository roster")
    return repos


def identity(row, repos):
    require(isinstance(row, dict) and row.get("repository") in repos and
            all(positive(row.get(k)) for k in IDENTITY[1:]), "invalid job identity")
    label = row.get("runner_label", "ci-fresh")
    require(isinstance(label, str) and label in GUEST_LIMITS, "invalid runner label")
    return {**{k: row[k] for k in IDENTITY}, "runner_label": label}


def queue_access(reader, roster, selected):
    # An early balance check must reuse the credential that hit the reserve.
    if time.time() < reader.reserve_until and not reader.can_reuse({r.lower() for r in roster}):
        return [], dict.fromkeys(selected, "reader_rate_reserve"), reader.reserve_until
    bearer = reader.bearer(roster)
    missing = {r: "not_installed" for r in selected if r.lower() not in reader.members}
    selected = [r for r in selected if r not in missing]
    if not selected:
        return [], missing, 0
    try:
        core = github(bearer, "/rate_limit")["resources"]["core"]
    except BalanceRefused as exc:
        return [], missing | dict.fromkeys(selected, "balance_check_refused"), exc.until
    require(type(core["remaining"]) is int and core["remaining"] >= 0 and positive(core["reset"]),
            "invalid rate limit response")
    # Budget for repository metadata, five status searches and two recent run pages per repo.
    if core["remaining"] < 100 + 8 * len(selected):
        now = time.time()
        reset = core["reset"] + 1
        reader.reserve_until = now + RECONCILE_INTERVAL
        if reset > now:
            reader.reserve_until = min(reset, reader.reserve_until)
        recheck = min(now + 60, reader.reserve_until, reader.refresh_at)
        if recheck <= now:  # The bearer entered its refresh margin during the balance read.
            recheck = reader.reserve_until
        return [], missing | dict.fromkeys(selected, "reader_rate_reserve"), recheck
    reader.reserve_until = 0
    return selected, missing, 0


def demand(reader, selected):
    if not selected:
        return [], {}, 0, set()
    # Only GitHub-validated empty first pages are reused. Job state can change independently.
    previous = {r: reader.empty_run_etags[r] for r in selected if r in reader.empty_run_etags}
    request = {"token": reader.token, "empty_run_etags": previous}
    mode = "deploy-demand" if DEPLOY else "review-demand"
    result = invoke([HERE / "ci-build-worker", mode, "--empty-run-etags", *selected],
                    json.dumps(request), READ_TIMEOUT)
    report = json.loads(result.stdout)
    jobs, unavailable = report["jobs"], report["unavailable"]
    require(isinstance(jobs, list) and isinstance(unavailable, dict) and
            all(r in selected and isinstance(v, str) and re.fullmatch("[a-z_]{1,80}", v)
                for r, v in unavailable.items()) and
            (result.returncode == 0 or len(unavailable) == len(selected)),
            "queue scan incomplete")
    healthy = set(selected).difference(unavailable)
    rows = [identity(row, healthy) for row in jobs]
    require(len({row["job_id"] for row in rows}) == len(rows), "duplicate queue job")
    # The marker only orders admission; identity() keeps it out of claim.json.
    require(all(type(row.get("rollout", False)) is bool for row in jobs), "invalid rollout marker")
    rollout = {row["job_id"] for row in jobs if row.get("rollout")}
    order = [(timestamp(row["created_at"]), row["job_id"]) for row in jobs]
    require(order == sorted(order), "unordered queue snapshot")
    retry_at = timestamp(report["retry_at"]) if "retry_at" in report else 0
    validators = report.get("empty_run_etags", {})
    for repo in selected:
        reader.empty_run_etags.pop(repo, None)
        if repo in healthy and repo in validators:
            reader.empty_run_etags[repo] = validators[repo]
    rows.sort(key=lambda row: row["job_id"] in rollout)  # Developer jobs first; stable within a class.
    return rows, unavailable, retry_at, rollout


def registrations(repo, claims):
    # A 404 or a truncated/unstable list cannot prove a runner idle or absent.
    path = f"/repos/{repo}/actions/runners?per_page=100"
    token = admin_token(CONFIG, repo)
    rows, ids, total = {}, set(), None
    for page in range(1, 101):
        data = github(token, f"{path}&page={page}")
        count, batch = data["total_count"], data["runners"]
        require(type(count) is int and count >= 0 and (total is None or total == count)
                and isinstance(batch, list) and len(batch) <= 100, "invalid runner inventory")
        total = count
        for row in batch:
            name, rid = row["name"], row["id"]
            require(isinstance(name, str) and positive(rid) and rid not in ids, "invalid runner identity")
            ids.add(rid)
            if name.startswith(LANE + "-"):
                require(name in claims and claims[name]["repository"] == repo and name not in rows
                        and row.get("status") in ("online", "offline") and type(row.get("busy")) is bool,
                        "unaccounted runner or unknown state")
                rows[name] = row
        if len(ids) == total:
            return rows, ids
        require(len(ids) < total and batch, "incomplete runner inventory")
    raise Unknown("runner inventory exceeds page limit")


def read_claims():
    claims = {}
    for path in JOBS.iterdir():
        if path.name.startswith(".staged-"):
            continue  # Never a worker's path. Creation and retirement rename atomically.
        require(path.is_dir() and not path.is_symlink(), "invalid claim directory")
        row = json.loads((path / "claim.json").read_bytes())
        require(repo_ok(row["repository"]), "invalid claim repository")
        claim = identity(row, [row["repository"]])
        # Older workers keep their previous CPU/memory limits after the dispatcher switches release.
        label = claim["runner_label"]
        cpus = row.get("cpus", 8 if label == "ci-fresh" else 2)
        valid_cpus = (4, 8) if label == "ci-fresh" else (2, 4) if label == "ci-fresh-vm" else (2,)
        require(type(cpus) is int and cpus in valid_cpus, "unknown CPU reservation")
        claim["cpus"] = cpus
        memory = row.get("memory_gib", 2 if DEPLOY else 4)
        valid_mem = (2, 4) if DEPLOY else (2, 3, 4, 6) if label == "ci-fresh" else (3, 4, 6)
        require(type(memory) is int and memory in valid_mem, "unknown memory reservation")
        claim["memory_gib"] = memory
        if "cpu_ids" in row or (label == "ci-fresh" and memory == 6):
            ids = row.get("cpu_ids")
            require(label == "ci-fresh" and cpus == 4 and memory in (4, 6)
                    and isinstance(ids, list) and len(ids) == cpus
                    and all(type(i) is int and i >= 0 for i in ids) and len(set(ids)) == cpus,
                    "invalid CPU assignment")
            claim["cpu_ids"] = ids
        name = row.get("name")
        require(name == path.name and re.fullmatch(rf"{PREFIX}{claim['job_id']}-[0-9a-f]{{6}}", name),
                "claim name mismatch")
        claims[name] = claim
    return claims


def inventory(claims):
    listed = json.loads(output("systemctl", "--user", "list-units", "--all", "--output=json",
                               "--", UNIT + PREFIX + "*.service"))
    require(isinstance(listed, list), "invalid service inventory")
    units = {}
    for row in listed:
        unit = row["unit"]
        require(isinstance(unit, str), "invalid service name")
        name = unit.removeprefix(UNIT).removesuffix(".service")
        require(unit == UNIT + name + ".service" and name in claims and name not in units
                and row["load"] == "loaded" and row["active"] in
                ("activating", "active", "reloading", "deactivating", "failed", "inactive"),
                "unaccounted worker unit or unknown service state")
        units[name] = row["active"]
    return units, guest_inventory(claims)


def guest_inventory(claims):
    listed = json.loads(output("incus", "list", "--format", "json"))
    require(isinstance(listed, list), "invalid guest inventory")
    guests = {}
    for row in listed:
        name = row["name"]
        require(isinstance(name, str), "invalid guest name")
        if name.startswith(LANE + "-"):
            require(name in claims and name not in guests
                    and row["status"] in ("Running", "Stopped", "Starting", "Stopping", "Aborting")
                    and row["config"]["user.shipyard.repository"] == claims[name]["repository"],
                    "unaccounted guest or unknown guest state")
            guests[name] = row
    return guests


def start(name, action):
    # Ambiguous launch outcome: leave the claim charged. Next scan observes the user manager.
    unit = UNIT + name + ".service"
    # Some user managers share the host /tmp even with PrivateTmp=yes. The manager
    # owns and reclaims this worker's scratch directory, including after SIGKILL.
    scratch = UNIT + name
    runtime = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"))
    proc = invoke(["systemd-run", "--user", "--collect", "--property=NoNewPrivileges=yes", "--property=PrivateTmp=yes",
                   f"--property=RuntimeDirectory={scratch}", "--property=RuntimeDirectoryMode=0700",
                   f"--setenv=TMPDIR={runtime / scratch}", f"--setenv=FRESH_CFG_DIR={CONFIG}", "--unit", unit,
                   HERE / "ci-fresh-job.sh", action, JOBS / name])
    if proc.returncode:
        print(f"{name}: {action} launch unconfirmed", file=sys.stderr)


def admit(job, cpu_ids):
    name = f"{PREFIX}{job['job_id']}-{secrets.token_hex(3)}"
    path = Path(tempfile.mkdtemp(prefix=".staged-", dir=JOBS))
    cpus, memory_gib, _ = GUEST_LIMITS[job["runner_label"]]
    if cpu_ids:
        job = dict(job, cpu_ids=cpu_ids)
    with (path / "claim.json").open("x") as f:
        json.dump(dict(job, name=name, cpus=cpus, memory_gib=memory_gib), f)
        f.flush()
        os.fsync(f.fileno())
    fsync_dir(path)
    path.rename(JOBS / name)
    fsync_dir(JOBS)
    print(f"{name}: admitting {job['repository']}", file=sys.stderr)
    start(name, "run")


def locked(name):
    fd = os.open(JOBS / name, os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return False
    except BlockingIOError:
        return True
    finally:
        os.close(fd)


def finished(name, units, guests):
    return (name not in units and name not in guests and (JOBS / name / "done").is_file()
            and not locked(name))


def reconcile(claims, units, guests):
    for name in list(claims):
        path = JOBS / name
        if finished(name, units, guests):
            # done was fsynced after the worker confirmed registration, guest and lease settlement.
            retired = path.rename(JOBS / (".staged-" + name))
            fsync_dir(JOBS)
            shutil.rmtree(retired)
            del claims[name]
            print(f"{name}: settled", file=sys.stderr)
        elif name not in units and not locked(name):
            start(name, "recover")
        elif units.get(name) in ("inactive", "failed"):
            # --collect unloads the unit after its process exits; never start a second unit.
            print(f"{name}: waiting for {units[name]} unit collection", file=sys.stderr)


def guest_disk_usage(claims, guests):
    total = 0
    for name, guest in guests.items():
        value = guest
        for key in ("state", "disk", "root", "usage"):
            value = value.get(key) if isinstance(value, dict) else None
        if type(value) is int and value > 0:
            total += min(value, GUEST_LIMITS[claims[name]["runner_label"]][2] * GIB)
    return total


def online_cpus():
    cores = {}
    for row in output("lscpu", "-p=CPU,CORE", "--online").splitlines():
        if row.startswith("#"):
            continue
        require(re.fullmatch(r"[0-9]+,[0-9]+", row), "invalid CPU topology")
        cpu, core = map(int, row.split(","))
        require(cpu not in cores, "duplicate online CPUs")
        cores[cpu] = core
    require(cores, "missing CPU topology")
    return cores


def choose_cpus(cores, usage, count):
    # Spread this guest across cores first, then prefer idle threads on less loaded cores.
    load = Counter()
    for cpu, core in cores.items():
        load[core] += usage[cpu]
    selected = Counter()
    ids = []
    for _ in range(count):
        cpu = min((i for i in cores if i not in ids),
                  key=lambda i: (selected[cores[i]], usage[i], load[cores[i]], i))
        ids.append(cpu)
        selected[cores[cpu]] += 1
    return ids


def available_slots():
    claims = read_claims()
    if any((JOBS / name / "done").is_file() for name in claims):
        units, guests = inventory(claims)
        # Workers can finish during the remote queue read. Keep their records for
        # reconciliation, but release capacity once settlement is independently confirmed.
        claims = {name: claim for name, claim in claims.items() if not finished(name, units, guests)}
    else:
        guests = guest_inventory(claims)
    mem = next((s.split() for s in output("free", "-b").splitlines() if s.startswith("Mem:")), [])
    require(len(mem) == 7, "unknown physical or available RAM")
    total, available = int(mem[1]), int(mem[6])
    online = [] if DEPLOY else online_cpus()
    physical_cpus = int(output("nproc")) if DEPLOY else len(online)
    cpus = physical_cpus * CPU_OVERCOMMIT
    rollout_cpus = physical_cpus * ROLLOUT_CPU_OVERCOMMIT
    disk_rows = output("df", "-B1", "--output=avail", "/").splitlines()
    require(len(disk_rows) == 2, "unknown backing disk capacity")
    disk = int(disk_rows[1])
    space = json.loads(output("incus", "query", "/1.0/storage-pools/ci/resources"))["space"]
    require(positive(total) and 0 <= available <= total and positive(physical_cpus) and disk >= 0 and
            positive(space["total"]) and type(space["used"]) is int and
            0 <= space["used"] <= space["total"], "invalid host capacity")
    # A guest can allocate or release memory between Incus and free, so its usage cannot add to MemAvailable.
    mem_gib = available // GIB - 3
    disk = min(disk, space["total"] - space["used"]) + guest_disk_usage(claims, guests)
    disk_gib = disk // GIB - 2
    for claim in claims.values():
        cpus -= claim["cpus"]
        rollout_cpus -= claim["cpus"]
        mem_gib -= claim["memory_gib"]
        disk_gib -= GUEST_LIMITS[claim["runner_label"]][2]
    # Only explicit assignments identify which CPUs a claim uses. All claims still count against both budgets.
    usage = Counter(i for claim in claims.values() for i in claim.get("cpu_ids", ()))
    slots = {}
    for label, (cpu, mem_need, size) in GUEST_LIMITS.items():
        if mem_gib >= mem_need and disk_gib >= size:
            ids = []
            if label == "ci-fresh":
                if len(online) < cpu:
                    continue
                ids = choose_cpus(online, usage, cpu)
            if cpus >= cpu:
                slots[label, False] = ids
            if rollout_cpus >= cpu:
                slots[label, True] = ids
    return slots


def reservations(repo, claims):
    by_name, ids = registrations(repo, claims)
    absent = set()
    waiting = defaultdict(list)
    for name, claim in claims.items():
        if claim["repository"] != repo:
            continue
        job = claim["job_id"]
        row = by_name.get(name)
        path = JOBS / name
        confirmed = (path / "runner-id").exists()
        if confirmed:
            rid = int((path / "runner-id").read_text())
            if not DEPLOY and not row and positive(rid) and rid not in ids:
                absent.add(name)
                continue
            require(row and row["id"] == rid, "recorded runner missing or identity changed")
        # A starting or withdrawing worker can still receive an arbitrary queued sibling.
        if not confirmed or not row["busy"]:
            waiting[claim["runner_label"]].append((job, path))
    return AbsentRegistrations(frozenset(absent)) if absent else waiting


def assign(jobs, waiting, units, deadline):
    queued_ids = {j["job_id"] for j in jobs}
    covered = {job for job, _ in waiting} & queued_ids
    waiting.sort(key=lambda item: (item[0] not in queued_ids, item[0]))
    require(time.monotonic() < deadline, "queue snapshot expired")
    if len(waiting) > len(jobs):
        for _, path in waiting[len(jobs):]:
            if path.name in units and not (path / "done").exists():
                (path / "withdraw").touch()
    credits = len(waiting) - len(covered)
    return [j["job_id"] for j in jobs if j["job_id"] not in covered][credits:]


def queue_snapshot(reader, roster, selected, claims, units):
    selected, missing, hold = queue_access(reader, roster, selected)
    # A one-job runner already busy before discovery cannot accept any job the scan
    # subsequently finds unassigned, even if its claim was prompted by that exact job.
    known = {}
    for repo in sorted({c["repository"] for c in claims.values()} & set(selected)):
        try:
            known[repo] = reservations(repo, claims)
        except OBSERVATION_ERRORS:
            known[repo] = None
    deadline = time.monotonic() + SNAPSHOT_TTL
    jobs, unavailable, retry, rollout = demand(reader, selected)
    unavailable.update(missing)
    for repo, reason in unavailable.items():
        print(f"{repo}: {reason}", file=sys.stderr)
    by_repo = defaultdict(list)
    for job in jobs:
        by_repo[job["repository"]].append(job)
    repos = set(by_repo) | {c["repository"] for c in claims.values()}
    candidates = set()
    for repo in sorted(repos.intersection(selected).difference(unavailable)):
        try:
            require(time.monotonic() < deadline, "queue snapshot expired")
            waiting = known[repo] if repo in known else reservations(repo, claims)
            require(waiting is not None, "runner state unavailable")
            if isinstance(waiting, AbsentRegistrations):
                unavailable[repo] = waiting
                print(f"{repo}: recorded registrations absent; retaining claims", file=sys.stderr)
                continue
            for label in GUEST_LIMITS:
                demand_for_label = [job for job in by_repo[repo] if job["runner_label"] == label]
                candidates.update(assign(demand_for_label, waiting[label], units, deadline))
        except OBSERVATION_ERRORS:
            unavailable[repo] = "runner_state_unavailable"
            print(f"{repo}: runner state unavailable; retaining claims", file=sys.stderr)
    return jobs, candidates, unavailable, retry or hold, deadline, rollout


def reconcile_host(roster):
    claims = read_claims()
    units, guests = inventory(claims)
    before = claims.copy()
    reconcile(claims, units, guests)
    for name, claim in claims.items():
        if claim["repository"] not in roster:
            (JOBS / name / "withdraw").touch()
    settled = defaultdict(set)
    for name in before.keys() - claims.keys():
        repo = before[name]["repository"]
        if repo in roster:
            settled[repo].add(name)
    return claims, units, settled


def capacity_hint():
    try:
        return available_slots()
    except OBSERVATION_ERRORS as exc:
        print(exc if isinstance(exc, Unknown) else "host capacity unknown", file=sys.stderr, flush=True)
        return None


def admit_candidates(jobs, candidates, claims, available, admission_capacity, deadline, blocked,
                     rollout=frozenset()):
    turns = []
    classes = []  # Parallel to turns: whether the turn is a rollout job's.
    pending = defaultdict(deque)
    for job in jobs:
        if job["job_id"] in candidates:
            key = (job["repository"], job["runner_label"])
            turns.append(key)
            pending[key].append(job)
            classes.append(job["job_id"] in rollout)
    represented = {(claim["repository"], claim["runner_label"]) for claim in claims.values()}
    remaining = list(range(len(turns)))
    # Rescan from the earliest turn after each capacity read, so a turn skipped
    # for its label is admitted as soon as that label fits again.
    while remaining:
        if available is None:
            available = admission_capacity() or {}
        index = next((i for i in remaining if (turns[i][1], classes[i]) in available), None)
        if index is None or time.monotonic() >= deadline:
            break
        key = turns[index]
        # Exchange two turns only if both can run now. The queues retain FIFO
        # within each class, and other repositories keep their original turns.
        if key in represented:
            for later in remaining:
                other = turns[later]
                if (later > index and other[0] == key[0] and (other[1], classes[later]) in available
                        and other not in represented
                        and classes[later] == classes[index]):  # Never trade a developer turn for a rollout one.
                    turns[index], turns[later] = other, key
                    key = other
                    break
        remaining.remove(index)
        admit(pending[key].popleft(), available[key[1], classes[index]])
        represented.add(key)
        available = None  # Recheck host pressure after each new reservation.
    for index in remaining:
        repo, label = turns[index]
        blocked[repo].add((label, classes[index]))


def scan(reader, roster, selected, claims, units, *, waiting_only=(), admission_capacity=available_slots):
    # A full host only needs remote data for workers whose own repo is due.
    # An unknown hint falls through to normal reconciliation and admission checks.
    claimed = {claim["repository"] for claim in claims.values()}
    deferred = (set(selected) - claimed).union(waiting_only)
    blocked = defaultdict(set)
    if deferred and capacity_hint() == {}:
        all_slots = {(label, is_rollout) for label in GUEST_LIMITS for is_rollout in (False, True)}
        blocked.update((repo, set(all_slots)) for repo in deferred)
        selected = [repo for repo in selected if repo not in deferred]
        if not selected:
            return set(), blocked, {}, 0, {}
    else:
        deferred.clear()
    jobs, candidates, unavailable, retry, deadline, rollout = queue_snapshot(reader, roster, selected, claims, units)
    waiting = {j["repository"] for j in jobs}
    queued = {repo: [] for repo in set(selected).difference(unavailable)}
    for job in jobs:
        if job["repository"] in queued:
            queued[job["repository"]].append(job)
    if not retry:
        admit_candidates(jobs, candidates, claims, {} if deferred else None,
                         admission_capacity, deadline, blocked, rollout)
    return waiting, blocked, unavailable, retry, queued


def wake_generations(roster):
    if DEPLOY:
        return {}  # Box 02 discovers eligible workflows on its 30-second reconciliation.
    # The receiver can only change a hint. Never open a marker, follow a symlink
    # or enumerate names supplied by the receiver as the privileged dispatcher.
    result = {}
    for repo in roster:
        try:
            info = (WAKES / repo.split("/")[1].lower()).lstat()
        except FileNotFoundError:
            continue
        if stat.S_ISREG(info.st_mode):
            result[repo] = (info.st_ino, info.st_mtime_ns)
    return result


def serve(reader, roster, stall):
    # A delivery just before startup may still be invisible to the first REST
    # read. Let recent persisted markers take the normal delayed reread path.
    cutoff = time.time_ns() - VISIBILITY_DELAY * 1_000_000_000
    seen = {r: mark for r, mark in wake_generations(roster).items() if mark[1] < cutoff}
    scheduled, waiting, blocked = set(), set(), {}
    # A successful read can miss a just-announced sibling. One delayed reread
    # per signaled repository covers this even when older jobs were visible.
    followup, retry_after, awaiting_settlement = {}, {}, {}
    full_at = capacity_at = maintenance_at = limited_until = 0
    while True:
        now = time.monotonic()
        selected = set()
        try:
            marks = wake_generations(roster)
            for repo, generation in marks.items():
                if seen.get(repo) != generation:
                    scheduled.add(repo)
                    followup[repo] = now + VISIBILITY_DELAY
            seen = marks
            for repo in list(followup):
                if now >= followup[repo]:
                    scheduled.add(repo)
                    del followup[repo]
            if now >= full_at:
                scheduled.update(roster)
                full_at = now + (30 if DEPLOY else RECONCILE_INTERVAL)

            ready = {r for r in scheduled if now >= retry_after.get(r, 0)}
            if not ready and blocked and now >= max(capacity_at, limited_until):
                capacity_at = now + CAPACITY_RECHECK
                available = capacity_hint() or {}
                ready.update(r for r, labels in blocked.items()
                             if labels & available.keys() and now >= retry_after.get(r, 0))

            # Reap settled workers promptly and periodically recover an interrupted
            # worker even if it exited before writing its completion marker.
            maintenance = now >= maintenance_at and any(JOBS.glob(PREFIX + "*"))
            if (ready and now >= limited_until) or maintenance or any(JOBS.glob(PREFIX + "*/done")):
                selected = ready | {r for r in waiting.union(blocked) if now >= retry_after.get(r, 0)}
                claims, units, settled = reconcile_host(roster)
                maintenance_at = now + UNKNOWN_RETRY
                if settled:
                    for repo, names in settled.items():
                        if repo in awaiting_settlement:
                            awaiting_settlement[repo] -= names
                            if not awaiting_settlement[repo]:
                                del awaiting_settlement[repo]
                                retry_after.pop(repo, None)
                    scheduled.update(settled)
                    ready.update(r for r in settled if now >= retry_after.get(r, 0))
                if ready and now >= limited_until:
                    selected.update(ready)
                    observed, stalled, unavailable, retry, queued = scan(
                        reader, roster, sorted(selected), claims, units,
                        waiting_only=selected - ready, admission_capacity=capacity_hint)
                    for repo, jobs in queued.items():
                        stall.observed(repo, jobs)
                    # A full host skips queue reads, so a host full without a pool worker can hide queued jobs.
                    if queued or claims:
                        stall.cleared("host")
                    elif stalled:
                        stall.failed("host", "host has no capacity for any job and runs no pool worker")
                    healthy = selected - unavailable.keys()
                    waiting.difference_update(healthy)
                    waiting.update(observed)
                    for repo in healthy:
                        blocked.pop(repo, None)
                    blocked.update(stalled)
                    capacity_at = time.monotonic() + CAPACITY_RECHECK
                    scheduled.difference_update(selected)
                    for repo in selected:
                        awaiting_settlement.pop(repo, None)
                    for repo, reason in unavailable.items():
                        if isinstance(reason, AbsentRegistrations):
                            awaiting_settlement[repo] = reason.names
                        if reason == "not_installed":
                            waiting.discard(repo)
                            blocked.pop(repo, None)
                            stall.observed(repo, ())  # Deliberately unserved, not stalled.
                        else:
                            scheduled.add(repo)
                            stall.failed(repo, f"{repo}: {reason if isinstance(reason, str) else 'registrations absent'}")
                            if reason == "reader_rate_reserve":
                                retry_after.pop(repo, None)  # The shared balance deadline is authoritative.
                            elif reason in TRANSIENT_REASONS:
                                retry_after[repo] = time.monotonic() + TRANSIENT_RETRY
                            else:
                                retry_after[repo] = time.monotonic() + UNKNOWN_RETRY
                    if retry:
                        limited_until = time.monotonic() + max(1, retry - time.time())
                        scheduled.update(selected)
                stall.cleared("")
        except OBSERVATION_ERRORS as exc:
            reason = str(exc) if isinstance(exc, (ReaderError, Unknown)) else "host or queue state unknown"
            print(reason, file=sys.stderr, flush=True)
            stall.failed("", reason)
            stall.check()
            scheduled.update(selected)
            time.sleep(UNKNOWN_RETRY)
            continue
        stall.check()
        time.sleep(1)


def status():
    claims = read_claims()
    units, guests = inventory(claims)
    charged = [n for n in claims if not finished(n, units, guests)]
    print(json.dumps({"charged": charged, "units": units, "guests": sorted(guests)}))
    return int(bool(charged))


def main():
    os.umask(0o077)
    args = sys.argv[2:] if DEPLOY else sys.argv[1:]
    require(len(args) == 1 and args[0] in {"serve", "once", "status", "drain", "ready"},
            "usage: ci-fresh-pool.py [--deploy] {serve|once|status|drain|ready}")
    action = args[0]
    if action == "ready":
        roster = read_roster()
        reader = QueueReader(CONFIG, deploy=DEPLOY)
        repo = sys.stdin.read(256).strip()
        require(repo in roster, "repository is not enrolled")
        gh = shutil.which("gh")
        require(gh and subprocess.run([gh, "--version"], capture_output=True).returncode == 0,
                "gh is unavailable; the job worker needs it to list runners")
        selected, missing, _ = queue_access(reader, roster, [repo])
        require(not missing, "repository queue read unavailable")
        _, unavailable, *_ = demand(reader, selected)
        require(not unavailable, "repository queue read unavailable")
        grant = github(admin_token(CONFIG, repo), f"/repos/{repo}/actions/runners/registration-token", {})
        require(isinstance(grant["token"], str) and re.fullmatch("[!-~]{1,8192}", grant["token"])
                and 0 < timestamp(grant["expires_at"]) - time.time() <= 3660,
                "invalid runner registration grant")
        print(f"{repo} ready")
        return 0
    JOBS.mkdir(parents=True, exist_ok=True)
    fsync_dir(JOBS.parent)
    fsync_dir(JOBS.parent.parent)
    if action == "status":
        return status()
    with (STATE / "dispatcher.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if action == "drain":
            claims = read_claims()
            units, guests = inventory(claims)
            for name in claims:
                (JOBS / name / "withdraw").touch()
            reconcile(claims, units, guests)
            return status()
        roster = read_roster()
        reader = QueueReader(CONFIG, deploy=DEPLOY)
        if action == "once":
            claims, units, _ = reconcile_host(roster)
            scan(reader, roster, roster, claims, units)
            return 0
        serve(reader, roster, StallAlarm(CONFIG / "stall-alert"))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except OBSERVATION_ERRORS as exc:
        print(exc if isinstance(exc, (ReaderError, Unknown)) else "host or queue state unknown",
              file=sys.stderr)
        sys.exit(2)
