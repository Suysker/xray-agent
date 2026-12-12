import hashlib
import json
import math
import os
import socket
import ssl
import statistics
import subprocess
import sys
import threading
import time
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit


CORE = sys.argv[1]
ORIGIN = os.environ["BENCH_ORIGIN"]
TAGS = {"vision": "VLESSTCP", "xhttp": "VLESSXHTTP", "hysteria2": "Hysteria2"}
MODES = ("auto", "stream-up", "stream-one")
COMPARE = sys.argv[2:] == ["modes"]
CASES = MODES if COMPARE else ("default", "sniff_off", "tfo_off", "xhttp", "hysteria2")
PAYLOAD = bytes(range(256)) * 65536
SIZES = (1024, len(PAYLOAD))
DIGESTS = {size: hashlib.sha256(PAYLOAD[:size]).digest() for size in SIZES}


class Origin(BaseHTTPRequestHandler):
    def do_GET(self):
        size = int(self.path[1:])
        self.send_response(200)
        self.send_header("Content-Length", str(size))
        self.end_headers()
        self.wfile.write(PAYLOAD[:size])

    def log_message(self, *args):
        pass


def configure_client(name):
    profile = "xhttp" if name in MODES else name
    uri = urlsplit(Path(f"{profile}.uri").read_text().strip())
    params = parse_qs(uri.query, strict_parsing=True)
    options = {key: value[0] for key, value in params.items()}
    if uri.port != 443 or uri.hostname != "vision.test" or options["sni"] != uri.hostname:
        raise ValueError("unexpected TLS endpoint")
    tls = dict(serverName=options["sni"], certificates=[dict(usage="verify", certificateFile=os.environ["SSL_CERT_FILE"])])
    settings = dict(address="127.0.0.1", port=uri.port)
    stream = dict(security="tls", tlsSettings=tls)
    if name == "hysteria2":
        if uri.scheme != name:
            raise ValueError("expected Hysteria2")
        settings.update(version=2)
        stream.update(network="hysteria", hysteriaSettings=dict(version=2, auth=uri.username))
        protocol = "hysteria"
    else:
        if uri.scheme != "vless" or options["flow"] != "xtls-rprx-vision" or options["security"] != "tls":
            raise ValueError("expected the default VLESS link")
        protocol = "vless"
        settings.update(id=uri.username, encryption=options["encryption"], flow=options["flow"])
        tls.update(fingerprint=options["fp"], alpn=options["alpn"].split(","), echConfigList=options["ech"])
        if "pcs" in options:
            tls.update(pinnedPeerCertSha256=options["pcs"], verifyPeerCertByName=options["vcn"])
        stream.update(network=options["type"])
        if profile == "xhttp":
            if name in MODES:
                options["mode"] = name
            stream.update(xhttpSettings={key: options[key] for key in ("path", "mode", "host")})
            print(f"{name} mode={options['mode']}")
    outbound = dict(protocol=protocol, settings=settings, streamSettings=stream)
    inbound = dict(listen="127.0.0.1", port=1080, protocol="socks")
    Path(f"{name}.json").write_text(json.dumps(dict(log=dict(loglevel="info"), inbounds=[inbound], outbounds=[outbound])))
    print(name, "ECH:", "ech" in options, "leaf pin:", "pcs" in options)


@contextmanager
def listener(port, *command):
    with open(f"core-{port}.log", "w+") as log:
        process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
        try:
            for _ in range(200):
                if process.poll() is not None:
                    raise RuntimeError(f"{command[0]} exited: {process.returncode}")
                with socket.socket() as probe:
                    if probe.connect_ex(("127.0.0.1", port)) == 0:
                        break
                time.sleep(0.01)
            else:
                raise TimeoutError(port)
            yield log
        except Exception:
            time.sleep(0.15)
            log.seek(0)
            print(log.read()[-1800:], file=sys.stderr)
            if port == 443:
                print(Path("agent/xray/error.log").read_text()[-1600:], file=sys.stderr)
            raise
        finally:
            process.terminate()
            process.wait(timeout=5)


