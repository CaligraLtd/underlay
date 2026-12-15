"""Private socket_vmnet stand-in. Only AF_UNIX sockets, no host network."""
import socket
import struct
import threading
import time

SERVER = socket.inet_aton('192.0.2.1')
CLIENT = socket.inet_aton('192.0.2.2')
ANSWER = socket.inet_aton('192.0.2.23')
MAC = bytes.fromhex('020000000001')


def udp(dst_mac, dst, source, port, payload):
    body = struct.pack('!HHHH', source, port, len(payload) + 8, 0) + payload
    header = struct.pack('!BBHHHBBH4s4s', 0x45, 0, len(body) + 20, 0, 0, 64, 17, 0, SERVER, dst)
    check = sum(struct.unpack('!10H', header))
    while check > 65535:
        check = (check >> 16) + (check & 65535)
    return dst_mac + MAC + b'\x08\x00' + header[:10] + struct.pack('!H', 65535 - check) + header[12:] + body


def dhcp(data):
    # Return an offer for DISCOVER or an acknowledgement for REQUEST.
    if len(data) < 244 or data[236:240] != bytes.fromhex('63825363'):
        return
    options = data[240:]
    while len(options) >= 2:
        code, size = options[:2]
        if code == 53 and options[2:3] in [b'\1', b'\3']:
            kind = 2 if options[2] == 1 else 5
            message = bytearray(240)
            message[:4] = b'\2\1\6\0'
            message[4:12] = data[4:12]
            message[16:24] = CLIENT + SERVER
            message[28:34] = data[28:34]
            message[236:] = data[236:240]
            message += bytes([53, 1, kind, 54, 4]) + SERVER
            message += bytes([51, 4]) + struct.pack('!I', 3600)
            message += bytes([1, 4, 255, 255, 255, 0, 3, 4]) + SERVER
            message += bytes([6, 4]) + SERVER + b'\xff'
            return udp(b'\xff' * 6, b'\xff' * 4, 67, 68, message.ljust(300, b'\0'))
        options = options[1 if code == 0 else size + 2:]


class Bridge:
    def __init__(self, path):
        self.path = path
        self.mac = None
        self.dhcp = 0
        self.names = set()
        self.connected = threading.Event()
        self.start()

    def start(self):
        self.listener = socket.socket(socket.AF_UNIX)
        self.listener.bind(str(self.path))
        self.listener.listen(1)
        self.listener.settimeout(0.2)
        self.connected.clear()
        self.stopped = threading.Event()
        self.error = None
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def stop(self):
        self.stopped.set()
        self.thread.join(timeout=3)
        self.listener.close()
        self.path.unlink(missing_ok=True)
        if self.thread.is_alive():
            raise RuntimeError('Bridge thread failed to stop')
        if self.error:
            raise self.error

    def serve(self):
        try:
            while not self.stopped.is_set():
                try:
                    peer, _ = self.listener.accept()
                except socket.timeout:
                    continue
                self.connected.set()
                with peer:
                    peer.settimeout(.2)
                    data = bytearray()
                    while not self.stopped.is_set():
                        try:
                            chunk = peer.recv(65536)
                        except socket.timeout:
                            continue
                        if not chunk:
                            return
                        data += chunk
                        while len(data) >= 4:
                            size, = struct.unpack_from('!I', data)
                            if not 14 <= size <= 16384:
                                raise RuntimeError(f'Bad Ethernet length {size}')
                            if len(data) < size + 4:
                                break
                            reply = self.response(bytes(data[4:4 + size]))
                            del data[:4 + size]
                            if reply:
                                peer.sendall(struct.pack('!I', len(reply)) + reply)
                return
        except Exception as exc:
            self.error = exc

    def response(self, packet):
        mac = packet[6:12]
        if self.mac is None:
            self.mac = mac
        if mac[0] != 2 or mac != self.mac:
            raise RuntimeError('Wrong Ethernet source or MAC changed across restart')
        if packet[12:14] == b'\x08\x06' and packet[20:22] == b'\0\1' and packet[38:42] == SERVER:
            return mac + MAC + packet[12:20] + b'\0\2' + MAC + SERVER + mac + packet[28:32]
        if len(packet) < 42 or packet[12:14] != b'\x08\x00' or packet[14] != 0x45 or packet[23] != 17:
            return
        source, port = struct.unpack_from('!HH', packet, 34)
        data = packet[42:]
        if port == 67:
            reply = dhcp(data)
            if reply:
                self.dhcp += 1
            return reply
        if port != 53 or packet[26:34] != CLIENT + SERVER:
            return
        # Only answer the two names belonging to this fixture. The second
        # query cannot be satisfied by the first session's resolver cache.
        for name in ['before', 'after']:
            qname = bytes([len(name)]) + name.encode() + b'\x08underlay\x04test\0'
            if data[12:12 + len(qname)].lower() != qname:
                continue
            question = data[12:16 + len(qname)]
            answer = b''
            if question.endswith(b'\0\1\0\1'):
                self.names.add(name)
                answer = bytes.fromhex('c00c00010001000000000004') + ANSWER
            header = data[:2] + struct.pack('!HHHHH', 0x8180, 1, bool(answer), 0, 0)
            return udp(mac, CLIENT, 53, source, header + question + answer)

    def verify(self, guest, await_guest, conn, bridge):
        await_guest("grep -q '192.0.2.2' /proc/net/fib_trie")
        if self.dhcp < 2 or self.mac.hex(':') not in guest('cat /sys/class/net/*/address').stdout.split():
            raise RuntimeError('No DHCP negotiation or wrong Ethernet identity')
        guest('systemd-run --unit=underlay-lan-check systemd-socket-activate --accept '
              '--inetd --listen=127.0.0.1:30872 /bin/cat')
        # The control socket is not the authority for enabling relays.
        conn.sendall(bridge('forward-v1'))

        def check(name):
            guest(f'getent ahostsv4 {name}.underlay.test | grep -q 192.0.2.23')
            if name not in self.names:
                raise RuntimeError('No DNS question reached bridge')
            time.sleep(1.3)  # agent checks once per second
            guest("grep -q '0100007F:7898 .* 0A ' /proc/net/tcp; "
                  "pid=$(systemctl show -p MainPID --value underlay-agent); "
                  "test -d /proc/$pid/task; ! grep -q '^relay-30872$' /proc/$pid/task/*/comm")

        check('before')
        self.stop()
        time.sleep(.45)
        self.start()
        if not self.connected.wait(6):
            raise RuntimeError('Bridge did not reconnect')
        check('after')
        print('Isolated bridge DHCP, DNS, restart and localhost isolation passed', flush=True)
