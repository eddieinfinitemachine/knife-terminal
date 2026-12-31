#!/usr/bin/env python3
"""Checks Resources/knife-watch.py against a stand-in app, two repos' worth of tabs and real git. Run it by hand:
python3 apple/knife-watch-check.py"""
import json, os, socket, subprocess, sys, tempfile, threading, time

TOOL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "Resources", "knife-watch.py")
home = os.path.realpath(tempfile.mkdtemp(prefix="kw", dir="/tmp"))   # a socket's path has to be short
sock, rows, sent = home + "/s", [], []


def serve():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind(sock); s.listen(8)
    while True:
        c, _ = s.accept()
        m = b""
        while True:
            d = c.recv(4096)
            if not d: break
            m += d
        m = m.decode()
        if m == "tab list": c.sendall(json.dumps(rows).encode())
        elif m.startswith("tab read"): c.sendall(b"agy is thinking\n\n> ")
        else: sent.append(m)
        c.close()


def sh(*a, cwd): subprocess.run(a, cwd=cwd, check=True, capture_output=True)
def put(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f: f.write(text)
def say(id, *entries):
    with open(home + "/%d.jsonl" % id, "a") as f:
        for e in entries: f.write(json.dumps(dict(e, timestamp=time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()))) + "\n")
def user(t, **k): return dict(type="user", message={"content": t}, **k)
def text(t): return dict(type="assistant", message={"content": [{"type": "text", "text": t}]})
def edit(p): return dict(type="assistant", message={"content": [{"type": "tool_use", "name": "Edit", "input": {"file_path": p}}]})
def tab(id, cwd, key="github.com/o/app", agent="claude", **k):
    path = home + "/%d.jsonl" % id
    if agent == "claude": open(path, "a").close()
    r = dict(id=id, title="tab-%d" % id, repoGroupKey=key, repoGroupName="app", agents=[agent], status="idle", working=False, needsYou=False,
             askPending=False, cwd=cwd, activity=None, transcriptPath=path if agent == "claude" else None, lastActivityMs=time.time() * 1000)
    r.update(k); rows.append(r); return r
env = dict(os.environ, HOME=home, KNIFE_SOCK=sock, KNIFE_TAB="1", KNIFE_WATCH_POLL="0.2", KNIFE_WATCH_BATCH="0.5")
def run(*a): return subprocess.run([sys.executable, TOOL] + list(a), env=env, capture_output=True, text=True, timeout=30)
def start(): 
    p = subprocess.Popen([sys.executable, TOOL, "wait"], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True); time.sleep(1.2); return p
def ok(what, cond, shown=""):
    print(("ok    " if cond else "FAIL  ") + what)
    if not cond: print(shown); sys.exit(1)


main, tree = home + "/app", home + "/app-feat"
put(main + "/a.txt", "a\n"); put(main + "/b.txt", "b\n"); put(main + "/c.txt", "c\n")
sh("git", "init", "-qb", "main", cwd=main)
for k, v in (("user.email", "t@example.com"), ("user.name", "t"), ("commit.gpgsign", "false")): sh("git", "config", k, v, cwd=main)
sh("git", "add", ".", cwd=main); sh("git", "commit", "-qm", "1", cwd=main)
sh("git", "worktree", "add", "-q", tree, "-b", "feat", cwd=main)
threading.Thread(target=serve, daemon=True).start()

tab(1, main, watches="github.com/o/app")
two, three = tab(2, main), tab(3, tree)
agy = tab(4, main, agent="agy")
tab(5, main, key="github.com/o/other"); tab(6, main, lastActivityMs=(time.time() - 3 * 86400) * 1000); tab(7, main, watches="github.com/o/app")
say(2, user("Fix the header"), user("<command-name>/clear</command-name>"), user("noise", isMeta=True), user("This session is being continued from"), text("Header fixed"))
say(3, user([{"type": "text", "text": "Redo the footer"}]), text("On it"))

