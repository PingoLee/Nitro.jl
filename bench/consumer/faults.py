#!/usr/bin/env python3
"""Do external queues keep their promises when things fail? (#514)

One web process submits, cancels and submits again; one consumer process runs. Each round breaks something at a
random moment, puts it back, waits for the queues to empty, and compares the store with what was asked and with what the
jobs wrote as they ran. The driver is Python so that the two processes under test are the only Julia ones.

    python3 bench/consumer/faults.py --project <env> --db pg --container <name> --conninfo-env NITRO_PG_CONNINFO \
        --seed 1 --minutes 30
    python3 bench/consumer/faults.py --project <env> --db sqlite --seed 1 --minutes 10

- `<env>`: a Julia environment with Nitro, PormG and the drivers.
- `--container`: the PostgreSQL container, which must be disposable: it is restarted and paused, and its `nitro_task` is
  dropped. Its database and superuser are both named `nitro`. The conninfo comes from an environment variable, never
  from the command line.
- `--heartbeat` needs `consume!(…; heartbeat)` (#1231).
- The seed is printed, and `--seed S --first R --rounds 1` gives round R's schedule again. The machine's timing is not
  part of it, so a problem may need several tries.

The faults: SIGKILL and SIGTERM to the consumer, SIGKILL to the web, a restart of the database, a database that does not
answer for longer than the lease (a paused container; on SQLite, another writer that keeps the lock), and every
connection cut. Cancels and second submissions of a key happen in every round.

What a round checks:
- no accepted task is lost, and none is left PENDING or RUNNING under a live consumer;
- no task passes `max_attempts`, and no attempt runs twice;
- a `:fail` queue starts a task once at most. A drain is the exception, and is only counted: a SIGTERM hands every run
  back to its queue, whatever the policy, so a `:fail` task starts again;
- a task whose cancel was accepted does not end COMPLETED, and does not start afterwards;
- COMPLETED means that the job reached its end, CANCELLED that somebody asked, FAILED that its text says why;
- the consumer is the same process after the database comes back.
"""
import argparse, collections, json, os, random, re, signal, socket, sqlite3, subprocess, sys, tempfile, threading, time
import urllib.error, urllib.parse, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
MAX_ATTEMPTS = 2        # as in faults_app.jl

ap = argparse.ArgumentParser()
ap.add_argument("--project", required=True)
ap.add_argument("--db", choices=["pg", "sqlite"], required=True)
ap.add_argument("--container")
ap.add_argument("--conninfo-env", default="NITRO_PG_CONNINFO")
ap.add_argument("--driver", default="LibPQ")
ap.add_argument("--seed", type=int, default=int(time.time()))
ap.add_argument("--first", type=int, default=1)
ap.add_argument("--rounds", type=int, default=10**9)
ap.add_argument("--minutes", type=float, default=10)
ap.add_argument("--lease", type=float, default=6)
ap.add_argument("--heartbeat", type=float)
ap.add_argument("--faults", help="comma-separated: only these")
ap.add_argument("--keep", default=tempfile.mkdtemp(prefix="faults-"))
a = ap.parse_args()

os.makedirs(a.keep, exist_ok=True)
LOG = os.path.join(a.keep, "jobs.log")
open(LOG, "a").close()
SQLITE = os.path.join(a.keep, "tasks.sqlite")
with socket.socket() as s:
    s.bind(("127.0.0.1", 0))
    PORT = s.getsockname()[1]
ENV = dict(os.environ, FAULTS_LOG=LOG, FAULTS_LEASE=str(a.lease), PORMG_POSTGRES_DRIVER=a.driver,
           FAULTS_DB=os.environ[a.conninfo_env] if a.db == "pg" else SQLITE)
if a.heartbeat:
    ENV["FAULTS_HEARTBEAT"] = str(a.heartbeat)


def say(*words):
    print(time.strftime("%H:%M:%S"), *words, flush=True)


# -- The database, read without Julia --
def docker(*words):
    subprocess.run(["docker", *words], check=True, stdout=subprocess.DEVNULL)


def psql(sql):
    out = subprocess.run(["docker", "exec", a.container, "psql", "-U", "nitro", "-d", "nitro", "-AtqX", "-c", sql],
                         check=True, capture_output=True, text=True, timeout=30).stdout
    return out


