"""Asks each upstream ntp server of the site whether it has a time to give.

A server can answer and still be of no use: one that is not synchronised itself
says so in its reply (stratum 0 or 16, or leap indicator 3), and every time
daemon that asks it throws the answer away. What the node then says is only
that its clock is not synchronised, which sends the reader to the node rather
than to the server. This says which of the two it is.

Prints nothing when every server is well. What it prints is a warning and not a
verdict, so it exits 0 whatever it found: check-node-state.sh refuses a node for
its clock on its own grounds, and this is printed ahead of that.

One SNTP request (RFC 4330) per try, with the standard library, so that a node
needs no ntp client of its own to be asked from.
"""
import argparse
import socket
import sys
from concurrent.futures import ThreadPoolExecutor

# leap indicator 0, version 4, mode 3 (client), everything else zero
REQUEST = b"\x23" + 47 * b"\x00"
SERVER_MODE = 4
UNSYNCHRONIZED_LEAP = 3


def ask(server, port, timeout, tries):
    """None for a server that has a time to give, or else what is wrong with it."""
    try:
        addresses = socket.getaddrinfo(server, port, type=socket.SOCK_DGRAM)
    except (OSError, UnicodeError) as error:
        return "its name does not resolve on this node ({})".format(error)

    failure = "no answer on udp {}".format(port)
    # the tries go round the addresses of the name, so that one of them that does
    # not answer (an ipv6 address on a node with no route for it) does not speak
    # for a server the time daemon reaches by another
    for attempt in range(tries):
        family, _, _, _, address = addresses[attempt % len(addresses)]
        try:
            with socket.socket(family, socket.SOCK_DGRAM) as sock:
                sock.settimeout(timeout)
                # connected, so that only this server can answer and a closed
                # port is an error rather than a wait
                sock.connect(address)
                sock.send(REQUEST)
                reply = sock.recv(512)
        except socket.timeout:
            continue
        except OSError as error:
            failure = "it can not be reached on udp {} ({})".format(port, error)
            continue

        if len(reply) < 48 or reply[0] & 0x7 != SERVER_MODE:
            failure = "what answers on udp {} is not an ntp server".format(port)
            continue

        fault = judge(reply)
        if fault is None or len(addresses) == 1:
            return fault
        failure = fault

    return failure


def judge(reply):
    leap = reply[0] >> 6
    stratum = reply[1]

    if stratum == 0:
        # a kiss of death: the four letters say why, and RATE is a server that
        # is well and is being asked too often
        code = reply[12:16].rstrip(b"\x00").decode("ascii", "replace")
        if code == "RATE":
            return None
        if code in ("DENY", "RSTR"):
            return "it refuses to serve this node (stratum 0 [{}])".format(code)
        said = "stratum 0" + (" [{}]".format(code) if code.isalpha() else "")
    elif stratum >= 16 or leap == UNSYNCHRONIZED_LEAP:
        said = "stratum {}, leap indicator {}".format(stratum, leap)
    else:
        return None

    return "it answers but is not synchronised itself ({}), so no node takes its time from it".format(said)


def report(servers, faults):
    lines = ["  {}: {}".format(server, fault) for server, fault in zip(servers, faults) if fault]
    if not lines:
        return ""

    if len(lines) == len(servers):
        head = "None of ki_cp_ntp_server_upstream_servers can give this node the time:"
        tail = (
            "Have whoever runs the server synchronise it to a source of its own, "
            "let this node ask it over udp 123, or name another server"
        )
    else:
        head = "Some of ki_cp_ntp_server_upstream_servers can not give this node the time:"
        tail = "The others answer, so the clock can still be synchronised"

    return "\n".join([head] + lines + [tail])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("servers", nargs="*")
    parser.add_argument("--port", type=int, default=123)
    parser.add_argument("--timeout", type=float, default=2.0)
    parser.add_argument("--tries", type=int, default=3)
    args = parser.parse_args(argv)

    # 127.127.x.x names a reference clock of the machine, not a server to ask
    servers = [server for server in args.servers if not server.startswith("127.127.")]
    if not servers:
        return 0

    # at once, so that a list of dead servers costs what one of them costs
    with ThreadPoolExecutor(max_workers=len(servers)) as pool:
        faults = list(pool.map(lambda server: ask(server, args.port, args.timeout, args.tries), servers))

    said = report(servers, faults)
    if said:
        print(said)

    return 0


if __name__ == "__main__":
    sys.exit(main())
