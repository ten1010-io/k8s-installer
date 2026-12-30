"""check-ntp-upstream.py tells a server that does not answer from one that answers
with no time to give. The servers here are sockets on the loopback that reply as
each kind does.
"""
import socket
import subprocess
import sys
import threading
from contextlib import contextmanager
from pathlib import Path

import pytest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts" / "preflight" / "check-ntp-upstream.py"


def packet(leap=0, stratum=2, refid=b"\x00\x00\x00\x00", mode=4):
    return bytes([leap << 6 | 4 << 3 | mode, stratum, 0, 0]) + 8 * b"\x00" + refid + 32 * b"\x00"


@contextmanager
def server(reply):
    """A udp server on a free port answering every request with reply, or with nothing for None."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("127.0.0.1", 0))
    sock.settimeout(0.1)
    stop = threading.Event()

    def serve():
        while not stop.is_set():
            try:
                _, peer = sock.recvfrom(512)
            except socket.timeout:
                continue
            if reply is not None:
                sock.sendto(reply, peer)

    thread = threading.Thread(target=serve)
    thread.start()
    try:
        yield sock.getsockname()[1]
    finally:
        stop.set()
        thread.join()
        sock.close()


def run(port, *servers):
    result = subprocess.run(
        [sys.executable, str(SCRIPT), "--port", str(port), "--timeout", "0.5", "--tries", "1", *servers],
        capture_output=True, text=True, timeout=30,
    )
    assert result.returncode == 0, result.stderr
    return result.stdout


@pytest.mark.parametrize("reply", [packet(), packet(stratum=1), packet(stratum=15), packet(stratum=0, refid=b"RATE")])
def test_a_server_with_a_time_to_give_says_nothing(reply):
    with server(reply) as port:
        assert run(port, "127.0.0.1") == ""


@pytest.mark.parametrize("reply, said", [
    (packet(leap=3, stratum=0), "stratum 0)"),
    (packet(stratum=0, refid=b"INIT"), "stratum 0 [INIT]"),
    (packet(stratum=16), "stratum 16"),
    (packet(leap=3, stratum=3), "leap indicator 3"),
])
def test_a_server_that_is_not_synchronised_itself_is_named(reply, said):
    with server(reply) as port:
        out = run(port, "127.0.0.1")

    assert "127.0.0.1: it answers but is not synchronised itself" in out
    assert said in out
    assert out.startswith("None of ki_cp_ntp_server_upstream_servers")


@pytest.mark.parametrize("code", ["DENY", "RSTR"])
def test_a_server_that_refuses_this_node_is_not_called_unsynchronised(code):
    with server(packet(stratum=0, refid=code.encode())) as port:
        out = run(port, "127.0.0.1")

    assert "it refuses to serve this node (stratum 0 [{}])".format(code) in out
    assert "is not synchronised itself" not in out


@pytest.mark.parametrize("reply, said", [
    (None, "no answer on udp"),
    (b"hello", "is not an ntp server"),
    (packet(mode=3), "is not an ntp server"),
])
def test_what_gives_no_ntp_reply(reply, said):
    with server(reply) as port:
        assert said in run(port, "127.0.0.1")


def test_one_server_well_and_one_not():
    with server(packet()) as port:
        out = run(port, "127.0.0.1", "no-such-host.invalid")

    assert out.startswith("Some of ki_cp_ntp_server_upstream_servers")
    assert "no-such-host.invalid: its name does not resolve on this node" in out
    assert "127.0.0.1:" not in out


def test_nothing_to_ask():
    assert run(123) == ""
    assert run(123, "127.127.1.1") == ""