def rows(ids):
    if a.db == "pg":
        quoted = ",".join("'" + i + "'" for i in ids)
        out = psql("SELECT json_build_object('id', id, 'status', status, 'attempt', attempt, 'error', error, 'result', result, "
                   "'args', job_args, 'completed', extract(epoch from completed_at), 'lease', extract(epoch from lease_expires_at)) "
                   f"FROM nitro_task WHERE id IN ({quoted})")
        found = [json.loads(line) for line in out.splitlines()]
    else:
        db = sqlite3.connect(SQLITE, timeout=30)
        db.row_factory = sqlite3.Row
        marks = ",".join("?" * len(ids))
        found = [dict(r) for r in db.execute(
            "SELECT id, status, attempt, error, result, job_args AS args, "
            "(julianday(completed_at) - 2440587.5) * 86400 AS completed, NULL AS lease "
            f"FROM nitro_task WHERE id IN ({marks})", ids)]
        db.close()
    for r in found:
        r["tag"] = json.loads(r["args"])["tag"]
    return {r["id"]: r for r in found}


# -- The two processes --
class Child:
    def __init__(self, role, threads):
        self.role, self.threads, self.p, self.starts = role, threads, None, 0

    def start(self):
        self.starts += 1
        self.log = os.path.join(a.keep, f"{self.role}-{self.starts}.log")
        with open(self.log, "w") as out:
            self.p = subprocess.Popen(["julia", "-O1", "--startup-file=no", f"--threads={self.threads}", f"--project={a.project}",
                                       os.path.join(HERE, "faults_app.jl"), self.role, str(PORT)], env=ENV, stdout=out, stderr=out)

    def alive(self):
        return self.p.poll() is None

    def ready(self):
        if self.role == "consumer":
            return "consumer started" in open(self.log).read()
        try:
            return urllib.request.urlopen(f"http://127.0.0.1:{PORT}/up", timeout=1).status == 200
        except OSError:
            return False

    def until_ready(self, seconds=120):
        """Starts it again if it ends before it is ready, as a supervisor does: a boot needs the database."""
        limit = time.time() + seconds
        while time.time() < limit:
            if self.p is None or not self.alive():
                self.start()
            if self.ready():
                return
            time.sleep(0.2)
        raise SystemExit(f"{self.role} was not ready in {seconds} s: {self.log}")


web, consumer = Child("web", "2,1"), Child("consumer", "3,2")


