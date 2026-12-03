# board's failures and recovery (A1 step 4), each on fresh files with the server under --listen:
# the database full (--db-mb) and held by another process, SIGKILL under 16 writers and a
# restart, migrate.kio stopped between migrations and run again, the session store full
# (--kv-mb). What a user sees each time is checked. Standard library only (sqlite3 reads the
# database from outside). KIO=path/to/kio python3 failures.py
import os, re, sys, json, time, signal, sqlite3, subprocess, tempfile, shutil, urllib.parse, urllib.request, urllib.error, threading
K = os.environ.get("KIO", "kio"); B = os.path.dirname(os.path.abspath(__file__))
os.chdir(B)
class NR(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a): return None
op = urllib.request.build_opener(NR)
def setup():
    st = tempfile.mkdtemp(); os.mkdir(st + "/conf")
    for f in os.listdir("conf"):
        if f != "board.toml": shutil.copy("conf/" + f, st + "/conf/")
    t = open("conf/board.toml").read()
    t = re.sub(r"(?m)^origins = .*\n", "", t); t = re.sub(r"(?m)^burst = .*", "burst = 100000", t); t = re.sub(r"(?m)^per_s = .*", "per_s = 100000", t)
    t = re.sub(r"(?m)^post_burst = .*", "post_burst = 100000", t); t = re.sub(r"(?m)^post_every_s = .*", "post_every_s = 1", t)
    t = re.sub(r"(?m)^moderators = .*", 'moderators = ["mod"]', t)
    open(st + "/conf/board.toml", "w").write(t)
    g = [l for l in open("server.grants").read().splitlines() if not re.match(r"--(dir|db|log|listen) |--kv sessions=", l)]
    open(st + "/server.grants", "w").write("\n".join(g) + "\n")
    g = [l for l in open("token.grants").read().splitlines() if not l.startswith("--dir ")]
    open(st + "/token.grants", "w").write("\n".join(g) + "\n")
    os.environ["BOARD_LOGIN_KEY"] = "k1"; os.environ["BOARD_CSRF_KEY"] = "k2"
    return st
def migrate(st, *extra):
    p = subprocess.run([K, "run", "migrate.kio", "--db", "db=" + st + "/board.db", *extra], capture_output=True, text=True)
    return p.returncode, p.stdout.strip(), p.stderr.strip().splitlines()[-1:] 
def start(st, *extra):
    out = open(st + "/server.out", "w")
    p = subprocess.Popen([K, "run", "server.kio", "--grants", st + "/server.grants", "--dir", "conf=" + st + "/conf:ro", "--db", "db=" + st + "/board.db",
        "--kv", "sessions=" + st + "/sessions.kv", "--log", "out=" + st + "/server.log", "--audit", st + "/audit.log", "--listen", "127.0.0.1:0", *extra], stdout=out, stderr=out)
    for _ in range(100):
        m = re.search(r"listening on http://127.0.0.1:(\d+)", open(st + "/server.out").read())
        if m: return p, "http://127.0.0.1:" + m.group(1)
        if p.poll() is not None: return p, None
        time.sleep(0.05)
    return p, None
def call(base, path, c="", f=None, timeout=30):
    if f is not None and re.fullmatch(r"/t(/\d+)?", path) and "idem" not in f: f = {**f, "idem": os.urandom(16).hex()}  # each post a new form key
    r = urllib.request.Request(base + path, data=urllib.parse.urlencode(f).encode() if f is not None else None, headers={"origin": base, "cookie": c})
    t0 = time.monotonic()
    try: x = op.open(r, timeout=timeout)
    except urllib.error.HTTPError as e: x = e
    except Exception as e: return 0, repr(e), {}, time.monotonic() - t0
    return x.status if hasattr(x, "status") else x.code, x.read().decode(), x.headers, time.monotonic() - t0
def why(body):
    m = re.search(r'<p class="error">(.*?)</p>', body); return m.group(1) if m else body[:120]
def tok(st, who):
    return subprocess.run([K, "run", "token.kio", "--grants", st + "/token.grants", "--dir", "conf=" + st + "/conf:ro", "--value", "sub=" + who], capture_output=True, text=True).stdout.strip()
