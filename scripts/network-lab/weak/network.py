import asyncio
import datetime as dt
import random
from functools import partial

from aioquic.asyncio import QuicConnectionProtocol
from aioquic.asyncio.server import QuicServer
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated, StopSendingReceived, StreamReset
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import NameOID


def certificates(tmp):
    now = dt.datetime.now(dt.UTC)
    ca = ec.generate_private_key(ec.SECP256R1())
    key = ec.generate_private_key(ec.SECP256R1())
    issuer = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Network Lab CA")])
    domain = "api.lab.test"
    base = (
        x509.CertificateBuilder()
        .issuer_name(issuer)
        .not_valid_before(now - dt.timedelta(minutes=1))
        .not_valid_after(now + dt.timedelta(days=1))
    )
    root = (
        base.serial_number(x509.random_serial_number())
        .subject_name(issuer)
        .public_key(ca.public_key())
        .add_extension(x509.BasicConstraints(ca=True, path_length=0), True)
        .sign(ca, hashes.SHA256())
    )
    leaf = (
        base.serial_number(x509.random_serial_number())
        .public_key(key.public_key())
        .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, domain)]))
        .add_extension(
            x509.SubjectAlternativeName([x509.DNSName(domain), x509.DNSName("image.lab.test")]), False
        )
        .sign(ca, hashes.SHA256())
    )
    (tmp / "ca.pem").write_bytes(root.public_bytes(serialization.Encoding.PEM))
    return QuicConfiguration(is_client=False, alpn_protocols=H3_ALPN, certificate=leaf, private_key=key)


class Origin(QuicConnectionProtocol):
    def __init__(self, *args, edge, **kwargs):
        super().__init__(*args, **kwargs)
        self.edge = edge
        edge.connections += 1
        self.number = edge.connections
        self.stopped = set()
        self.terminated = False
        self.http = H3Connection(self._quic)

    def quic_event_received(self, event):
        if isinstance(event, (StopSendingReceived, StreamReset)):
            self.stopped.add(event.stream_id)
        if isinstance(event, ConnectionTerminated):
            self.terminated = True
        for message in self.http.handle_event(event):
            if not isinstance(message, HeadersReceived):
                continue
            path = dict(message.headers)[b":path"]
            path, _, query = path.partition(b"?")
            name = query.removeprefix(b"word=").decode() if query else path.decode().removeprefix("/")
            edge = self.edge
            edge.received.append(f"{name}:{edge.label}{self.number}")
            a = edge.label == "A"
            case = edge.case
            if (
                (case == "stall" and a)
                or case in ("both-stall", "deadline")
                or (case == "partial" and a and name in ("q0", "q2"))
                or (case == "flip" and ((a and name == "q0") or (not a and name == "after")))
                or (case == "cancel" and name.startswith("q"))
            ):
                continue
            if case in ("early-503", "late-503") and a:
                edge.later(1.2 if case == "late-503" else 0, self.respond, message.stream_id, path, b"503")
                continue
            delay = 0.5 if case == "late-503" else 0
            if case == "slow-origin":
                delay = 2.6
            if case == "typing" and name.startswith("q"):
                delay = 0.7
            if delay:
                edge.later(delay, self.respond, message.stream_id, path)
            else:
                self.respond(message.stream_id, path)
                if case == "stale" and name == "warm":
                    edge.later(0.15, setattr, edge, "stale_peer", edge.peer)

    def respond(self, stream, path, status=b"200"):
        if self.terminated or stream in self.stopped:
            return
        self.http.send_headers(
            stream,
            [
                (b":status", status),
                (b"x-edge", self.edge.label.encode()),
                (b"content-length", str(len(path)).encode()),
            ],
        )
        self.http.send_data(stream, path, end_stream=True)
        self.transmit()


class Edge(asyncio.DatagramProtocol):
    """A loopback UDP shim on both sides of the QUIC server, before decryption."""

    def __init__(self, label, case, seed, clock, configuration):
        self.label, self.case, self.clock = label, case, clock
        self.loop = asyncio.get_running_loop()
        self.rng = random.Random(f"{seed}:{label}")
        self.delay = int(case[3:]) / 2000 if case.startswith("rtt") else 0.05
        self.loss = int(case[4:]) / 100 if case.startswith("loss") else 0
        self.burst = int(case[5:]) / 1000 if case.startswith("burst") else 0
        self.server = QuicServer(configuration=configuration, create_protocol=partial(Origin, edge=self))
        self.received = []
        self.callbacks = set()
        self.connections = self.drops = self.packets = self.wire_bytes = 0
        self.peer = self.stale_peer = self.first_peer = None
        self.closed = False

    def connection_made(self, transport):
        self.transport = transport
        self.port = transport.get_extra_info("sockname")[1]
        self.server.connection_made(self)

    def later(self, delay, fn, *args):
        def run():
            self.callbacks.discard(handle)
            fn(*args)

        handle = self.loop.call_later(delay, run)
        self.callbacks.add(handle)

    def forward(self, fn, data, addr):
        if self.closed:
            return
        now = self.loop.time()
        start = self.clock.setdefault("start", now)
        self.packets += 1
        self.wire_bytes += len(data)
        if self.first_peer is None:
            self.first_peer = addr
        if (
            self.case == "down"
            and self.label == "A"
            or self.case == "both-down"
            or self.case == "cross-drop"
            and self.label == "A"
            and self.first_peer == addr
            or now - start < self.burst
            or addr == self.stale_peer
            or self.rng.random() < self.loss
        ):
            self.drops += 1
            return
        self.later(self.delay, fn, data, addr)

    def datagram_received(self, data, addr):
        self.forward(self.receive, data, addr)

    def receive(self, data, addr):
        self.peer = addr
        self.server.datagram_received(data, addr)

    def sendto(self, data, addr):
        self.forward(self.transport.sendto, data, addr)

    def close(self):
        if self.closed:
            return
        self.closed = True
        for handle in self.callbacks:
            handle.cancel()
        self.callbacks.clear()
        self.transport.close()