r = run("look")
ok("look: only this project's live tabs", all("tab %d:" % i in r.stdout for i in (2, 3, 4)) and not any("tab %d:" % i in r.stdout for i in (1, 5, 6, 7)), r.stdout + r.stderr)
ok("look: what was asked, without the app's own messages", "asked: Fix the header" in r.stdout and "command-name" not in r.stdout and "noise" not in r.stdout and "continued" not in r.stdout, r.stdout)
ok("look: a tab with no transcript shows its screen", "agy is thinking" in r.stdout, r.stdout)
ok("look: nothing overlaps yet", r.stdout.rstrip().endswith("none"), r.stdout)

p = start()
ok("wait: sleeps while nothing happens", p.poll() is None)
say(2, text("Half a reply")); two["working"] = True; time.sleep(1)
ok("wait: a reply being written isn't news", p.poll() is None)
say(2, text("All done now")); two["working"] = False
out = p.communicate(timeout=10)[0]
ok("wait: a finished turn wakes it, with what the tab said", "tab 2 finished a turn" in out and "All done now" in out, out)

p = start(); say(3, user("Also the sidebar")); out = p.communicate(timeout=10)[0]
ok("wait: a new request wakes it", "tab 3 was given something new to do" in out and "Also the sidebar" in out, out)

p = start(); agy["working"] = True; time.sleep(1); early = p.poll(); agy["working"] = False; out = p.communicate(timeout=10)[0]
ok("wait: an agent without a transcript finishing wakes it", early is None and "tab 4 finished a turn" in out, out)

p = start(); say(2, edit(main + "/a.txt")); time.sleep(1)
ok("wait: one tab editing a file isn't news", p.poll() is None)
say(3, edit(tree + "/a.txt")); out = p.communicate(timeout=10)[0]
ok("wait: a second tab in the same file is, across worktrees", "a.txt: edited by tab 2" in out and "meet in a merge" in out, out)

put(main + "/b.txt", "main\n"); put(tree + "/b.txt", "feat\n"); put(tree + "/c.txt", "feat\n"); sh("git", "commit", "-qam", "2", cwd=tree)
r = run("look")
ok("look: a file changed on two branches, and only that one", "b.txt: changed both in" in r.stdout and "c.txt: changed both" not in r.stdout, r.stdout)

def bash(c): return dict(type="assistant", message={"content": [{"type": "tool_use", "name": "Bash", "input": {"command": c}}]})
put(main + "/lib/d.txt", "d\n"); say(2, edit(main + "/lib/d.txt")); say(3, bash("cat lib/d.txt 2>/dev/null; ls >&2 lib/d.txt"))
three["cwd"] = main; time.sleep(0.1)
ok("look: reading a file isn't editing it", "d.txt: edited by" not in run("look").stdout)
p = start(); say(3, bash("cd lib && echo more >> d.txt")); out = p.communicate(timeout=10)[0]
ok("wait: a file written from the shell counts", "lib/d.txt: edited by tab 2" in out and "in the same checkout" in out, out)
three["cwd"] = tree

p, q = start(), start()
ok("wait: a newer wait replaces the older", p.wait(timeout=5) == 0 and q.poll() is None)
rows.remove(three); out = q.communicate(timeout=10)[0]
ok("wait: a closed tab wakes it", "tab 3 closed or went quiet" in out, out)
p = start(); rows.pop(0)
ok("wait: ends with its own tab", p.wait(timeout=5) == 0)
tab(1, main)
ok("flag: alerts its own tab", run("flag", "two tabs\nin a.txt").returncode == 0 and sent[-1] == "alert 1 two tabs in a.txt", str(sent))
ok("brief: names the project and the tool", "watcher for my app," in run("brief", "my app").stdout and TOOL in run("brief", "my app").stdout)
subprocess.run(["rm", "-r", home])
print("all good")
