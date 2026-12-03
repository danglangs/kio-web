# board under load: N users at once, each logged in through the form, then M rounds of
# (index, reply to thread 1, thread page); then K sessions of one user racing to edit and
# delete one post. Prints one JSON object: every status, latencies by route, and the posts the
# server said it took. Standard library only. Usage: python3 load.py BASE TOKENS_FILE M K
import json, os, re, sys, threading, time, urllib.parse, urllib.request, urllib.error

base, tokens_file, rounds, racers = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
tokens = [l.split(" ", 1) for l in open(tokens_file).read().splitlines() if l]
lock = threading.Lock()
statuses, lat, taken, errors, refused = {}, {}, [], [], []

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a): return None
opener = urllib.request.build_opener(NoRedirect)

def call(kind, method, path, cookie="", form=None):
    if form is not None and re.fullmatch(r"/t(/\d+)?", path): form = {**form, "idem": os.urandom(16).hex()}  # a new form key per post
    data = urllib.parse.urlencode(form).encode() if form is not None else None
    req = urllib.request.Request(base + path, data=data, method=method)
    req.add_header("origin", base)
    if cookie: req.add_header("cookie", cookie)
    if data is not None: req.add_header("content-type", "application/x-www-form-urlencoded")
    t0 = time.monotonic()
    try:
        r = opener.open(req, timeout=60); code, body, heads = r.status, r.read().decode(), r.headers
    except urllib.error.HTTPError as e:
        code, body, heads = e.code, e.read().decode(), e.headers
    except Exception as e:
        code, body, heads = 0, repr(e), {}
    ms = (time.monotonic() - t0) * 1000
    with lock:
        statuses.setdefault(kind, {}).setdefault(str(code), 0)
        statuses[kind][str(code)] += 1
        lat.setdefault(kind, []).append(ms)
        if code >= 500 or code == 0:
            why = re.search(r'<p class="error">(.*?)</p>', body)
            errors.append([kind, code, why.group(1) if why else re.sub(r"\s+", " ", body)[:300]])
    return code, body, heads

def csrf(body):
    m = re.findall(r'name="csrf_token" value="([^"]*)"', body)
    return m[-1] if m else ""

def cookie_of(heads):
    for k, v in heads.items() if hasattr(heads, "items") else []:
        if k.lower() == "set-cookie" and v.startswith("__Host-session="): return v.split(";")[0]
    return ""

def login(tok):
    code, body, heads = call("GET /login", "GET", "/login")
    pre = heads.get("set-cookie", "").split(";")[0]
    code, body, heads = call("POST /login", "POST", "/login", pre, {"csrf_token": csrf(body), "login_token": tok})
    return cookie_of(heads)

def user(name, tok):
    c = login(tok)
    if not c:
        with lock: refused.append(name)
        return
    for i in range(rounds):
        code, body, _ = call("GET /", "GET", "/", c)
        t = csrf(body)
        text = "%s %d" % (name, i)
        code, _, heads = call("POST /t/1", "POST", "/t/1", c, {"csrf_token": t, "body": text})
        if code == 303:
            with lock: taken.append(text)
        call("GET /t/1", "GET", "/t/1", c)

def race(c, post_id, i):
    code, body, _ = call("GET /", "GET", "/", c)
    t = csrf(body)
    if i % 2 == 0: call("race edit", "POST", "/p/%d/edit" % post_id, c, {"csrf_token": t, "body": "edit %d" % i})
    else: call("race delete", "POST", "/p/%d/delete" % post_id, c, {"csrf_token": t})

t0 = time.monotonic()
ts = [threading.Thread(target=user, args=(n, tok)) for n, tok in tokens]
for t in ts: t.start()
for t in ts: t.join()
load_s = time.monotonic() - t0
# The race: one user's sessions, all at once, on that user's first post in thread 1.
name, tok = tokens[0]
sessions = [login(tok) for _ in range(racers)]
code, body, _ = call("GET /t/1", "GET", "/t/1", sessions[0])
target = int(re.search(r'href="/p/(\d+)/edit"', body).group(1)) if re.search(r'href="/p/(\d+)/edit"', body) else 0
ts = [threading.Thread(target=race, args=(sessions[i], target, i)) for i in range(racers)]
for t in ts: t.start()
for t in ts: t.join()

def pct(xs, p): xs = sorted(xs); return round(xs[min(len(xs) - 1, int(p * len(xs)))], 1)
print(json.dumps({"load_s": round(load_s, 2), "statuses": statuses, "taken": taken, "race_post": target, "errors": errors, "login_refused": refused,
    "latency_ms": {k: {"n": len(v), "p50": pct(v, .5), "p95": pct(v, .95), "max": round(max(v), 1)} for k, v in lat.items()}}))
