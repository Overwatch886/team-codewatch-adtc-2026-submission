"""Tie the WSL server and all descendants to the launcher terminal."""
import os
from pathlib import Path
import select
import signal
import subprocess

UNIT = 'professor-lowacode.scope'


def main():
    if not Path('/proc/self/cgroup').read_text().strip().endswith('/' + UNIT):
        raise SystemExit('Use ./start.sh to launch Professor LowaCode')
    stopping = False

    def stop(*_):
        nonlocal stopping
        stopping = True

    for sig in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, stop)
    # A WSL pseudoterminal may disconnect without delivering SIGHUP.
    monitor = select.poll()
    for fd in (0, 1, 2):
        if os.isatty(fd):
            monitor.register(fd, 0)  # only hangup/error, never consume input
    try:
        server = subprocess.Popen(['./run_6gb_bounded_server.sh'])
        while not stopping and server.poll() is None:
            if monitor.poll(250):
                break
        return server.returncode or 0
    finally:
        Path('logs/orchestrator.port').unlink(missing_ok=True)
        # systemd also catches detached grandchildren and escalates after 6s.
        subprocess.run(['systemctl', '--user', '--no-block', 'stop', UNIT],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)


if __name__ == '__main__':
    raise SystemExit(main())