def login(st, base, who):
    s, b, h, _ = call(base, "/login"); pre = h.get("set-cookie", "").split(";")[0]
    s, b, h, _ = call(base, "/login", pre, {"csrf_token": (re.findall('name="csrf_token" value="([^"]*)"', b) or [""])[-1], "login_token": tok(st, who)})
    return s, (h.get("set-cookie", "") or "").split(";")[0], b
def token(base, c):
    s, b, h, _ = call(base, "/", c); m = re.findall('name="csrf_token" value="([^"]*)"', b); return m[0] if m else ""

n = 0
def check(name, ok, got=""):
    global n
    if not ok: print("FAIL %s: %s" % (name, got)); sys.exit(1)
    n += 1

def db_rows(st):
    db = sqlite3.connect(st + "/board.db")
    r = db.execute("SELECT count(*), (SELECT sum(posts) FROM threads), (SELECT integrity_check FROM pragma_integrity_check) FROM posts").fetchone()
    db.close(); return r

# The database at its --db-mb (1 MB): a reply is a 503 saying so and nothing is saved; pages
# still load; a deletion (which clears a post's text) makes room again.
st = setup(); migrate(st)
p, base = start(st, "--db-mb", "1"); s, c, _ = login(st, base, "alice"); t = token(base, c)
call(base, "/t", c, {"csrf_token": t, "title": "big", "body": "x"})
full = None
for i in range(400):
    s, b, h, dt = call(base, "/t/1", c, {"csrf_token": t, "body": ("lorem ipsum " * 330)[:3990] + str(i)})
    if s != 303: full = (i, s, why(b)); break
check("db full", full and full[1] == 503 and "database is full; nothing was saved" in full[2], full)
rows = db_rows(st)
check("db full: pages", call(base, "/t/1")[0] == 200 and call(base, "/")[0] == 200)
check("db full: counts", rows[0] == rows[1] and rows[2] == "ok", rows)
check("db full: delete", call(base, "/p/3/delete", c, {"csrf_token": t})[0] == 303)
check("db full: room again", call(base, "/t/1", c, {"csrf_token": t, "body": "small"})[0] == 303)
p.terminate(); p.wait()
print("db full after %d replies of 4 KB: 503 %r" % (full[0], full[2]))

# Another process holding the database (4 s, past the host's 2 s): pages load (WAL readers);
# a reply waits 2 s, then is a 503 with retry-after, nothing saved; after, replies are taken.
st = setup(); migrate(st)
p, base = start(st); s, c, _ = login(st, base, "alice"); t = token(base, c)
call(base, "/t", c, {"csrf_token": t, "title": "x", "body": "x"})
def hold(sec):
    db = sqlite3.connect(st + "/board.db", isolation_level=None, timeout=10); db.execute("BEGIN EXCLUSIVE"); time.sleep(sec); db.execute("ROLLBACK"); db.close()
h = threading.Thread(target=hold, args=(4,)); h.start(); time.sleep(0.3)
check("locked: page", call(base, "/t/1", c)[0] == 200)
s, b, hd, dt = call(base, "/t/1", c, {"csrf_token": t, "body": "during"})
check("locked: reply", s == 503 and "database is busy; nothing was saved" in why(b) and hd.get("retry-after") == "5", (s, why(b), dt))
h.join()
check("locked: nothing saved", db_rows(st)[0] == 1)
check("after lock", call(base, "/t/1", c, {"csrf_token": t, "body": "after"})[0] == 303)
p.terminate(); p.wait()
print("locked: a reply waited %.1f s, then 503" % dt)

# SIGKILL while 16 clients post 3.6 KB replies, restarted on the same files: every reply answered
# 303 is there, the counts match, the file is sound, the session outlives the process. A reply
# whose answer the kill cut off may be saved too: its client cannot tell, so it posts again, the
# same form with the same key, and the reply is there once whether or not the first was saved.
st = setup(); migrate(st)
p, base = start(st); s, c, _ = login(st, base, "alice"); t = token(base, c)
call(base, "/t", c, {"csrf_token": t, "title": "x", "body": "x"})
ok, cut = [], []
def key(k, i): return "%032x" % (k * 1000 + i)
def writer(k):
    for i in range(400):
        s, b, h, dt = call(base, "/t/1", c, {"csrf_token": t, "idem": key(k, i), "body": "w%d-%d %s" % (k, i, "- a\n" * 900)}, timeout=10)
        if s == 303: ok.append("w%d-%d" % (k, i))
        elif s == 0: cut.append("w%d-%d" % (k, i)); return
