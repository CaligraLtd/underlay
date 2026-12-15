"""Restart a private gvproxy, then use an existing guest listener from the Mac."""
import socket
import subprocess
import time


class Proxy:
    def __init__(self, work, binary):
        self.binary = binary
        self.work = work
        self.net = work / "net.sock"
        self.api = work / "api.sock"
        self.process = None

    def start(self):
        for path in (self.net, self.api):
            path.unlink(missing_ok=True)
        self.process = subprocess.Popen([self.binary, "-listen-vfkit", f"unixgram://{self.net}",
                                         "-listen", f"unix://{self.api}", "-ssh-port", "-1",
                                         "-pid-file", self.work / "proxy.pid"])
        for _ in range(100):
            if self.net.exists() and self.api.exists():
                return
            time.sleep(0.03)
        raise RuntimeError("gvproxy sockets unavailable")

    def stop(self):
        if self.process is not None:
            self.process.terminate()
            self.process.wait(timeout=10)

    def verify(self, guest, await_guest, conn, bridge):
        await_guest("grep -q '00000000.*0003' /proc/net/route")
        with socket.socket() as reserve:
            reserve.bind(("127.0.0.1", 0))
            port = reserve.getsockname()[1]
        guest(f"systemd-run --unit=underlay-net-check systemd-socket-activate --accept "
              f"--inetd --listen=0.0.0.0:{port} /bin/cat")

        def echo():
            for _ in range(25):
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=1) as stream:
                        stream.sendall(b"hello")
                        if stream.recv(5, socket.MSG_WAITALL) == b"hello":
                            return
                except OSError:
                    pass
                time.sleep(0.2)
            raise RuntimeError("Forwarded echo did not respond")

        echo()
        print("Initial port forwarding passed", flush=True)
        self.stop()
        time.sleep(1)
        self.start()
        conn.sendall(bridge("network-ready"))
        time.sleep(1.2)
        conn.sendall(bridge("network-wake"))
        echo()
        print("Proxy restart and forwarding recovery passed", flush=True)
