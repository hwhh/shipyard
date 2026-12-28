#!/usr/bin/env bash
# Exercise the installed CLI against process-boundary fixtures for GitHub, Incus and systemd.
set -euo pipefail
cd "$(dirname "$0")/.."
# Pass a locally built ci-build-worker to send deliveries through its HTTP entry point.
python3 - "${1:-}" <<'PY'
from contextlib import contextmanager
import hashlib
import hmac
import http.client
import fcntl
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from datetime import datetime, timedelta, timezone

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp).resolve()
    lib, cfg, bin = (root / name for name in ("release", "cfg", "bin"))
    wakes = root / "wakes"
    for path in (lib, cfg, bin, wakes):
        path.mkdir(mode=0o700)
    pool = lib / "ci-fresh-pool.py"
    for name in ("ci-fresh-pool.py", "ci_fresh_reader.py", "ci-fresh-job.sh"):
        shutil.copy2(Path("scripts") / name, lib / name)
    a, b = "hwhh/alpha", "hwhh/beta"
    for repo in (a, b):
        (wakes / repo.split("/")[1]).touch()
    (lib / "ci-fresh-repos.json").write_text(json.dumps([a, b]))
    (lib / "ci-deploy-repos.json").write_text(json.dumps([a, b]))
    (cfg / "queue-app.json").write_text(json.dumps({"client_id": "1234", "installation_id": 2}))
    subprocess.run(["openssl", "genrsa", "-out", str(cfg / "queue-app.pem"), "2048"],
                   check=True, capture_output=True)
    (cfg / "queue-app.pem").chmod(0o600)

    env = {**os.environ, "PATH": str(bin) + os.pathsep + os.environ["PATH"], "T": str(root),
           "FRESH_WAKE_DIR": str(wakes), "FRESH_CFG_DIR": str(cfg), "XDG_STATE_HOME": str(root / "state")}
    store = root / "fixture.json"
    jobs = root / "state/shipyard-fresh-pool/jobs"
    expires = (datetime.now(timezone.utc) + timedelta(minutes=45)).isoformat()
    state = {"repos": [a, b], "expires": expires, "remaining": 4999, "admin": True,
             "queue": [], "unavailable": {}, "calls": [], "units": {}, "guests": [],
             "runners": {}, "mem_gib": 11, "disk_gib": 100, "refuse_launch": False}
    boundary = bin / "fixture"
    boundary.write_text('''#!/usr/bin/env python3
import fcntl, json, os, sys
from pathlib import Path

sfile = Path(__file__).resolve().parents[1] / "fixture.json"
lock = sfile.with_suffix(".lock").open("a")
fcntl.flock(lock, fcntl.LOCK_EX)
s = json.loads(sfile.read_text())
name = Path(sys.argv[0]).name
args = sys.argv[1:]
s["calls"].append([name, args[-1]] if name == "curl" else [name, *args])
sfile.write_text(json.dumps(s))
gb = 1024**3

def answer(value, status=None, retry="", remaining="", reset=""):
    print(json.dumps(value))
    if name == "curl":
        code = status or ("201" if "--data-binary" in args else "200")
        if "%header{retry-after}" in args[args.index("--write-out")+1]:
            code += "\\t".join(("", str(retry), str(remaining), str(reset)))
        sys.stdout.write(code)
    sys.exit(0)

if name == "free" and args == ["-b"]:
    if s.pop("release_guest_memory", False):
        usage = s["guests"][0]["state"]["memory"].pop("usage")
        s["mem_gib"] += usage // gb
        sfile.write_text(json.dumps(s))
    if s.get("expire_during_capacity") and any(c[0] == "ci-build-worker" for c in s["calls"]):
        (sfile.parent / "clock" / "advance").write_text("180")
    available = "" if s["mem_gib"] is None else s["mem_gib"]*gb
    print("Mem:", int(30.5*gb), 0, available or 0, 0, 0, available)
elif name == "df" and args == ["-B1", "--output=avail", "/"]:
    print("Avail", s["disk_gib"]*gb, sep="\\n")
elif name == "gh" and args == ["--version"]:
    sys.exit(127 if s.get("gh_broken") else 0)
elif name == "nproc" and not args:
    print(s.get("cpus", 20))
elif name == "lscpu" and args == ["-p=CPU,CORE", "--online"]:
    print("# CPU,Core")
    for row in s.get("online", [f"{i},{i}" for i in range(s.get("cpus", 20))]):
        print(row)
elif name == "incus" and args == ["list", "--format", "json"]:
    if s.pop("allocate_guest_memory", False):
        s["guests"][0]["state"]["memory"]["usage"] = 6 * gb
        s["mem_gib"] -= 6
        sfile.write_text(json.dumps(s))
    answer(s["guests"])
elif name == "incus" and args == ["query", "/1.0/storage-pools/ci/resources"]:
    answer({"space": {"total": 154*gb, "used": 50*gb}})
elif name == "systemctl" and args[:-1] == ["--user","list-units","--all","--output=json","--"]:
    assert args[-1] == ("shipyard-deploy-pool-*.service" if s.get("deploy") else "shipyard-fresh-pool-*.service")
    answer([{"unit": "shipyard-"+n+".service", "load": "loaded", "active": v} for n,v in s["units"].items()])
elif name == "systemd-run":
    assert "--property=NoNewPrivileges=yes" in args and "--property=PrivateTmp=yes" in args
    scratch = "shipyard-" + Path(args[-1]).name
    runtime = Path(os.environ.get("XDG_RUNTIME_DIR", f"/run/user/{os.getuid()}"))
    assert f"--property=RuntimeDirectory={scratch}" in args and "--property=RuntimeDirectoryMode=0700" in args
    assert f"--setenv=TMPDIR={runtime / scratch}" in args
    assert "--setenv=FRESH_CFG_DIR=" + os.environ["FRESH_CFG_DIR"] in args
    args = [arg for arg in args if not arg.startswith(("--property=", "--setenv="))]
    assert args[:3] == ["--user","--collect","--unit"]
    claim = Path(args[6])
    assert args[3] == "shipyard-" + claim.name + ".service" and claim.name not in s["units"]
    assert args[4] == str(Path(os.environ["T"]) / "release/ci-fresh-job.sh")
    assert args[5] in ("run","recover") and json.loads((claim/"claim.json").read_text())["name"] == claim.name
    if s["refuse_launch"]:
        sys.exit(1)
    s["units"][claim.name] = "active"
    if "memory_after_launch" in s:
        s["mem_gib"] = s.pop("memory_after_launch")
    if "disk_after_launch" in s:
        s["disk_gib"] = s.pop("disk_after_launch")
    sfile.write_text(json.dumps(s))
elif name == "ci-build-worker" and args[0] == ("deploy-demand" if s.get("deploy") else "review-demand"):
    assert args[1] == "--empty-run-etags"
    request = json.load(sys.stdin)
    assert request["token"] == "fixture-reader"
    repos = args[2:]
    assert all(r in s["repos"] for r in repos)
    assert set(request["empty_run_etags"]).issubset(repos)
    s.setdefault("etag_inputs", []).append(request["empty_run_etags"])
    sfile.write_text(json.dumps(s))
    missing = {r:v for r,v in s["unavailable"].items() if r in repos}
    snapshot = {"unavailable": missing, "jobs": [j for j in s["queue"] if j["repository"] in repos and j["repository"] not in missing]}
    snapshot["empty_run_etags"] = {r:{"waiting": '"fixture-empty"'} for r in repos if r not in missing}
    if s.get("retry_at"):
        snapshot["retry_at"] = s["retry_at"]
    if s.pop("hold_read", False):
        import time
        sfile.write_text(json.dumps(s))
        lock.close()
        sfile.with_suffix(".reading").touch()
        for _ in range(100):
            if sfile.with_suffix(".release").exists():
                break
            time.sleep(.05)
        else:
            sys.exit(92)
    print(json.dumps(snapshot))
    sys.exit(int(len(missing) == len(repos)))
elif name == "curl":
    assert args[-1].startswith("https://api.github.com/")
    route = args[-1].removeprefix("https://api.github.com")
    auth = sys.stdin.read()
    assert auth.startswith("Authorization: Bearer ") and args[args.index("--header")+1] == "@-"
    token = auth.removeprefix("Authorization: Bearer ").rstrip("\\n")
    assert token and all(token not in arg for arg in args)
    requested = {"actions":"read", "contents":"read"} if s.get("deploy") else {"actions":"read"}
    perms = {**requested, "metadata":"read"}
    admin = {"administration":"write"}
    if route == "/app/installations/2":
        assert token.count(".") == 2
        answer({"id":2,"account":{"login":"hwhh"},"suspended_at":None,"repository_selection":"selected",
                "permissions":{**perms, **admin}})
    if route == "/app/installations/2/access_tokens":
        assert token.count(".") == 2
        body = json.loads(args[args.index("--data-binary")+1])
        if body == {"permissions":requested}:
            answer({"token":"fixture-reader","expires_at":s["expires"],"permissions":perms})
        repo, = ("hwhh/" + name for name in body.pop("repositories"))
        assert body == {"permissions":admin} and repo in s["repos"]
        if not s["admin"]:
            answer({"message":"Resource not accessible by integration"}, "422")
        answer({"token":"fixture-jit-" + repo,"expires_at":s["expires"],"permissions":{**admin, "metadata":"read"},
                "repositories":[{"full_name":s.get("granted", repo),"private":True}]})
    if route == "/installation/repositories?per_page=100":
        assert token == "fixture-reader"
        installed = s.get("installed", s["repos"])
        answer({"repositories":[{"full_name":r,"private":True} for r in installed],"total_count":len(installed)})
    if route == "/rate_limit":
        assert token == "fixture-reader"
        if s.get("balance_retry"):
            answer({}, "429", retry=s["balance_retry"])
        answer({"resources":{"core":{"remaining":s["remaining"], "reset":s.get("reset",2000000000)}}})
    # Runner administration uses only a token minted for the route's own repository.
    repo = token.removeprefix("fixture-jit-")
    assert token.startswith("fixture-jit-") and repo in s["repos"]
    if route == f"/repos/{repo}/actions/runners/registration-token":
        assert json.loads(args[args.index("--data-binary")+1]) == {}
        answer({"token":"fixture-registration","expires_at":s["expires"]})
    if route == f"/repos/{repo}/actions/runners?per_page=100&page=1":
        rows=s["runners"].get(repo,[])
        answer({"runners":rows,"total_count":len(rows)})
    sys.exit(90)
else:
    sys.exit(91)
''')
    boundary.chmod(0o755)
    for name in ("free", "df", "nproc", "lscpu", "incus", "systemd-run", "systemctl", "curl", "gh"):
        (bin / name).symlink_to(boundary)
    (lib / "ci-build-worker").symlink_to(boundary)

    def call(cmd="once", stdin="", code=0, *, deploy=False):
        store.write_text(json.dumps(state))
        args = ["--deploy", cmd] if deploy else [cmd]
        res = subprocess.run([sys.executable, str(pool), *args], env=env, input=stdin, text=True,
                             capture_output=True, timeout=15)
        assert res.returncode == code, (cmd, res.returncode, res.stderr)
        assert "fixture-reader" not in res.stderr + res.stdout and "fixture-jit" not in res.stderr + res.stdout
        state.clear()
        state.update(json.loads(store.read_text()))
        return res.stdout

    def job(repo, jid):
        return {"repository": repo, "job_id": jid, "run_id": 100, "attempt": 1,
                "created_at": f"2026-01-01T00:00:{jid:02}Z"}

    def claims():
        return {json.loads((p / "claim.json").read_text())["job_id"]: p for p in jobs.iterdir()}

    def launches():
        return [c[-2:] for c in state["calls"] if c[0] == "systemd-run"]

    def complete(path, current=state):
        current["units"].pop(path.name, None)
        (path / "done").touch()
        for repo in current["runners"]:
            current["runners"][repo] = [r for r in current["runners"][repo] if r["name"] != path.name]

    # Both hosts can serve the same repo while owning different runner namespaces.
    release_job = {**job(a,9), "runner_label":"ci-deploy-vm-02"}
    state.update(queue=[release_job])
    call(code=2)
    assert not claims()
    state.update(deploy=True, queue=[job(a,9)])
    call(code=2, deploy=True)
    state.update(queue=[release_job], mem_gib=6, cpus=4,
                 runners={a:[{"id":100,"name":"fresh-pool-88-abcdef","status":"online","busy":True}]})
    call(deploy=True)
    release_dir = root / "state/shipyard-deploy-pool/jobs"
    assert not list(release_dir.iterdir()), "4 GiB VM would consume the host's 3 GiB reserve"
    state.update(mem_gib=7, cpus=1)
    call(deploy=True)
    assert not list(release_dir.iterdir()), "deploy CPUs are not overcommitted"
    state["cpus"] = 4
    call(deploy=True)
    deployment, = release_dir.iterdir()
    assert deployment.name.startswith("deploy-pool-9-") and not claims()
    complete(deployment)
    call("drain", deploy=True)
    assert not list(release_dir.iterdir())
    state.pop("deploy")
    state.update(queue=[], calls=[], runners={}, mem_gib=7, cpus=32)

    assert a in call("ready", a + "\n")
    call("ready", a + ";touch /tmp/oops\n", 2)
    state["admin"] = False
    call("ready", a, 2)
    state["admin"] = True
    state.update(granted=b, calls=[])  # A token for another repository is refused before any runner call.
    call("ready", a, 2)
    assert not any("/actions/runners" in c[-1] for c in state["calls"] if c[0] == "curl")
    state.update(granted=None, calls=[])  # A malformed grant is unavailable state, not a dispatcher crash.
    call("ready", a, 2)
    state.pop("granted")
    (cfg / "queue-app.pem").chmod(0o640)
    call("ready", a, 2)
    (cfg / "queue-app.pem").chmod(0o600)
    state["gh_broken"] = True
    call("ready", a + "\n", 2)
    state.pop("gh_broken")

    # Two siblings receive disjoint CPUs before either guest boots, even with gaps in the host IDs.
    online = ["17,10", "0,3", "2,3", "4,7", "7,7", "9,9", "11,10", "12,9"]
    state.update(mem_gib=11, online=online, queue=[job(a,10), job(a,11), job(b,20)])
    call()
    first, second = (claims()[n] for n in (10,11))
    assert len(claims()) == len(launches()) == 2
    first_claim = json.loads((first / "claim.json").read_text())
    second_claim = json.loads((second / "claim.json").read_text())
    assert first_claim["cpu_ids"] == [0,4,9,11] and second_claim["cpu_ids"] == [2,7,12,17]
    assert first_claim["memory_gib"] == second_claim["memory_gib"] == 4
    call()  # a new CLI process must attach to the two live units
    assert len(launches()) == 2
    assert len(json.loads(call("status", code=1))["charged"]) == 2

    # GitHub can take another sibling. Losing the selected job does not invalidate its repo reservation.
    (first / "runner-id").write_text("123")
    state["runners"][a] = [{"id":123, "name":first.name, "busy":True, "status":"online"}]
    state["queue"] = [job(a,12), job(b,20)]
    complete(first)
    call()
    assert set(claims()) == {11,20} and not (second / "withdraw").exists()
    remote = claims()[20]
    assert json.loads((remote / "claim.json").read_text())["cpu_ids"] == first_claim["cpu_ids"]
    assert json.loads((second / "claim.json").read_text()) == second_claim
    state.pop("online")
    assert len(launches()) == 3

    # An inaccessible repo, or a missing positive runner identity, cannot cause idle withdrawal.
    state["queue"] = []
    state["unavailable"] = {a:"actions_lookup_failed"}
    call()
    assert not (second / "withdraw").exists()
    assert (remote / "withdraw").is_file()
    state["unavailable"] = {}
    (second / "runner-id").write_text("124")
    call()
    assert not (second / "withdraw").exists()
    state["runners"][a] = [{"id":124,"name":second.name,"busy":True,"status":"online"}]
    call()
    assert not (second / "withdraw").exists()
    state["runners"][a][0]["busy"] = False
    call()
    assert (second / "withdraw").is_file()

    # Lost manager/worker outcomes stay charged; recovery uses the same identity only after absence.
    state["units"][second.name] = "unexpected"
    call(code=2)
    state["units"][second.name] = "failed"
    call()
    del state["units"][second.name]
    fd = os.open(second, os.O_RDONLY)
    fcntl.flock(fd, fcntl.LOCK_EX)
    call()
    os.close(fd)
    assert len(launches()) == 3
    call()
    assert launches()[-1] == ["recover",str(second)] and len(launches()) == 4
    complete(second)
    complete(remote)
    call()
    assert json.loads(call("status"))["charged"] == []

    # Negative headroom, low rate budget and orphan infrastructure cannot produce a new worker.
    state["queue"] = [job(a,30)]
    state["mem_gib"] = 2
    call()
    assert not claims()
    state["mem_gib"] = 31  # Exceeds the physical total.
    call(code=2)
    state["mem_gib"] = None  # Short free output cannot establish availability.
    call(code=2)
    state["mem_gib"],state["disk_gib"] = 9,5
    call()
    seen = sum(c[0]=="ci-build-worker" for c in state["calls"])
    state["remaining"],state["disk_gib"] = 115,100
    call()
    assert seen == sum(c[0]=="ci-build-worker" for c in state["calls"])
    state["remaining"] = 5000
    state["guests"] = [{"name":"fresh-orphan","status":"Running","config":{}}]
    call(code=2)
    state["guests"] = []
    state["units"] = {"fresh-pool-999-abcdef":"active"}
    call("status", code=2)
    assert not claims() and len(launches()) == 4

    # A healthy repo progresses while another queue is unavailable. An ambiguous start is charged once.
    state["units"],state["unavailable"],state["refuse_launch"] = {},{b:"actions_lookup_failed"},True
    call()
    last = claims()[30]
    assert len(launches()) == 5 and not state["units"]
    state["refuse_launch"] = False
    call()
    assert len(launches()) == 6 and launches()[-1] == ["recover",str(last)]
    # This runner has already picked a sibling. Its original demand is still unassigned in the
    # subsequent queue observation and must beat beta's newer job for the second vacancy.
    complete(last)
    state["queue"] = [{**job(a,30), "runner_label":"ci-fresh-vm"}]
    call()
    busy = claims()[30]
    (busy / "runner-id").write_text("125")
    state["runners"][a] = [{"id":125,"name":busy.name,"busy":True,"status":"online"}]
    state["guests"] = [{"name":busy.name,"status":"Running","config":{"user.shipyard.repository":a},
                        "state":{"memory":{"usage":6*1024**3},"disk":{"root":{"usage":24*1024**3}}}}]
    state["queue"],state["unavailable"] = [{**job(a,30), "runner_label":"ci-fresh-vm"},{**job(b,40), "runner_label":"ci-fresh-vm"}],{}
    # The running guest releases its 6 GiB after Incus lists it and before free reads the host.
    state.update(mem_gib=3, disk_gib=26, release_guest_memory=True)
    before = len(launches())
    call()
    assert state["mem_gib"] == 9
    assert len(launches()) == before, "9 GiB available covers one outstanding VM claim (6) and headroom (3)"
    # Even if free reported 9 GiB and Incus reported 6 GiB usage (e.g. guest committed RAM between samples),
    # guest usage is not added back to MemAvailable so admission is still withheld.
    state["guests"] = [{"name":busy.name,"status":"Running","config":{"user.shipyard.repository":a},
                        "state":{"memory":{"usage":6*1024**3},"disk":{"root":{"usage":24*1024**3}}}}]
    state.update(mem_gib=9, disk_gib=26)
    call()
    assert len(launches()) == before, "guest allocation between samples must not over-admit"
    # Same guard when allocation happens during the sample window itself.
    state["guests"][0]["state"]["memory"]["usage"] = 0
    state.update(mem_gib=9, disk_gib=26, allocate_guest_memory=True)
    call()
    assert state["mem_gib"] == 3
    assert len(launches()) == before, "in-flight guest allocation must not over-admit"
    # 15 GiB available covers two 6 GiB VM claims and 3 GiB of headroom; disk credit caps at 24 GiB for VMs.
    state["mem_gib"] = 15
    call()
    names = [p for p in jobs.iterdir()]
    assert len(names) == 2 and all(json.loads((p/"claim.json").read_text())["job_id"] == 30 for p in names)
    # Transitional Incus states (Starting/Stopping/Aborting) are valid and do not stall the pool.
    for transitional in ("Stopping", "Starting", "Aborting"):
        state["guests"][0]["status"] = transitional
        call()
        assert len(launches()) == before + 1
    state["guests"][0]["status"] = "Error"
    call(code=2)
    state["guests"][0]["status"] = "Running"
    # Paused with healthy jobs, drain only requests withdrawal. It can also recover without admissions.
    before = len(launches())
    call("drain", code=1)
    assert all((p/"withdraw").exists() for p in names) and len(launches()) == before
    state["guests"] = []
    for path in names:
        complete(path)
    call("drain")
    assert not claims() and len(launches()) == before
    # A fresh container needs four distinct online CPUs and 4 GiB above the host reserve.
    state.update(mem_gib=6, disk_gib=100, queue=[job(a,11), job(a,12)])
    call()
    assert not claims()
    state.update(mem_gib=7, online=["0,1", "2,1", "4,2"])
    call()
    assert not claims()
    for bad in ([], ["4,1", "04,2"], ["6"], ["6,"], ["6,-1"], ["bad,1"], ["6,1,2"]):
        state["online"] = ["0,1", "2,1", "4,1", "5,1"] + bad if bad else []
        call(code=2)
        assert not claims()
    state["online"] = ["0,1", "2,1", "4,1", "5,1"]
    call()
    assert set(claims()) == {11}
    claim_file = claims()[11] / "claim.json"
    valid = json.loads(claim_file.read_text())
    assert valid["cpu_ids"] == [0,2,4,5]
    state.pop("online")
    for bad in ({"cpu_ids": [0, 1, 2, 2]}, {"cpu_ids": [0, 1, 2, True]}, {"memory_gib": 5},
                {"memory_gib": 6, "cpu_ids": None}, {"cpus": 8, "cpu_ids": list(range(8))}):
        claim_file.write_text(json.dumps({**valid, **bad}))
        call(code=2)
    claim_file.write_text(json.dumps(valid))
    complete(claims()[11])
    call("drain")
    # An idle container registration cannot take a Docker job in the same repo.
    state.update(unavailable={}, cpus=10, mem_gib=15, disk_gib=36, queue=[job(a,10)])
    call()
    container = claims()[10]
    state["queue"] = [{**job(a,11), "runner_label":"ci-fresh-vm"}]
    call()
    assert (container / "withdraw").exists() and set(claims()) == {10,11}
    assert json.loads((claims()[11] / "claim.json").read_text())["runner_label"] == "ci-fresh-vm"
    state["queue"] = [{**job(a,12), "runner_label":"unrecognised"}]
    call(code=2)
    state["queue"] = []
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    # Only enough disk for the second (container) job. No heavy reservation is issued.
    state.update(disk_gib=18, queue=[{**job(a,10), "runner_label":"ci-fresh-vm"},job(a,11)])
    call()
    assert set(claims()) == {11}
    complete(claims()[11])
    call("drain")
    state.update(disk_gib=100, cpus=32)
    # GitHub assigned a sibling to the first VM, leaving its older prompt queued.
    # Give the same repo's waiting container a turn when a single slot remains.
    vm = {**job(a,10), "runner_label":"ci-fresh-vm"}
    state.update(cpus=32, mem_gib=13, queue=[vm])
    call()
    active_vm = claims()[10]
    (active_vm / "runner-id").write_text("125")
    state["runners"][a] = [{"id":125, "name":active_vm.name, "busy":True, "status":"online"}]
    rival_vm = {**job(b,11), "runner_label":"ci-fresh-vm"}
    state["queue"] = [vm, rival_vm, job(a,12)]
    call()
    ids = sorted(json.loads((p/"claim.json").read_text())["job_id"] for p in jobs.iterdir())
    assert ids == [10,12], "a waiting class must get a turn when it fits"
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    # Disk fits another container (10 GiB) but not a VM (24 GiB): the waiting VM cannot take the turn.
    state.update(cpus=32, mem_gib=11, disk_gib=30, queue=[job(a,10)])
    call()
    busy_container = claims()[10]
    (busy_container / "runner-id").write_text("126")
    state["runners"][a] = [{"id":126, "name":busy_container.name, "busy":True, "status":"online"}]
    state["queue"] = [job(a,10), job(b,11), {**job(a,12), "runner_label":"ci-fresh-vm"}]
    call()
    ids = sorted(json.loads((p/"claim.json").read_text())["job_id"] for p in jobs.iterdir())
    assert ids == [10,10], "a waiting class that does not fit must not take the turn"
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    state["runners"][a] = []
    # A VM needs four vCPUs; host CPUs count twice for fresh guests, so one host CPU leaves no room.
    state.update(cpus=1, mem_gib=11, queue=[vm])
    call()
    assert not claims()
    # Developer jobs are admitted before Shipyard rollout jobs; a rollout marker never reaches claim.json.
    rollout = {"rollout": True}
    state.update(cpus=32, mem_gib=9, disk_gib=100, queue=[{**job(a,10), **rollout}, job(b,20)])
    call()
    assert set(claims()) == {20}, "one slot goes to the newer developer job"
    assert set(json.loads((claims()[20] / "claim.json").read_text())) == \
        {"repository","job_id","run_id","attempt","runner_label","name","cpus","memory_gib","cpu_ids"}
    complete(claims()[20])
    call("drain")
    state["queue"] = [{**job(a,10), **rollout}, {**job(b,20), **rollout}]
    call()
    assert set(claims()) == {10}, "rollout jobs keep creation order among themselves"
    complete(claims()[10])
    call("drain")
    state.update(mem_gib=11, queue=[{**job(a,10), **rollout}, job(b,20)])
    call()
    assert set(claims()) == {10,20}, "two slots admit both classes"
    assert "rollout" not in json.loads((claims()[10] / "claim.json").read_text())
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    state.update(mem_gib=9, queue=[job(a,10), job(b,20)])
    call()
    assert set(claims()) == {10}, "unmarked queues stay FIFO"
    complete(claims()[10])
    call("drain")
    for bad in ("true", 1, None):
        state["queue"] = [{**job(a,10), "rollout": bad}]
        call(code=2)
        assert not claims()
    # The class exchange never moves a rollout turn ahead of a developer turn.
    state.update(mem_gib=13, queue=[job(a,10)])
    call()
    active_fresh = claims()[10]
    (active_fresh / "runner-id").write_text("126")
    state["runners"][a] = [{"id":126, "name":active_fresh.name, "busy":True, "status":"online"}]
    state["queue"] = [{**job(a,11), "runner_label":"ci-fresh-vm", **rollout}, job(a,12)]
    call()
    assert set(claims()) == {10,12}, "a developer ci-fresh job beats an older rollout VM job"
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    state["runners"] = {}
    # A developer VM job skipped for disk is reconsidered once the next capacity read fits it.
    state.update(mem_gib=13, disk_gib=18, disk_after_launch=100,
                 queue=[{**job(a,10), "runner_label":"ci-fresh-vm"}, job(b,20), {**job(a,30), **rollout}])
    call()
    assert set(claims()) == {10,20}, "the developer VM job beats a rollout job once its label fits"
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    # Rollout jobs reserve host CPUs 1:1 and never overcommit, while developer jobs still time-share 2:1.
    state.update(cpus=8, mem_gib=21, disk_gib=100,
                 queue=[job(a,10), job(b,20), {**job(a,30), **rollout}, job(b,40)])
    call()
    assert set(claims()) == {10,20,40}, "developer jobs use 2:1 CPU overcommit while the rollout job waits for 1:1 physical CPU"
    placements = [json.loads((path / "claim.json").read_text())["cpu_ids"] for path in claims().values()]
    assert sorted(cpu for ids in placements for cpu in ids) == [0,0,1,1,2,2,3,3,4,5,6,7]
    for jid in (10, 20):
        complete(claims()[jid])
    active_dev = claims()[40]
    (active_dev / "runner-id").write_text("240")
    state["runners"][b] = [{"id": 240, "name": active_dev.name, "busy": True, "status": "online"}]
    state["queue"] = [{**job(a,30), **rollout}]
    call()
    assert set(claims()) == {30,40}, "once claimed CPUs drop below 1:1 physical CPUs, the rollout job admits"
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    state["runners"] = {}
    state["queue"] = [{**job(a,30), **rollout}, {**job(b,31), **rollout}, {**job(a,32), **rollout}]
    call()
    assert set(claims()) == {30,31}, "idle 8-CPU host caps concurrent rollout jobs at 1:1 physical CPUs (2 x 4)"
    state["queue"] = [{**job(a,30), **rollout}, {**job(b,31), **rollout}, {**job(a,32), **rollout}, job(b,33)]
    for path in claims().values():
        rid = 200 + json.loads((path / "claim.json").read_text())["job_id"]
        (path / "runner-id").write_text(str(rid))
        state["runners"].setdefault(json.loads((path / "claim.json").read_text())["repository"], []).append(
            {"id": rid, "name": path.name, "busy": True, "status": "online"})
    call()
    assert set(claims()) == {30,31,33}, "incoming developer job still admits immediately into 2:1 overcommit headroom"
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    state["runners"] = {}
    # Two old 4-CPU, 2 GiB claims leave exactly 4 GiB above the host reserve for one new worker.
    state.update(cpus=10, mem_gib=15, disk_gib=100, queue=[job(a,10), job(a,11)])
    call()
    old = [path / "claim.json" for path in claims().values()]
    for path in old:
        record = json.loads(path.read_text())
        del record["cpu_ids"]
        record["memory_gib"] = 2
        path.write_text(json.dumps(record))
    state.update(mem_gib=11, queue=state["queue"] + [job(b,20), job(b,21)])
    call()
    assert set(claims()) == {10,11,20}
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    # Two older claims cost sixteen vCPUs in total (ten host CPUs counted twice).
    state.update(cpus=10, mem_gib=21, disk_gib=100, queue=[job(a,10), job(a,11)])
    call()
    old = [path / "claim.json" for path in claims().values()]
    for path in old:
        record = json.loads(path.read_text())
        assert record.pop("cpus") == 4
        assert record.pop("memory_gib") == 4
        del record["cpu_ids"]
        path.write_text(json.dumps(record))
    state["queue"] += [job(b,20), job(b,21), job(b,22)]
    call()
    assert set(claims()) == {10,11,20}
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    # Pre-upgrade VM claims carried cpus 2 or no field and no memory_gib. They still load.
    state.update(cpus=32, mem_gib=21, disk_gib=100, queue=[{**job(a,10), "runner_label":"ci-fresh-vm"},
                                                          {**job(a,11), "runner_label":"ci-fresh-vm"}])
    call()
    for path, cpus in zip([p / "claim.json" for p in claims().values()], [2, None]):
        record = json.loads(path.read_text())
        record.pop("cpus")
        record.pop("memory_gib")
        if cpus:
            record["cpus"] = cpus
        path.write_text(json.dumps(record))
    state["queue"] = []
    call()
    assert set(claims()) == {10,11}
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    # Three live claims survive a dispatcher restart at their original charge.
    # Eight SMT pairs and four single-thread cores, with the siblings listed together.
    topology = [f"{i},{i//2}" for i in range(16)] + [f"{i},{i-8}" for i in range(16,20)]
    for charge, threshold in ((6,25), (4,19)):
        state.update(mem_gib=15, disk_gib=100, online=topology,
                     queue=[job(a,10),job(a,11),job(a,12),job(b,20),job(b,21)])
        state["memory_after_launch"] = 2
        call()
        assert set(claims()) == {10}  # Recheck live pressure between admissions in the same batch.
        state.update(mem_gib=15, online=topology[:4])
        call()
        assert set(claims()) == {10,11}  # Four vCPUs per guest, host CPUs counted twice.
        state["online"] = topology
        call()
        assert set(claims()) == {10,11,12}
        for path in claims().values():
            record = json.loads((path/"claim.json").read_text())
            record["memory_gib"] = charge
            (path/"claim.json").write_text(json.dumps(record))
        state["mem_gib"] = threshold-1
        call()
        assert set(claims()) == {10,11,12}
        state["mem_gib"] = threshold
        call()
        active = claims()
        assert set(active) == {10,11,12,20}
        fourth = json.loads((active[20]/"claim.json").read_text())
        assert fourth["memory_gib"] == 4
        assert fourth["cpu_ids"] == [16,17,18,19]
        state["mem_gib"] = 2
        call()
        assert claims() == active and all(not (p/"withdraw").exists() for p in active.values())
        print(f"capacity: three {charge} GiB claims, fourth admitted at {threshold} GiB")
        for path in jobs.iterdir():
            complete(path)
        call("drain")
    state.pop("online")
    # Drive the live dispatcher while its independent workers settle and the GitHub queue changes.
    state.update(queue=[job(a,10),job(a,11),job(a,12),job(b,20),job(a,30),job(b,32)],
                 calls=[], mem_gib=11)
    store.write_text(json.dumps(state))

    @contextmanager
    def live_state():
        with store.with_suffix(".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            current = json.loads(store.read_text())
            yield current
            store.write_text(json.dumps(current))

    # Import subprocess before advancing the service clock so fixture I/O keeps real timeouts.
    clock_dir = root / "clock"
    clock_dir.mkdir()
    offset = clock_dir / "advance"
    offset.write_text("0")
    (clock_dir / "sitecustomize.py").write_text(
        "import os, subprocess, sys, time\n"
        "if sys.argv[0].endswith('/ci-fresh-pool.py'):\n"
        "    from pathlib import Path\n"
        "    advance = Path(__file__).with_name('advance')\n"
        "    original = time.monotonic\n"
        "    time.monotonic = lambda: original() + float(advance.read_text())\n"
        "    if advance.with_name('fast-sleep').exists():\n"
        "        sleep = time.sleep\n"
        "        time.sleep = lambda seconds: sleep(min(seconds, 0.05))\n")
    env["PYTHONPATH"] = str(clock_dir)

    def advance(seconds):
        tmp = offset.with_suffix(".new")
        tmp.write_text(str(int(offset.read_text()) + seconds))
        tmp.replace(offset)

    def until(description, predicate):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            with live_state() as current:
                if predicate(current):
                    return
            time.sleep(0.05)
        raise AssertionError("serve timed out waiting for " + description)

    @contextmanager
    def serving(units=2, startup_call="ci-build-worker"):
        proc = subprocess.Popen([sys.executable, str(pool), "serve"], env=env, stderr=subprocess.PIPE, start_new_session=True)
        try:
            until("startup observation", lambda s: any(c[0] == startup_call for c in s["calls"]) and len(s["units"]) == units)
            yield
        finally:
            os.killpg(proc.pid, signal.SIGTERM)
            _, diagnostics = proc.communicate(timeout=5)
            assert b"fixture-reader" not in diagnostics and b"fixture-jit" not in diagnostics

    main_queue = list(state["queue"])
    # A worker finishes while a remote queue snapshot is in flight. Its slot
    # can serve that snapshot once the receipt, resources and lock all agree.
    for locked, expected in ((True, {8, 10}), (False, {8, 10, 11})):
        state.update(queue=[job(a, 8)], calls=[])
        call()
        worker = claims()[8]
        (worker / "runner-id").write_text("125")
        state["runners"][a] = [{"id": 125, "name": worker.name, "busy": True, "status": "online"}]
        state.update(queue=[job(a, 10), job(b, 11)], hold_read=True, calls=[])
        store.write_text(json.dumps(state))
        with subprocess.Popen([sys.executable, str(pool), "once"], env=env, stderr=subprocess.PIPE) as proc:
            until("delayed queue snapshot", lambda _: store.with_suffix(".reading").exists())
            fd = os.open(worker, os.O_RDONLY)
            try:
                if locked:
                    fcntl.flock(fd, fcntl.LOCK_EX)
                with live_state() as current:
                    complete(worker, current)
                store.with_suffix(".release").touch()
                _, diagnostics = proc.communicate(timeout=10)
                assert proc.returncode == 0, diagnostics
            finally:
                os.close(fd)
        state.clear()
        state.update(json.loads(store.read_text()))
        assert set(claims()) == expected, (locked, set(claims()))
        for path in jobs.iterdir():
            complete(path)
        call("drain")
        store.with_suffix(".reading").unlink()
        store.with_suffix(".release").unlink()
    state.update(queue=[job(a,10)], calls=[], expire_during_capacity=True)
    call()
    assert offset.read_text() == "180" and not claims(), "host probe crossed the queue deadline"
    state.pop("expire_during_capacity")
    state.update(queue=[{**job(a,10), "runner_label":"ci-fresh-vm"}], calls=[], mem_gib=9, disk_gib=18)
    store.write_text(json.dumps(state))
    with serving(0):
        for _ in range(2):
            with live_state() as current:
                count = sum(c[0] == "free" for c in current["calls"])
            advance(6)
            until("class-specific capacity check", lambda s: sum(c[0] == "free" for c in s["calls"]) > count)
        with live_state() as current:
            assert not claims() and sum(c[0] == "ci-build-worker" for c in current["calls"]) == 1
            current["disk_gib"] = 26
        advance(6)
        until("VM disk budget returned", lambda s: len(s["units"]) == 1)
    with live_state() as current:
        state.update(current)
    complete(claims()[10])
    call("drain")

    # A JIT registration can disappear before its worker finishes local cleanup.
    # Settling another claim must not grant an extra read or clear the missing runner's hold.
    prior = dict(state)
    # Keep a third slot free so the first scan includes beta, which has no worker.
    state.update(queue=[job(a,8), job(a,9)], mem_gib=21, cpus=16, disk_gib=100, calls=[], runners={})
    call()
    missing, other = claims()[8], claims()[9]
    (missing / "runner-id").write_text("108")
    (other / "runner-id").write_text("109")
    state.update(queue=[job(a,11)], hold_read=True, calls=[],
                 runners={a:[{"id":109, "name":other.name, "status":"online", "busy":True}]})
    store.write_text(json.dumps(state))
    with serving(2):
        # The runner inventory was read before this demand request. Release it with the other worker done.
        until("runner inventory preceding demand", lambda _: store.with_suffix(".reading").exists())
        with live_state() as current:
            complete(other, current)
        store.with_suffix(".release").touch()
        until("unrelated worker collected", lambda _: not other.exists())
        with live_state() as current:
            assert list(jobs.glob("fresh-pool-*")) == [missing] and sum(c[0] == "ci-build-worker" for c in current["calls"]) == 1
            complete(missing, current)
        until("same-repo successor after confirmed runner settlement", lambda s: len(s["units"]) == 1 and 11 in claims())
        with live_state() as current:
            assert [c[3:] for c in current["calls"] if c[0] == "ci-build-worker"] == [[a,b],[a]]
            state.update(current)
    complete(claims()[11])
    call("drain")
    store.with_suffix(".reading").unlink()
    store.with_suffix(".release").unlink()
    state.clear()
    state.update(prior)

    state.update(queue=main_queue, calls=[], mem_gib=11, disk_gib=100)
    store.write_text(json.dumps(state))

    with serving():
        first, second = (claims()[n] for n in (10,11))
        (first / "done").touch()
        with live_state() as current:
            # A new alpha sibling cannot jump beta after alpha's old job disappears.
            current["queue"] = [job(a,11),job(b,20),job(a,31),job(b,32)]
        until("worker collection check", lambda s: sum(c[0] == "systemctl" for c in s["calls"]) >= 3)
        with live_state() as current:
            assert len(current["units"]) == 2 and len(claims()) == 2
            assert sum(c[0] == "ci-build-worker" for c in current["calls"]) == 1
            current["units"].pop(first.name)
        settled = time.monotonic()
        until("verified beta admission", lambda s: any(n.startswith("fresh-pool-20-") for n in s["units"]))
        with live_state() as current:
            assert set(claims()) == {11,20} and len(current["units"]) == 2
            assert [c[3:] for c in current["calls"] if c[0] == "ci-build-worker"] == [[a,b],[a,b]]
            assert current["etag_inputs"][-2:] == [{}, {r:{"waiting": '"fixture-empty"'} for r in (a,b)}]
        print(f"serve: next verified job started {time.monotonic() - settled:.2f}s after collection, "
              "maximum two claims; one batch revalidated")

        # Finish the current batch before its jobs and worker capacity change together.
        until("capacity checked after beta admission", lambda s: s["calls"][-1][:2] == ["incus", "query"])
        # Alpha's remaining worker took a newer sibling. Its older job, still queued,
        # now outranks beta's next job despite already having prompted a launch.
        with live_state() as current:
            served = claims()[20]
            current["units"].pop(served.name)
            (served / "done").touch()
            (second / "runner-id").write_text("126")
            current["runners"][a] = [{"id":126,"name":second.name,"status":"online","busy":True}]
            current["queue"] = [job(a,11),job(b,32)]
        until("sibling assignment", lambda s: len(s["units"]) == 2)
        until("capacity checked after sibling assignment", lambda s: s["calls"][-1][:2] == ["incus", "query"])
        with live_state() as current:
            assert all(n.startswith("fresh-pool-11-") for n in current["units"]), current["units"]

        # Reaching the reader reserve while refreshing alpha must also pause the later beta job.
        rate_check = ["curl", "https://api.github.com/rate_limit"]
        with live_state() as current:
            reads = current["calls"].count(rate_check)
            current["remaining"] = 100
            current["units"].pop(second.name)
            current["runners"][a] = []
            (second / "done").touch()
        until("rate reserve check", lambda s: s["calls"].count(rate_check) > reads)
        (wakes / "beta").touch()
        def remote_calls(s):
            return [c for c in s["calls"] if c[0] in ("curl", "ci-build-worker")]
        time.sleep(1.1)  # Let the first low preflight reach the dispatcher.
        with live_state() as current:
            before = remote_calls(current)
        advance(30)
        time.sleep(1.1)
        with live_state() as current:
            assert remote_calls(current) == before
        advance(31)
        until("same-token minute balance", lambda s: s["calls"].count(rate_check) == reads + 2)
        with live_state() as current:
            assert remote_calls(current) == before + [rate_check] and set(claims()) == {11}
            current.update(remaining=4999, balance_retry="600")
        time.sleep(1.1)
        advance(61)
        until("balance endpoint throttle", lambda s: s["calls"].count(rate_check) == reads + 3)
        with live_state() as current:
            current.pop("balance_retry")
        time.sleep(1.1)
        advance(400)
        time.sleep(1.1)
        with live_state() as current:
            assert remote_calls(current) == before + [rate_check, rate_check] and set(claims()) == {11}
        advance(201)
        until("recovered rate reserve", lambda s: len(s["units"]) == 2)
        assert set(claims()) == {11,32}

    with live_state() as current:
        state.update(current)
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    state.update(queue=[job(a,10),job(b,11),job(a,12),job(b,20)], calls=[], remaining=5000)
    store.write_text(json.dumps(state))
    with serving():
        until("capacity checked after startup admissions", lambda s: s["calls"][-1][:2] == ["incus", "query"])
        first, second = claims()[10], claims()[11]
        with live_state() as current:
            complete(first, current)
            current["queue"] = [job(b,11),job(a,12),job(b,20)]
            current["unavailable"] = {a:"actions_lookup_failed"}
        until("healthy beta handoff", lambda s: any(n.startswith("fresh-pool-20-") for n in s["units"]))

        # Transient pagination races retry in 3s instead of the 30s unknown backoff.
        with live_state() as current:
            complete(second, current)
            current["queue"] = [job(a,12),job(b,20)]
            current["unavailable"] = {a:"actions_listing_incomplete"}
        until("prior beta claim retired", lambda _: not second.exists())
        advance(31)
        until("transient listing race scheduled", lambda s: any(c[0] == "ci-build-worker" and a in c[3:] for c in s["calls"][-2:]))
        with live_state() as current:
            current["unavailable"] = {}
        advance(4)
        until("recovered alpha handoff after transient race", lambda s: any(n.startswith("fresh-pool-12-") for n in s["units"]))

        # A worker reserved for the final job took a different sibling. Its job is still queued.
        with live_state() as current:
            alpha, beta = claims()[12], claims()[20]
            complete(alpha, current)
            (beta / "runner-id").write_text("127")
            current["runners"][b] = [{"id":127,"name":beta.name,"status":"online","busy":True}]
            current["queue"] = [job(b,20)]
        until("remaining beta job", lambda s: len(s["units"]) == 2)
        with live_state() as current:
            assert all(n.startswith("fresh-pool-20-") for n in current["units"])
            remaining = jobs / next(n for n in current["units"] if n != beta.name)
            complete(beta, current)
            (remaining / "runner-id").write_text("128")
            current["runners"][b] = [{"id":128,"name":remaining.name,"status":"online","busy":True}]
        until("last observed job after another sibling pickup", lambda s: len(s["units"]) == 2)
    with live_state() as current:
        state.update(current)
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    os.utime(wakes / "beta", (1, 1))
    state.update(queue=[], calls=[], mem_gib=2, runners={})
    store.write_text(json.dumps(state))

    def queries(current):
        return [c[3:] for c in current["calls"] if c[0] == "ci-build-worker"]

    hook_binary = sys.argv[1]
    hook_secret = os.urandom(32).hex().encode("ascii")

    def deliver(event, body):
        conn = http.client.HTTPConnection("127.0.0.1", 9831, timeout=3)
        try:
            signature = hmac.new(hook_secret, body, hashlib.sha256).hexdigest()
            conn.request("POST", "/github/workflow-job", body, {"X-GitHub-Event": event,
                         "X-Hub-Signature-256": "sha256=" + signature})
            assert conn.getresponse().status == 204
        finally:
            conn.close()

    @contextmanager
    def receiver():
        if not hook_binary:
            yield
            return
        (cfg / "installation-id").write_text("2")
        shutil.copy(lib / "ci-fresh-repos.json", cfg)
        (cfg / "hmac-secret").write_bytes(hook_secret)
        with subprocess.Popen([hook_binary, "review-webhook", str(cfg), str(wakes)],
                              env={**env, "CREDENTIALS_DIRECTORY": str(cfg),
                                   "SHIPYARD_WEBHOOK_ADDRESS": "127.0.0.1"}) as proc:
            try:
                for _ in range(50):
                    assert proc.poll() is None
                    try:
                        deliver("ping", b"{}")
                        break
                    except ConnectionRefusedError:
                        time.sleep(.05)
                else:
                    raise AssertionError("webhook receiver did not bind")
                yield
            finally:
                proc.terminate()

    def wake(repo, action="queued"):
        if hook_binary:
            deliver("workflow_job", json.dumps({"installation":{"id":2},
                    "repository":{"full_name":repo,"private":True},"action":action,
                    "workflow_job":{"id":7,"labels":["self-hosted","ci-fresh"]}}).encode())
        else:
            (wakes / repo.split("/")[1]).touch()

    with receiver(), serving(0, startup_call="free"):
        # Neither announced work nor a lost signal can use a worker while the
        # host is full. Recheck all deferred repos together when RAM returns.
        with live_state() as current:
            current["queue"] = [job(b,40)]
        wake(a)
        for _ in range(2):
            with live_state() as current:
                count = sum(c[0] == "free" for c in current["calls"])
            advance(6)
            until("local capacity check", lambda s: sum(c[0] == "free" for c in s["calls"]) > count)
        with live_state() as current:
            assert not claims() and not queries(current)
            current.update(mem_gib=9, queue=[job(b,40), job(a,42)])
        wake(a)
        advance(6)
        # Wait for the second candidate's capacity sample before releasing beta's slot.
        until("occupied slot checked after beta admission", lambda s:
              len(s["units"]) == 1 and s["calls"][-1][:2] == ["incus","query"])
        with live_state() as current:
            assert queries(current) == [[a,b]] and set(claims()) == {40}
            reads = len(queries(current))
            current.update(mem_gib=15, queue=[])
            complete(claims()[40], current)
        until("empty pool", lambda s: not claims() and len(queries(s)) > reads)
        with live_state() as current:
            current["queue"] = [job(b,41)]
        advance(3600)
        until("hourly recovery of a lost event", lambda s: len(s["units"]) == 1)
        with live_state() as current:
            assert set(claims()) == {41}
            current["queue"] = []
            complete(claims()[41], current)
        until("recovered job settled", lambda s: not claims() and queries(s)[-1] == [b])
        wake(a)
        until("targeted empty read", lambda s: queries(s)[-1] == [a])
        with live_state() as current:
            current["queue"] = [job(a,10)]
        until("REST visibility after early delivery", lambda s: len(s["units"]) == 1)
        # A second hint can precede a sibling's REST visibility while job 10 is
        # already visible. Capture its first read, then reveal job 12 without a hint.
        with live_state() as current:
            count = len(queries(current))
        wake(a)
        until("older sibling visible", lambda s: len(queries(s)) > count)
        with live_state() as current:
            current["queue"] = [job(a,10),job(a,12)]
        until("new sibling visible on reread", lambda s: len(s["units"]) == 2)
        assert set(claims()) == {10,12}
        # Duplicate / out-of-order wakes are hints. Cancellation comes from GitHub.
        wake(a, "completed")
        wake(a)
        with live_state() as current:
            current["queue"] = [job(a,10)]
        until("cancelled sibling withdrawn", lambda s: (claims()[12] / "withdraw").is_file())
        assert set(claims()) == {10,12}
        with live_state() as current:
            assert all(repos == [a] for repos in queries(current)[queries(current).index([a]):])

    with live_state() as current:
        state.update(current)
    for path in jobs.iterdir():
        complete(path)
    call("drain")
    for name in ("alpha", "beta"):
        os.utime(wakes / name, (1, 1))
    state.update(queue=[job(a,10),job(b,20)], mem_gib=9, calls=[], runners={})
    store.write_text(json.dumps(state))
    with receiver(), serving(1):
        worker = claims()[10]
        (worker / "runner-id").write_text("123")
        with live_state() as current:
            current["runners"][a] = [{"id":123,"name":worker.name,"busy":True,"status":"online"}]
            current["queue"] = [job(a,11),job(b,20)]
            remote = [c for c in current["calls"] if c[0] in ("curl", "ci-build-worker")]
        for _ in range(3):
            with live_state() as current:
                count = current["calls"].count(["free","-b"])
            wake(b)
            advance(6)
            until("beta wake while full", lambda s: s["calls"].count(["free","-b"]) > count)
        with live_state() as current:
            assert [c for c in current["calls"] if c[0] in ("curl", "ci-build-worker")] == remote
            current["mem_gib"] = None
            current["queue"] = [job(b,20)]
            current["runners"][a][0]["busy"] = False
        wake(a, "completed")
        until("idle cancellation despite unknown capacity", lambda s: (worker / "withdraw").is_file())
        with live_state() as current:
            assert set(claims()) == {10}
            complete(worker, current)
        until("local reap despite unknown capacity", lambda s: not claims())
    with live_state() as current:
        state.update(current)
    os.utime(wakes / "alpha", (1, 1))
    os.utime(wakes / "beta", (1, 1))
    state.update(queue=[], calls=[], installed=[a], mem_gib=15)
    store.write_text(json.dumps(state))
    with serving(0):
        with live_state() as current:
            assert queries(current) == [[a]]
            baseline = list(current["calls"])
        advance(125)
        time.sleep(1.2)
        with live_state() as current:
            assert current["calls"] == baseline, "absent install member must stay idle until reconciliation"
        target = root / "untrusted-target"
        (wakes / "alpha").unlink()
        (wakes / "alpha").symlink_to(target)
        target.write_text("irrelevant marker contents")
        time.sleep(1.2)
        with live_state() as current:
            assert current["calls"] == baseline, "dispatcher followed a symlink"
        (wakes / "alpha").unlink()
        (wakes / "alpha").touch()

    state.update(calls=[], unavailable={a:"actions_rate_limited"},
                 retry_at=(datetime.now(timezone.utc) + timedelta(hours=2)).isoformat())
    store.write_text(json.dumps(state))
    with serving(0):
        time.sleep(1.2)
        with live_state() as current:
            baseline = list(current["calls"])
        advance(3605)
        time.sleep(1.2)
        with live_state() as current:
            assert current["calls"] == baseline, "an hourly sweep shortened an explicit retry"
    # A known imminent reset permits recovery before the minute recheck.
    state.update(calls=[], unavailable={}, retry_at=None, remaining=100, reset=int(time.time())+12)
    store.write_text(json.dumps(state))
    with serving(0, startup_call="curl"):
        until("first balance before short reset", lambda s: s["calls"].count(rate_check) == 1)
        with live_state() as current:
            current["remaining"] = 4999
        time.sleep(1.1)
        advance(14)
        until("short reset discovery", lambda s: any(c[0] == "ci-build-worker" for c in s["calls"]))
        with live_state() as current:
            assert current["calls"].count(rate_check) == 2
    state.pop("reset")

    # The same installation token reaches its ordinary refresh margin during a
    # soft reserve. An early balance check cannot mint a replacement to escape it.
    near_expiry = datetime.now(timezone.utc) + timedelta(seconds=125)
    state.update(calls=[], unavailable={}, retry_at=None, remaining=100, expires=near_expiry.isoformat())
    store.write_text(json.dumps(state))
    with serving(0, startup_call="curl"):
        until("reserve on expiring bearer", lambda s: s["calls"].count(rate_check) == 1)
        time.sleep(max(0, near_expiry.timestamp() - 119 - time.time()))
        with live_state() as current:
            before = remote_calls(current)
            current["remaining"] = 4999
        advance(61)
        time.sleep(1.2)
        (wakes / "alpha").touch()
        advance(125)
        time.sleep(1.2)
        with live_state() as current:
            assert remote_calls(current) == before and not claims()
    state.update(calls=[], expires=expires, remaining=4999, unavailable={}, retry_at=None)
    store.write_text(json.dumps(state))
    with receiver():
        wake(a)
        with serving(0):
            with live_state() as current:
                assert not current["queue"] and not claims()
                current["queue"] = [job(a,41)]
            advance(6)
            until("pre-start hint REST visibility", lambda s: len(s["units"]) == 1)
            assert set(claims()) == {41}
    with live_state() as current:
        state.update(current)
    complete(claims()[41])
    state["queue"] = []
    call("drain")
    state.update(calls=[], hold_read=True)
    store.write_text(json.dumps(state))
    with receiver(), serving(0):
        until("in-flight discovery", lambda s: store.with_suffix(".reading").exists())
        with live_state() as current:
            current["queue"] = [job(a,10)]
        wake(a)
        store.with_suffix(".release").touch()
        until("delivery during scan", lambda s: len(s["units"]) == 1)
        assert set(claims()) == {10}
        # Expire a held snapshot while replacing its waiting job. Only a new
        # authoritative observation can create the second claim.
        store.with_suffix(".reading").unlink()
        store.with_suffix(".release").unlink()
        with live_state() as current:
            current.update(hold_read=True, queue=[job(a,10),job(a,41)])
        wake(a)
        until("held stale snapshot", lambda s: store.with_suffix(".reading").exists())
        with live_state() as current:
            current["queue"] = [job(a,10),job(a,42)]
        advance(122)
        store.with_suffix(".release").touch()
        time.sleep(1.2)
        assert set(claims()) == {10}
        advance(31)
        until("fresh observation after expiry", lambda s: len(s["units"]) == 2)
        assert set(claims()) == {10,42}

    # An hour without progress runs the owner's stall-alert hook once per stall, and again on recovery.
    with live_state() as current:
        state.clear()
        state.update(current)
    for path in jobs.iterdir():
        complete(path)
    state.update(queue=[], runners={}, guests=[])
    call("drain")
    alerts = root / "alerts"
    # Undecodable output and a child holding stdout open must neither stop serve nor delay it.
    (cfg / "stall-alert").write_text(f"#!/bin/sh\ncat >> '{alerts}'\nprintf '\\377'\n(sleep 60 &)\n")
    (cfg / "stall-alert").chmod(0o700)
    (clock_dir / "fast-sleep").touch()  # Skip the real 30-second retry waits.
    deploy_jobs = root / "state/shipyard-deploy-pool/jobs"

    @contextmanager
    def deploy_serving():
        state.update(deploy=True, calls=[])
        store.write_text(json.dumps(state))
        proc = subprocess.Popen([sys.executable, str(pool), "--deploy", "serve"], env=env,
                                stderr=subprocess.PIPE, start_new_session=True)
        try:
            yield
        finally:
            os.killpg(proc.pid, signal.SIGTERM)
            _, diagnostics = proc.communicate(timeout=5)
            assert b"fixture-reader" not in diagnostics and b"fixture-jit" not in diagnostics
            with live_state() as current:
                state.clear()
                state.update(current)

    def reads(n):
        return lambda s: sum(c[0] == "ci-build-worker" for c in s["calls"]) >= n

    def sent():
        return alerts.read_text().splitlines() if alerts.exists() else []

    # Healthy: an idle pool that keeps reading its empty queue stays quiet past the threshold.
    with deploy_serving():
        until("first read", reads(1))
        for n in (2, 3):
            advance(3600)
            until("idle read", reads(n))
    assert not sent()

    # The 2026-12-05 stall: the reader refuses an installation that can see a public repository.
    refused = ["curl", "https://api.github.com/installation/repositories?per_page=100"]
    state.update(installed=[a, b, "hwhh/public"])
    with deploy_serving():
        # A second refusal means the first one has started the stall.
        until("refused installation", lambda s: s["calls"].count(refused) > 1)
        advance(3500)
        until("retries under the threshold", lambda s: s["calls"].count(refused) > 3)
        assert not sent()
        advance(100)
        until("stall alert", lambda _: sent())
        with live_state() as current:
            current.pop("installed")
        until("recovery", lambda _: len(sent()) == 2)
    stall, recovery = sent()
    assert "stalled" in stall and "unexpected repositories" in stall and "recovered" in recovery

    # A full host skips queue reads. With no pool worker running, that alone is a stall.
    state.update(queue=[{**job(a, 9), "runner_label": "ci-deploy-vm-02"}], mem_gib=6, cpus=20)
    with deploy_serving():
        # A second capacity read means the first full-host scan has finished and started the stall.
        until("full host", lambda s: ["free", "-b"] in s["calls"])
        advance(30)
        until("second full-host read", lambda s: s["calls"].count(["free", "-b"]) > 1)
        advance(3600)
        until("capacity stall", lambda _: len(sent()) == 3)
        assert "no capacity" in sent()[2]
        # Its worker starts but never takes the job, which stays queued: a stall after another hour.
        with live_state() as current:
            current["mem_gib"] = 7
        advance(30)
        until("admission and recovery", lambda s: len(s["units"]) == 1 and len(sent()) == 4)
        advance(3600)
        until("queued job stall", lambda _: len(sent()) == 5)
        assert "job 9 is queued" in sent()[4]
    for path in deploy_jobs.iterdir():
        complete(path)
    call("drain", deploy=True)
    state.pop("deploy")

    # Box01 rereads an idle repository hourly. A job that started after its only sighting must not
    # make one failed hourly read look like an hour-old queued job.
    alerts.unlink()
    state.update(queue=[{**job(a, 50), "runner_label": "ci-fresh"}], mem_gib=15, disk_gib=100, calls=[])
    store.write_text(json.dumps(state))
    with serving(1):
        with live_state() as current:
            current.update(queue=[], unavailable={a: "actions_lookup_failed"})
        advance(3600)
        until("failed hourly read", lambda s: s["calls"].count(["ci-build-worker", "review-demand",
                                                                 "--empty-run-etags", a, b]) > 1)
        time.sleep(0.5)
        assert not sent()
    with live_state() as current:
        state.clear()
        state.update(current)
    for path in jobs.iterdir():
        complete(path)
    state.update(unavailable={})
    call("drain")
    print("ci-fresh-pool: stall alerts fire after an hour of no progress, recover, and stay quiet when healthy")
    print("ci-fresh-pool: queue order, two sibling grants, cancellation, restart, readiness and capacity passed")
PY