# -- One round --
class Round:
    def __init__(self, number):
        self.number = number
        self.rng = random.Random(f"{a.seed}/{number}")
        self.subs, self.cancels, self.lock = [], [], threading.Lock()
        self.problems, self.faults, self.terms = [], [], []

    def call(self, path, **query):
        url = f"http://127.0.0.1:{PORT}{path}?{urllib.parse.urlencode(query)}"
        try:
            with urllib.request.urlopen(urllib.request.Request(url, method="POST"), timeout=25) as r:
                return r.status, json.load(r)
        except urllib.error.HTTPError as e:
            return e.code, None
        except (OSError, ValueError):       # refused, reset, timed out or cut short: nothing is known
            return None, None

    def submit(self, key, queue, ms, kind):
        with self.lock:
            tag = f"r{self.number}-{len(self.subs)}"
            sub = dict(tag=tag, key=key, queue=queue, id=f"u::{key}", kind=kind, sent=time.time(), code=None)
            self.subs.append(sub)
        sub["code"], body = self.call("/submit", queue=queue, key=key, tag=tag, ms=ms, kind=kind)
        sub["answered"] = time.time()
        if sub["code"] == 202 and body["id"] != sub["id"]:
            self.problems.append(f"{tag}: the id is {body['id']}")

    def cancel(self, key):
        c = dict(id=f"u::{key}", sent=time.time())
        with self.lock:
            self.cancels.append(c)
        c["code"], body = self.call("/cancel", id=c["id"])
        c["answered"] = time.time()
        c["accepted"] = c["code"] == 200 and body is not None and "error" not in body and body.get("status") != "NOT_FOUND"

    def plan(self):
        """What happens, and when: all of it from the seed."""
        r, events = self.rng, []
        for i in range(r.randint(14, 26)):
            queue = r.choice(["requeue", "requeue", "fail"])
            key = f"r{self.number}-k{i}"
            at = r.uniform(0, 9)
            ms = r.choice([20, 200, 800, 2000, 4000])
            events.append((at, self.submit, (key, queue, ms, r.choice(["polls", "polls", "deaf", "computes"]))))
            # A long job is cancelled more often, and soon: most of those cancels find it running.
            if r.random() < (0.5 if ms >= 2000 else 0.2):
                events.append((at + r.uniform(0.3, 3), self.cancel, (key,)))
            for _ in range(r.choice([0, 0, 0, 1, 2])):
                events.append((at + r.uniform(0.0, 6), self.submit, (key, queue, r.choice([20, 500]), "polls")))
        names = ["kill-consumer", "term-consumer", "kill-web", "cut-connections", "restart-db", "silent-db"]
        if a.db == "sqlite":
            names = ["kill-consumer", "term-consumer", "kill-web", "silent-db"]
        if a.faults:
            names = a.faults.split(",")
        for name in r.sample(names, min(len(names), r.choice([1, 1, 2, 2, 3]))):
            events.append((r.uniform(0.5, 10), self.fault, (name, r.uniform(0, 2), r.uniform(1.2, 2.0))))
        return sorted(events, key=lambda e: e[0])

    def fault(self, name, pause, factor):
        self.faults.append(name)
        if name in ("kill-consumer", "term-consumer"):
            sent = time.time()
            consumer.p.send_signal(signal.SIGKILL if name == "kill-consumer" else signal.SIGTERM)
            try:
                consumer.p.wait(timeout=40)
            except subprocess.TimeoutExpired:
                self.problems.append("the consumer did not end within 40 s of SIGTERM")
                consumer.p.kill()
                consumer.p.wait()
            if name == "term-consumer":
                self.terms.append((sent, time.time()))
            time.sleep(pause)
            consumer.until_ready()
        elif name == "kill-web":
            web.p.kill()
            web.p.wait()
            time.sleep(pause)
            web.until_ready()
        elif name == "cut-connections":
            psql("SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname = 'nitro' AND pid <> pg_backend_pid()")
        elif name == "restart-db":
            docker("restart", "-t", "5", a.container)
        elif name == "silent-db" and a.db == "pg":
            docker("pause", a.container)
            time.sleep(a.lease * factor)
            docker("unpause", a.container)
        elif name == "silent-db":
            db = sqlite3.connect(SQLITE, timeout=30, isolation_level=None)
            db.execute("BEGIN IMMEDIATE")
            time.sleep(a.lease * factor)
            db.execute("ROLLBACK")
            db.close()

    def run(self):
        started, before = time.time(), consumer.p.pid
        threads, serial = [], threading.Lock()

        def perform(f, args):
            if f == self.fault:         # one fault at a time: two on one process would only hide each other
                with serial:
                    f(*args)
            else:
                f(*args)
        for at, f, args in self.plan():
            time.sleep(max(0, started + at - time.time()))
            t = threading.Thread(target=self.guarded, args=(perform, f, args))
            t.start()
            threads.append(t)
        for t in threads:
            t.join()
        settled = self.settle()
        if not {"kill-consumer", "term-consumer"} & set(self.faults) and (consumer.p.pid != before or not consumer.alive()):
            self.problems.append("the consumer ended by itself")
        self.check(settled)
        return time.time() - started

    def guarded(self, perform, f, args):
        try:
            perform(f, args)
        except Exception as e:
            self.problems.append(f"the harness failed in {f.__name__}{args}: {e!r}")

    def ids(self):
        return sorted({s["id"] for s in self.subs})

    def settle(self, seconds=90):
        limit = time.time() + seconds
        left = None
        while time.time() < limit:
            try:
                left = [r for r in rows(self.ids()).values() if r["status"] in ("PENDING", "RUNNING")]
                if not left:
                    time.sleep(0.3)      # what the last job writes after its record
                    return True
            except (subprocess.SubprocessError, sqlite3.Error):
                pass
            time.sleep(0.5)
        for r in left or []:
            self.problems.append(f"{r['tag']}: still {r['status']} after {seconds} s, attempt {r['attempt']}, lease {r['lease']}, now {time.time():.0f}")
        return False

    def check(self, settled):
        found = rows(self.ids())
        ran = collections.defaultdict(list)
        for line in open(LOG):
            w = line.split()
            if len(w) >= 4 and w[1].startswith(f"r{self.number}-"):
                ran[w[1]].append((w[0], int(w[2]), float(w[-1]), w[3] if len(w) > 4 else None))
        by_id = collections.defaultdict(list)
        for s in self.subs:
            by_id[s["id"]].append(s)
        for id_, subs in by_id.items():
            row, accepted = found.get(id_), [s for s in subs if s["code"] == 202]
            if row is None:
                if accepted:
                    self.problems.append(f"{id_}: accepted, and not in the store")
                continue
            queue = subs[0]["queue"]
            # The last accepted submission is the record, or joined one that was still live when it was sent.
            if accepted:
                last = max(accepted, key=lambda s: s["sent"])
                newer = [s["tag"] for s in subs if s["sent"] >= last["sent"]]
                if row["tag"] not in newer and row["completed"] and row["completed"] < last["sent"] - 1.5:
                    self.problems.append(f"{last['tag']}: accepted after {row['tag']} had ended, and never recorded")
            if row["attempt"] > MAX_ATTEMPTS:
                self.problems.append(f"{row['tag']}: attempt {row['attempt']}")
            asked = [c for c in self.cancels if c["id"] == id_]
            error = row["error"] or ""
            if row["status"] == "COMPLETED":
                tag, attempt = json.loads(row["result"]).split("/")
                if tag != row["tag"] or not any(e == "end" and n == int(attempt) for e, n, _, _ in ran[tag]):
                    self.problems.append(f"{row['tag']}: COMPLETED with the result of {tag}/{attempt}, which did not reach its end")
                sent = next(s["sent"] for s in subs if s["tag"] == row["tag"])
                if any(c.get("accepted") and c["sent"] > sent and not self.resubmitted(subs, row, c) for c in asked):
                    self.problems.append(f"{row['tag']}: COMPLETED, and its cancel was accepted")
            elif row["status"] == "CANCELLED" and not asked:
                self.problems.append(f"{row['tag']}: CANCELLED, and nobody asked: {error}")
            elif row["status"] == "FAILED":
                known = r"^Lease expired|^Handed back|could not be stored"
                if not re.search(known, error):
                    self.problems.append(f"{row['tag']}: FAILED with {error!r}")
                elif queue == "requeue" and row["attempt"] < MAX_ATTEMPTS and "could not be stored" not in error:
                    self.problems.append(f"{row['tag']}: FAILED on attempt {row['attempt']} of a :requeue queue: {error}")
                tally[f"FAILED ({queue}): {re.sub(r'[0-9]+', 'N', error)[:70]}"] += 1
            tally[row["status"]] += 1
            tally["ran more than once"] += row["attempt"] > 1
            for s in subs:
                starts = collections.Counter(n for e, n, _, _ in ran[s["tag"]] if e == "start")
                if any(k > 1 for k in starts.values()):
                    self.problems.append(f"{s['tag']}: one attempt ran twice: {dict(starts)}")
                if starts and max(starts) > MAX_ATTEMPTS:
                    self.problems.append(f"{s['tag']}: ran attempt {max(starts)}")
                if queue == "fail" and sum(starts.values()) > 1:
                    reasons = [(n, w) for e, n, _, w in ran[s["tag"]] if e == "stopped"]
                    at = sorted(t for e, _, t, _ in ran[s["tag"]] if e == "start")
                    if all(any(t0 < ended and sent < t1 for sent, ended in self.terms) for t0, t1 in zip(at, at[1:])):
                        tally["a :fail task ran again after a SIGTERM"] += 1
                    else:
                        self.problems.append(f"{s['tag']}: a :fail queue ran it {sum(starts.values())} times, stopped: {reasons}")
                for c in asked:
                    late = [t for e, _, t, _ in ran[s["tag"]] if e == "start" and c.get("accepted") and t > c["answered"] + 1]
                    # Only a submission that was answered before the cancel was sent: another may be written after it.
                    if late and s.get("answered", float("inf")) < c["sent"]:
                        self.problems.append(f"{s['tag']}: started {late[0] - c['answered']:.1f} s after its cancel was accepted")
        tally["tasks"] += len(by_id)
        tally["submissions"] += len(self.subs)
        tally["submissions with no answer"] += sum(s["code"] is None for s in self.subs)
        tally["submissions refused"] += sum(s["code"] not in (None, 202) for s in self.subs)
        tally["cancels accepted"] += sum(bool(c.get("accepted")) for c in self.cancels)
        for s in self.subs:
            tally["jobs that stopped on a user's cancel"] += any(e == "stopped" and w == "user" for e, _, _, w in ran[s["tag"]])
        for f in self.faults:
            tally["fault " + f] += 1

    @staticmethod
    def resubmitted(subs, row, c):
        """Whether the record is of a submission that could have been written after the cancel."""
        s = next(s for s in subs if s["tag"] == row["tag"])
        return s.get("answered", float("inf")) > c["sent"]


tally = collections.Counter()
say(f"seed {a.seed}, {a.db}{' ' + a.driver if a.db == 'pg' else ''}, lease {a.lease:g} s, heartbeat {a.heartbeat or 'default'}, files in {a.keep}")
if a.db == "pg":
    psql("DROP TABLE IF EXISTS nitro_task")
bad, done, stop_at = [], 0, time.time() + a.minutes * 60
try:
    web.until_ready()
    consumer.until_ready()
    number = a.first
    while done < a.rounds and time.time() < stop_at:
        r = Round(number)
        took = r.run()
        done, number = done + 1, number + 1
        say(f"round {r.number}: {len(r.subs)} submissions, {'+'.join(r.faults)}, {took:.0f} s", "ok" if not r.problems else "PROBLEMS")
        for p in r.problems:
            say("   !", p)
        bad += [(r.number, p) for p in r.problems]
finally:
    for c in (web, consumer):
        if c.p is not None and c.alive():
            c.p.kill()
            c.p.wait()
    say(f"{done} rounds, {len({n for n, _ in bad})} with problems, seed {a.seed}")
    for k in sorted(tally):
        say(f"   {k}: {tally[k]}")
sys.exit(1 if bad else 0)
