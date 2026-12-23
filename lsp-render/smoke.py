"""Start a language server jar, open a small LF file, and check lfnvim/render and lfnvim/locate.

Usage: python3 -I smoke.py JAR
"""

import base64
import json
import os
import subprocess
import sys
import tempfile
import threading

PROGRAM = """target C

reactor Source {
  output out: int
  reaction(startup) -> out {= lf_set(out, 1); =}
}

reactor Sink {
  input in: int
  reaction(in) {= =}
}

main reactor Smoke {
  s = new Source()
  k = new Sink()
  s.out -> k.in
}
"""


def main(jar):
    work = tempfile.mkdtemp(prefix="lfnvim-smoke-")
    os.makedirs(os.path.join(work, "src"))
    path = os.path.join(work, "src", "Smoke.lf")
    with open(path, "w") as f:
        f.write(PROGRAM)
    uri = "file://" + path
    java = os.path.join(os.environ["JAVA_HOME"], "bin", "java") if os.environ.get("JAVA_HOME") else "java"
    proc = subprocess.Popen(
        [java, "-Djava.awt.headless=true", "-jar", os.path.abspath(jar)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        cwd=work,
    )
    # (a server that hangs fails the check instead of the CI job's timeout)
    timer = threading.Timer(300, proc.kill)
    timer.start()
    try:
        return run(proc, uri, work)
    finally:
        timer.cancel()
        proc.kill()
        proc.wait()


def run(proc, uri, root):
    ids = iter(range(1, 1000))

    def send(msg):
        body = json.dumps(msg).encode()
        proc.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
        proc.stdin.flush()

    def read():
        length = None
        while True:
            line = proc.stdout.readline()
            if not line:
                raise RuntimeError("the server exited")
            line = line.strip()
            if not line:
                break
            if line.lower().startswith(b"content-length:"):
                length = int(line.split(b":")[1])
        return json.loads(proc.stdout.read(length))

    def request(method, params):
        rid = next(ids)
        send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        while True:
            msg = read()
            if msg.get("id") == rid and "method" not in msg:
                if "error" in msg:
                    raise RuntimeError("%s: %s" % (method, msg["error"]))
                return msg.get("result")
            if "id" in msg and "method" in msg:  # a request from the server
                send({"jsonrpc": "2.0", "id": msg["id"], "result": None})

    request("initialize", {"processId": os.getpid(), "rootUri": "file://" + root, "capabilities": {}})
    send({"jsonrpc": "2.0", "method": "initialized", "params": {}})
    send(
        {
            "jsonrpc": "2.0",
            "method": "textDocument/didOpen",
            "params": {"textDocument": {"uri": uri, "languageId": "lf", "version": 1, "text": PROGRAM}},
        }
    )
    version = request("lfnvim/version", None)
    assert version == 1, "version %r" % version
    r = request("lfnvim/render", {"uri": uri, "width": 800, "height": 400})
    assert not r.get("error"), r.get("error")
    png = base64.b64decode(r["png"])
    assert png[:8] == b"\x89PNG\r\n\x1a\n" and len(png) > 2000, "not a picture (%d bytes)" % len(png)
    assert (r["width"], r["height"]) == (800, 400), r
    found = request("lfnvim/locate", {"uri": uri, "x": 400, "y": 200})
    # (the middle of the picture: the main reactor or one inside it)
    assert found and found["uri"].endswith("Smoke.lf"), "locate: %r" % found
    request("shutdown", None)
    send({"jsonrpc": "2.0", "method": "exit"})
    print("render: %d bytes in %d ms; locate: %s at line %d" % (len(png), r["ms"], found["kind"], found["range"]["start"]["line"] + 1))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