ws = [threading.Thread(target=writer, args=(k,)) for k in range(16)]
for w in ws: w.start()
time.sleep(0.3); p.send_signal(signal.SIGKILL); p.wait()
for w in ws: w.join()
db = sqlite3.connect(st + "/board.db"); saved = {r[0].split(" ")[0] for r in db.execute("SELECT body FROM posts")}; db.close()
rows = db_rows(st)
check("killed: answered replies kept", all(x in saved for x in ok), [x for x in ok if x not in saved][:5])
check("killed: counts and integrity", rows[0] == rows[1] == 1 + len(ok) + len([x for x in cut if x in saved]) and rows[2] == "ok", rows)
p, base = start(st)
s, b, h, dt = call(base, "/", c)
check("restart: session kept", s == 200 and "<span>alice</span>" in b, s)
check("restart: post", call(base, "/t/1", c, {"csrf_token": t, "body": "again"})[0] == 303)
again = [call(base, "/t/1", c, {"csrf_token": t, "idem": key(int(x[1:].split("-")[0]), int(x.split("-")[1])), "body": "w%s %s" % (x[1:], "- a\n" * 900)}) for x in cut + ok[:3]]
check("resubmitted: answered as saved", all(a[0] == 303 and a[2].get("location", "").startswith("/t/1?page=") for a in again), [a[:2] for a in again if a[0] != 303][:3])
db = sqlite3.connect(st + "/board.db"); bodies = [r[0].split(" ")[0] for r in db.execute("SELECT body FROM posts")]; db.close()
check("resubmitted: no duplicate", len(bodies) == len(set(bodies)) and all(x in bodies for x in cut + ok) and len(bodies) == 1 + len(ok) + len(cut) + 1, (len(bodies), len(set(bodies)), len(ok), len(cut)))
p.terminate(); p.wait()
print("killed after %d replies: %d cut off, %d of them saved anyway; all %d posted again, none twice" % (len(ok), len(cut), len([x for x in cut if x in saved]), len(cut)))

# migrate.kio stopped after migration 1 (--calls 2): the server answers 503 "behind" on every
# page; a re-run applies 2 and the board serves again.
st = setup()
rc, out, err = migrate(st, "--calls", "2")
db = sqlite3.connect(st + "/board.db"); vs = [r[0] for r in db.execute("SELECT version FROM schema_migrations")]; db.close()
check("interrupted migrate", rc == 1 and vs == [1], (rc, out, err, vs))
p, base = start(st)
s, b, h, dt = call(base, "/")
check("server behind", s == 503 and "behind this program" in why(b), (s, why(b)))
check("re-run", migrate(st)[:2] == (0, "applied 2, 3"))
check("then serves", call(base, "/")[0] == 200)
p.terminate(); p.wait()

# The session store full of live sessions (--kv-mb 1): a login is a 503 naming the store; pages
# and logged-in users go on. (Expired ones are swept at login: tests.kio.)
st = setup(); migrate(st)
p, base = start(st, "--kv-mb", "1")
T, res = tok(st, "u"), None
for i in range(20000):
    s, b, h, dt = call(base, "/login"); pre = h.get("set-cookie", "").split(";")[0]
    s, b, h, dt = call(base, "/login", pre, {"csrf_token": re.findall('name="csrf_token" value="([^"]*)"', b)[-1], "login_token": T})
    if i == 0: c = h.get("set-cookie", "").split(";")[0]
    if s != 303: res = (i, s, why(b)); break
check("sessions full", res and res[1] == 503 and "session store: store full" in res[2], res)
check("sessions full: pages", call(base, "/")[0] == 200)
check("sessions full: a user's session", "<span>u</span>" in call(base, "/", c)[1])
p.terminate(); p.wait()
print("sessions full after %d logins (--kv-mb 1)" % res[0])
print("ok: %d checks" % n)