def fetch(size, name="vision"):
    with listener(1080, CORE, "run", "-c", f"{name}.json"):
        output = subprocess.check_output([
            "curl", "-q", "-fsS", "--ipv4", "--max-time", "15", "--noproxy", "",
            "--proxy", "socks5://127.0.0.1:1080", "--cacert", "origin.crt",
            "--http1.1",
            "-o", "response", "-w", "%{time_starttransfer} %{time_total}",
            f"https://{ORIGIN}:8443/{size}",
        ])
        first, total = map(float, output.split())
        if hashlib.sha256(Path("response").read_bytes()).digest() != DIGESTS[size]:
            raise ValueError("origin response mismatch")
        return round(1000 * first, 3), round(size * 8 / total / 1e6, 3)


def netem():
    def tc(*args):
        subprocess.run(["tc", *args], check=True)

    tc("qdisc", "add", "dev", "lo", "root", "handle", "1:", "prio",
       "bands", "3", "priomap", *(["0"] * 16))
    tc("qdisc", "add", "dev", "lo", "parent", "1:3", "handle", "30:", "netem", "delay", "5ms")
    for protocol in ("6", "17"):
        for direction in ("sport", "dport"):
            tc("filter", "add", "dev", "lo", "parent", "1:", "protocol", "ip", "prio", "1",
               "u32", "match", "ip", "protocol", protocol, "0xff", "match", "ip", direction,
               "443", "0xffff", "flowid", "1:3")


def measure(delay):
    results = {case: ([], []) for case in CASES}
    for block in range(3):
        for case in CASES[block:] + CASES[:block]:
            name = case if case in TAGS or COMPARE else "vision"
            with listener(443, CORE, "run", "-confdir", case if name == "vision" else "default") as log:
                fetch(1024, name)
                times = [fetch(1024, name)[0] for _ in range(12)]
                rates = [fetch(len(PAYLOAD), name)[1] for _ in range(3)]
                log.seek(0)
                tag = TAGS["xhttp" if COMPARE else name]
                accepted = log.read().count(f"accepted tcp:{ORIGIN}:8443 [{tag} >> system-auto-out]")
                if accepted != 1 + len(times) + len(rates):
                    raise RuntimeError(f"unexpected {name} inbound request count: {accepted}")
                print(json.dumps(dict(rtt_ms=delay, block=block, case=case, accepted=accepted,
                                      ttfb_ms=times, mbps=rates)))
                results[case][0].extend(times)
                results[case][1].extend(rates)
    for case, (times, rates) in results.items():
        tail = sorted(times)[math.ceil(0.95 * len(times)) - 1]
        print(f"RTT +{delay}ms {case}: p50={statistics.median(times):.3f}ms "
              f"p95={tail:.3f}ms median={statistics.median(rates):.2f}Mbps")


def main():
    print("1 warmup + 12 x 1 KiB TTFB + 3 x 16 MiB end-to-end Mbps; new client and SHA256 per fetch")
    clients = MODES if COMPARE else TAGS
    for name in clients:
        configure_client(name)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain("origin.crt", "origin.key")
    with HTTPServer((ORIGIN, 8443), Origin) as server:
        server.socket = context.wrap_socket(server.socket, server_side=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        with listener(31300, "nginx", "-p", os.getcwd() + "/", "-e", "stderr", "-c", "nginx.conf"):
            for phase in (() if COMPARE else ("before", "after")):
                if phase == "after":
                    for suffix in ("key", "crt"):
                        Path(f"next.{suffix}").replace(f"agent/tls/vision.test.{suffix}")
                with listener(443, CORE, "run", "-confdir", "default"):
                    for name in TAGS:
                        fetch(1024, name)
                        print(f"PASS {name} {phase} certificate and key rotation")
            measure(0)
            netem()
            measure(10)
            subprocess.run(["tc", "qdisc", "change", "dev", "lo", "parent", "1:3", "handle", "30:",
                            "netem", "delay", "5ms", "1ms", "loss", "random", "0.25%", "seed", "735"], check=True)
            with listener(443, CORE, "run", "-confdir", "default"):
                for name in clients:
                    probes = [fetch(1024, name)[0] for _ in range(24)]
                    rates = [fetch(len(PAYLOAD), name)[1] for _ in range(3)]
                    print(json.dumps(dict(impaired=True, case=name, ttfb_ms=probes, mbps=rates)))
        subprocess.run(["tc", "-s", "qdisc", "show", "dev", "lo"], check=True)
        server.shutdown()


if __name__ == "__main__":
    main()
