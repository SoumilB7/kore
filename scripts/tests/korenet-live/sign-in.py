#!/usr/bin/env python3 -I
# korenet-live's own tailnet node, signed in once in a browser: persistent (not ephemeral), named
# korenet-live, its state and state key under $KORE_LIVE_HOME (0700/0600), never the owner's
# Kore's. Prints the sign-in page (only that) when one is needed, waits until it's Running (30
# min at most), then stops the node; the runs start it again from the same state.
#   sign-in.py <kore-tailnet helper> <KORE_LIVE_HOME>
import base64, json, os, socket, struct, subprocess, sys, tempfile, time
helper, home = sys.argv[1], sys.argv[2]
own = os.path.join(home, "own"); os.makedirs(own, mode=0o700, exist_ok=True); os.chmod(own, 0o700)
keyfile = os.path.join(home, "own.key")
if not os.path.exists(keyfile):
    fd = os.open(keyfile, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.write(fd, base64.b64encode(os.urandom(32))); os.close(fd)
key = open(keyfile).read().strip()
run = tempfile.mkdtemp(prefix="kls-"); os.chmod(run, 0o700)
sock = os.path.join(run, "kt.sock")
env = {k: v for k, v in os.environ.items() if k != "TS_AUTHKEY"}
p = subprocess.Popen([helper, "-socket", sock, "-state", os.path.join(own, "state"), "-hostname", "korenet-live"], env=env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
p.stdout.readline()
def send(c, o):
    b = json.dumps(o).encode(); c.sendall(struct.pack(">I", len(b)) + b)
def recv(c):
    h = b""
    while len(h) < 4:
        x = c.recv(4 - len(h))
        if not x: return None
        h += x
    n = struct.unpack(">I", h)[0]; b = b""
    while len(b) < n: b += c.recv(n - len(b))
    return json.loads(b)
def status():
    c = socket.socket(socket.AF_UNIX); c.connect(sock); send(c, {"v": 1, "op": "status"}); r = recv(c); c.close()
    return (r or {}).get("status") or {}
owner = socket.socket(socket.AF_UNIX); owner.connect(sock)
send(owner, {"v": 1, "op": "start", "key": key}); r = recv(owner)
if not (r or {}).get("ok"): print("start refused:", r); sys.exit(2)
watch = socket.socket(socket.AF_UNIX); watch.connect(sock); send(watch, {"v": 1, "op": "watch", "mask": 0}); watch.settimeout(1)
said, end = None, time.time() + 1800
while time.time() < end:
    st = status(); state = st.get("BackendState")
    if state == "Running": print("Running"); break
    url = st.get("AuthURL") or None
    try:
        m = recv(watch)
        n = (m or {}).get("notify") or {}
        url = n.get("BrowseToURL") or url
    except socket.timeout:
        pass
    if url and url != said:
        said = url; print(url, flush=True)
    time.sleep(0.5)
else:
    print("not signed in within 30 min"); 
c = socket.socket(socket.AF_UNIX); c.connect(sock); send(c, {"v": 1, "op": "stop"}); c.close()
owner.close(); p.wait(timeout=20); subprocess.run(["rm", "-rf", run])
