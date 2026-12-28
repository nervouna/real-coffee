import http.client
import json
import math
import os
import re
import signal
import subprocess
import sys
import time

IMAGE = "vaultwarden/server@sha256:4fe17f415f90087377d37c755e0ea3cf189dcc6794e49cdd2a9adbb4937d9e1f"
JOB = "io.damao.realcoffee.job"
TARGET = "io.damao.realcoffee.target"


def identifier(value):
    if not re.fullmatch("[0-9a-f]{32}", value):
        raise ValueError("Invalid disposable harness identifier")
    return value


def docker(*args, timeout=30):
    result = subprocess.run(
        ["docker", *args], capture_output=True, check=True, text=True, timeout=timeout
    )
    return result.stdout.strip()


def containers(label):
    output = docker("ps", "-aq", "--no-trunc", "--filter", f"label={label}")
    ids = output.splitlines()
    if any(not re.fullmatch("[0-9a-f]{64}", cid) for cid in ids):
        raise RuntimeError("Invalid container list")
    return ids


def remove(label, timeout=30):
    ids = containers(label)
    if ids:
        docker("rm", "--force", "--volumes", *ids, timeout=timeout)
        if containers(label):
            raise RuntimeError("Container cleanup incomplete")


def remaining(deadline, maximum):
    if deadline is None:
        return maximum
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise TimeoutError
    return min(seconds, maximum)


class Server:
    def __init__(self, env):
        job = identifier(env["RC_VW_JOB"])
        instance = identifier(env["RC_VW_INSTANCE"])
        self.port = int(env["RC_VW_PORT"])
        if not 1024 <= self.port <= 65535:
            raise ValueError("Invalid loopback port")
        self.job = f"{JOB}={job}"
        self.target = f"{TARGET}={job}:{instance}:{self.port}"
        self.name = f"real-coffee-vw-{instance}"
        self.url = f"http://127.0.0.1:{self.port}"
        self.start = float(env.get("RC_VW_START_DEADLINE_SECONDS", 300))
        self.ready = float(env.get("RC_VW_ALIVE_DEADLINE_SECONDS", 60))
        self.stop = float(env.get("RC_VW_STOP_DEADLINE_SECONDS", 30))
        if not all(math.isfinite(t) and t > 0 for t in (self.start, self.ready, self.stop)):
            raise ValueError("Invalid harness deadline")

    def container_id(self):
        ids = containers(self.target)
        if not ids:
            return None
        cid, = ids
        return cid

    def running(self, cid, deadline=None):
        if not cid:
            return False
        state = docker(
            "inspect", "--format", "{{.State.Running}} {{json .NetworkSettings.Ports}}",
            cid, timeout=remaining(deadline, 30),
        )
        running, ports = state.split(" ", 1)
        if running != "true":
            return False
        if json.loads(ports)["80/tcp"] != [{"HostIp": "127.0.0.1", "HostPort": str(self.port)}]:
            raise RuntimeError("Unexpected Docker port mapping")
        return True

    def alive(self, cid, deadline=None):
        if not self.running(cid, deadline):
            return False
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=remaining(deadline, 2))
        try:
            conn.request("GET", "/alive")
            return conn.getresponse().status == 200 and self.running(cid, deadline)
        except (OSError, http.client.HTTPException):
            return False
        finally:
            conn.close()

    def wait_ready(self, cid):
        deadline = time.monotonic() + self.ready
        while time.monotonic() < deadline:
            if self.alive(cid, deadline) and time.monotonic() < deadline:
                return
            if not self.running(cid, deadline):
                raise RuntimeError("Server exited before readiness")
            time.sleep(remaining(deadline, 1))
        raise TimeoutError

    def down(self):
        remove(self.target, self.stop)

    def up(self):
        current = self.container_id()
        if current and self.alive(current):
            return
        if current:
            self.down()
        try:
            cid = docker(
                "run", "--detach", "--pull=never", "--name", self.name,
                "--label", self.job, "--label", self.target,
                "--log-driver", "none", "--tmpfs", "/data:rw,noexec,nosuid,nodev",
                "--publish", f"127.0.0.1:{self.port}:80",
                "-e", "SIGNUPS_ALLOWED=true", "-e", f"DOMAIN={self.url}",
                "-e", "WEBSOCKET_ENABLED=true", "-e", "ROCKET_PORT=80",
                "-e", "DISABLE_ICON_DOWNLOAD=true",
                IMAGE, timeout=self.start,
            )
            if cid != self.container_id():
                raise RuntimeError("Unexpected container identity")
            self.wait_ready(cid)
        except BaseException:
            try:
                self.down()
            except Exception:
                print("Docker cleanup failed", file=sys.stderr)
            raise

    def command(self, action):
        if action in ("reset", "down"):
            self.down()
        if action == "down":
            return {"status": "stopped", "container": self.name}
        if action == "status":
            running = self.running(self.container_id())
        else:
            self.up()
            running = True
        return {"status": "running" if running else "stopped", "container": self.name, "url": self.url}


def interrupt(signum, frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    if len(sys.argv) != 2 or sys.argv[1] not in ("up", "down", "status", "reset"):
        sys.exit(2)
    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, interrupt)
    try:
        print(json.dumps(Server(os.environ).command(sys.argv[1])))
    except (subprocess.TimeoutExpired, TimeoutError):
        sys.exit(124)
    except Exception:
        sys.exit(1)
