#!/usr/bin/env python3
"""Black-box test of the signed ZIP runtime and loopback HTTP boundary."""

from __future__ import annotations

import argparse
import base64
import hashlib
import http.client
import json
import os
import secrets
import select
import shutil
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
import zipfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urlsplit


DEVICE_COUNT = 0
HEALTH_TIMEOUT_SECONDS = 40
HTTP_TIMEOUT_SECONDS = 10
SOURCES = ("fixture_a", "fixture_b")

FORBIDDEN_GET_PATHS = (
    "/sources/fixture_a/v1/auth/complete",
    "/sources/fixture_a/v1/account/records",
    "/api/v1/account/fanqie/library",
    "/api/v1/books/123/directory/fanqie",
    "/api/v1/account/fanqie/history",
    "/api/v1/chapters/123",
    "/api/v1/chapters/123/",
    "/api/v1/chapters/123/timeline",
    "/api/v1/chapters/123/timepoints",
    "/src/x",
    "/src/",
    "/api/v1/shuqi/chapter",
    "/api/v1/shuqi/search/",
    "/api/v1/comments/1/digg",
    "/api/v1/books/123/reviews",
    "/api/v1/books/123/tones",
    "/api/v1/books/123/share",
    "/api/v1/manga/1",
    "/api/v1/series/1",
    "/api/v1/videos/1",
    "/api/v1/search",
    "/api/v1/search/",
    "/api/v1/authors/1",
    "/api/v1/items/1",
    "/api/v1/books/123/video-match",
    "/api/v1/books/123/chapters/summary",
    "/api/v1/audio/books/123",
    "/api/v1/audio/books/123/",
    "/api/v1/audio/books/123/chapters/456",
    "/api/v1/audio/play",
    "/api/v1/audio/wkcontent/123",
)

RAW_FORBIDDEN_GET_PATHS = (
    "/api/v1/books/123%2Fchapters",
    "/api/v1/books/123%2f..%2fchapters",
    "/api/v1/books/123%5Cchapters",
    "/api/v1/books/123%252Fchapters",
    "/api/v1/books/123/detail%2F..%2F..%2Fchapters",
    "/api/v1/%62ooks/123",
    "/sources/%66ixture_a/v1/search",
    "/sources/fixture_a/v1/%61uth/complete",
    "/api/v1/chapters/123?api=books&book_id=123",
)

METHOD_PATH = "/api/v1/books/123"
FORBIDDEN_METHODS = ("POST", "HEAD", "PUT", "PATCH", "DELETE", "OPTIONS")


class SmokeError(RuntimeError):
    """A smoke-test failure whose message is safe to write to evidence."""


def log(message: str) -> None:
    print(f"[service-smoke] {message}", flush=True)


def free_tcp_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def write_json(path: Path, value: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        json.dumps(value, indent=2, ensure_ascii=True) + "\n",
        encoding="utf-8",
    )


def sha256_file(path: Path) -> Tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    with path.open("rb") as source:
        while True:
            chunk = source.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
            size += len(chunk)
    return digest.hexdigest(), size


def build_fixtures(root: Path) -> List[Path]:
    """Sign isolated test guests with a throwaway Ed25519 key."""
    source = Path(__file__).resolve().parents[1] / "rust/tests/fixtures/service_plugin.rs"
    private = root / "test-ed25519.pem"
    public = root / "test-ed25519.der"
    openssl = shutil.which("openssl")
    rustc = shutil.which("rustc")
    if not openssl or not rustc:
        raise SmokeError("openssl and rustc with wasm32-wasip1 are required")
    run = lambda command, **options: subprocess.run(command, check=True, timeout=30, **options)
    run([openssl, "genpkey", "-algorithm", "ED25519", "-out", str(private)])
    run([openssl, "pkey", "-in", str(private), "-pubout", "-outform", "DER", "-out", str(public)])
    spki = public.read_bytes()
    if len(spki) != 44 or spki[:12] != bytes.fromhex("302a300506032b6570032100"):
        raise SmokeError("invalid Ed25519 fixture public key")
    publisher = base64.b64encode(spki[12:]).decode()
    archives = []
    for name in SOURCES:
        wasm = root / f"{name}.wasm"
        run(
            [rustc, "--target", "wasm32-wasip1", "--crate-type", "cdylib",
             "--edition", "2021", "-O", "-C", "strip=symbols", str(source), "-o", str(wasm)],
            env={**os.environ, "FQ_SERVICE_FIXTURE_ID": name},
        )
        manifest = root / "manifest.json"
        signature = root / "manifest.sig"
        manifest.write_text(json.dumps({
            "manifestVersion": 1,
            "apiVersion": 1,
            "sourceId": name,
            "name": name,
            "version": "1.0.0",
            "protocol": "json-v1",
            "httpsHosts": [],
            "publisher": publisher,
            "moduleSha256": hashlib.sha256(wasm.read_bytes()).hexdigest(),
        }), encoding="utf-8")
        run([openssl, "pkeyutl", "-sign", "-rawin", "-inkey", str(private),
             "-in", str(manifest), "-out", str(signature)])
        archive = root / f"{name}.zip"
        with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as package:
            package.write(manifest, "manifest.json")
            package.write(signature, "manifest.sig")
            package.write(wasm, "source.wasm")
        archives.append(archive)
    return archives


class TlsProxyServer(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(
        self,
        backend_port: int,
        certificate: Path,
        private_key: Path,
    ) -> None:
        self.backend = ("127.0.0.1", backend_port)
        self.tls_context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.tls_context.load_cert_chain(
            certfile=str(certificate),
            keyfile=str(private_key),
        )
        super().__init__(("127.0.0.1", 0), TlsProxyHandler)


class TlsProxyHandler(socketserver.BaseRequestHandler):
    def handle(self) -> None:
        try:
            self.request.settimeout(HTTP_TIMEOUT_SECONDS)
            client = self.server.tls_context.wrap_socket(
                self.request,
                server_side=True,
            )
        except (OSError, ssl.SSLError):
            return

        backend: Optional[socket.socket] = None
        try:
            backend = socket.create_connection(
                self.server.backend,
                timeout=HTTP_TIMEOUT_SECONDS,
            )
            client.settimeout(HTTP_TIMEOUT_SECONDS)
            backend.settimeout(HTTP_TIMEOUT_SECONDS)
            self._forward_request(client, backend)
            self._relay(client, backend)
        except (OSError, ssl.SSLError):
            return
        finally:
            for stream in (client, backend):
                if stream is None:
                    continue
                try:
                    stream.close()
                except OSError:
                    pass

    def _forward_request(
        self,
        client: ssl.SSLSocket,
        backend: socket.socket,
    ) -> None:
        request = bytearray()
        while b"\r\n\r\n" not in request:
            chunk = client.recv(65536)
            if not chunk:
                raise OSError("client closed before request headers")
            request.extend(chunk)
            if len(request) > 65536:
                raise OSError("request headers too large")

        head, separator, remainder = bytes(request).partition(b"\r\n\r\n")
        lines = head.split(b"\r\n")
        if not lines or not lines[0]:
            raise OSError("empty request")

        rewritten = [lines[0]]
        host_written = False
        for line in lines[1:]:
            if line.lower().startswith(b"host:"):
                if not host_written:
                    rewritten.append(
                        f"Host: 127.0.0.1:{self.server.backend[1]}".encode("ascii")
                    )
                    host_written = True
                continue
            rewritten.append(line)
        if not host_written:
            rewritten.append(
                f"Host: 127.0.0.1:{self.server.backend[1]}".encode("ascii")
            )

        backend.sendall(b"\r\n".join(rewritten) + separator + remainder)

    @staticmethod
    def _relay(client: ssl.SSLSocket, backend: socket.socket) -> None:
        peers = {client: backend, backend: client}
        open_reads = {client, backend}
        while open_reads:
            readable, _, _ = select.select(
                list(open_reads),
                [],
                [],
                HTTP_TIMEOUT_SECONDS,
            )
            if not readable:
                return
            for source in readable:
                try:
                    data = source.recv(65536)
                except (OSError, ssl.SSLError):
                    return
                destination = peers[source]
                if not data:
                    open_reads.discard(source)
                    try:
                        destination.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass
                    continue
                try:
                    destination.sendall(data)
                except OSError:
                    return


def generate_tls_certificate(root: Path) -> Tuple[Path, Path]:
    openssl = shutil.which("openssl")
    if openssl is None:
        raise SmokeError("openssl is required to create the local test certificate")

    config_path = root / "openssl.cnf"
    certificate = root / "certificate.pem"
    private_key = root / "private-key.pem"
    config_path.write_text(
        "\n".join(
            (
                "[req]",
                "prompt = no",
                "distinguished_name = distinguished_name",
                "x509_extensions = extensions",
                "",
                "[distinguished_name]",
                "CN = 127.0.0.1",
                "",
                "[extensions]",
                "subjectAltName = IP:127.0.0.1",
                "basicConstraints = critical,CA:TRUE",
                "keyUsage = critical,digitalSignature,keyEncipherment,keyCertSign",
                "extendedKeyUsage = serverAuth",
                "",
            )
        ),
        encoding="ascii",
    )

    result = subprocess.run(
        [
            openssl,
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-sha256",
            "-nodes",
            "-days",
            "1",
            "-config",
            str(config_path),
            "-keyout",
            str(private_key),
            "-out",
            str(certificate),
        ],
        cwd=str(root),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=30,
        check=False,
    )
    if result.returncode != 0:
        raise SmokeError("openssl failed to create the local test certificate")
    os.chmod(private_key, 0o600)
    return certificate, private_key


def start_server_thread(
    server: Any,
    name: str,
) -> threading.Thread:
    thread = threading.Thread(
        target=server.serve_forever,
        name=name,
        daemon=True,
    )
    thread.start()
    return thread


def stop_server(server: Any, thread: threading.Thread) -> None:
    try:
        server.shutdown()
    except Exception:
        pass
    try:
        server.server_close()
    except Exception:
        pass
    thread.join(timeout=5)


def start_service(command: List[str], root: Path, port: int) -> subprocess.Popen[bytes]:
    return subprocess.Popen(
        [*command, "--listen", f"127.0.0.1:{port}"],
        cwd=str(root),
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def stop_service(process: Optional[subprocess.Popen[bytes]]) -> None:
    if process is None:
        return
    if process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=5)
        return
    except subprocess.TimeoutExpired:
        pass
    process.kill()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        pass


def assert_non_loopback_refused(command: List[str], root: Path) -> None:
    result = subprocess.run([*command, "--listen", "0.0.0.0:0"],
                            cwd=str(root), capture_output=True, timeout=10)
    if result.returncode == 0 or b"loopback" not in result.stderr:
        raise SmokeError(f"non-loopback listener was not refused (exit {result.returncode})")


def http_request(
    method: str,
    path: str,
    port: int,
    *,
    use_tls: bool,
) -> Tuple[int, bytes]:
    scheme = "https" if use_tls else "http"
    url = f"{scheme}://127.0.0.1:{port}{path}"
    data = b"" if method not in ("GET", "HEAD") else None
    request = urllib.request.Request(
        url,
        data=data,
        method=method,
        headers={"Accept": "application/json", "Connection": "close"},
    )

    handlers: List[Any] = [urllib.request.ProxyHandler({})]
    if use_tls:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE
        handlers.append(urllib.request.HTTPSHandler(context=context))
    opener = urllib.request.build_opener(*handlers)

    try:
        with opener.open(request, timeout=HTTP_TIMEOUT_SECONDS) as response:
            return response.status, response.read(65536)
    except urllib.error.HTTPError as exc:
        try:
            body = exc.read(65536)
        except (OSError, http.client.HTTPException):
            body = b""
        finally:
            exc.close()
        return exc.code, body
    except (
        OSError,
        ssl.SSLError,
        http.client.HTTPException,
        urllib.error.URLError,
    ) as exc:
        raise SmokeError(
            f"{method} {path} transport failed ({type(exc).__name__})"
        ) from exc


def raw_http_status(
    port: int,
    target: str,
    *,
    host: Optional[str] = None,
    origin: Optional[str] = None,
) -> int:
    connection = http.client.HTTPConnection(
        "127.0.0.1",
        port,
        timeout=HTTP_TIMEOUT_SECONDS,
    )
    try:
        connection.putrequest(
            "GET",
            target,
            skip_host=True,
            skip_accept_encoding=True,
        )
        connection.putheader("Host", host or f"127.0.0.1:{port}")
        connection.putheader("Accept", "application/json")
        connection.putheader("Connection", "close")
        if origin:
            connection.putheader("Origin", origin)
        connection.endheaders()
        response = connection.getresponse()
        response.read(65536)
        return response.status
    except (OSError, http.client.HTTPException) as exc:
        raise SmokeError(
            f"raw GET {target} transport failed ({type(exc).__name__})"
        ) from exc
    finally:
        connection.close()


def health_devices(body: bytes) -> Optional[int]:
    try:
        payload = json.loads(body.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return None
    if not isinstance(payload, dict):
        return None
    devices = payload.get("devices")
    return devices if isinstance(devices, int) else None


def wait_for_health(process: subprocess.Popen[bytes], port: int) -> None:
    deadline = time.monotonic() + HEALTH_TIMEOUT_SECONDS
    last_state = "not reachable"
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise SmokeError(
                f"service exited before becoming healthy (exit {process.returncode})"
            )
        try:
            status, body = http_request("GET", "/health", port, use_tls=False)
        except SmokeError:
            time.sleep(0.25)
            continue
        if status == 200:
            devices = health_devices(body)
            if devices == DEVICE_COUNT:
                return
            last_state = f"status 200 with devices={devices!r}"
        else:
            last_state = f"status {status}"
        time.sleep(0.25)
    raise SmokeError(f"service health was not ready: {last_state}")


def record_check(
    checks: List[Dict[str, Any]],
    phase: str,
    method: str,
    path: str,
    expected_status: int,
    actual_status: int,
) -> None:
    checks.append(
        {
            "phase": phase,
            "method": method,
            "path": path,
            "expected_status": expected_status,
            "status": actual_status,
            "passed": actual_status == expected_status,
        }
    )


def run_smoke(args: argparse.Namespace, root: Path, evidence: Dict[str, Any]) -> None:
    binary = Path(args.binary).resolve()
    if not binary.is_file():
        raise SmokeError(f"service binary not found: {binary}")
    digest, size = sha256_file(binary)
    evidence["binary"] = {"path": str(binary), "sha256": digest, "size": size}

    key = root / "storage.key"
    key.write_bytes(base64.b64encode(secrets.token_bytes(32)))
    command = [str(binary), "--plugin-dir", str(root / "plugins"), "--storage-key-file", str(key)]
    archives = build_fixtures(root)
    assert_non_loopback_refused(command, root)
    checks: List[Dict[str, Any]] = []
    evidence["checks"] = checks

    def admin(*args: str, ok: bool = True) -> Any:
        reply = subprocess.run([*command, *args], cwd=root, capture_output=True, timeout=30)
        if (reply.returncode == 0) != ok:
            raise SmokeError(f"unexpected {args[0]} result: {reply.stderr.decode('utf-8', 'replace')}")
        return json.loads(reply.stdout) if ok else None

    def check(phase: str, method: str, path: str, port: int, status: int, *, tls=False, body=None) -> None:
        actual, data = http_request(method, path, port, use_tls=tls)
        record_check(checks, phase, method, path, status, actual)
        if body is not None:
            checks[-1]["passed"] &= json.loads(data) == body

    def phase(name: str, status: int) -> None:
        port = free_tcp_port()
        process = start_service(command, root, port)
        try:
            wait_for_health(process, port)
            for source in SOURCES:
                check(name, "GET", f"/sources/{source}/v1/search", port, status,
                      body={"sourceId": source, "items": []} if status == 200 else None)
            check(name, "GET", METHOD_PATH, port, 503)
            if name != "installed":
                return
            admin("plugin-list", ok=False)
            for source in SOURCES:
                path = f"/sources/{source}/v1/search"
                check("plugin_error", "GET", path + "?error=1", port, 422,
                      body={"sourceId": source, "error": "fixture rejection"})
                check("plugin_trap", "GET", path + "?trap=1", port, 503)
                check("plugin_recovers", "GET", path, port, 200, body={"sourceId": source, "items": []})
            certificate, private_key = generate_tls_certificate(root)
            proxy = TlsProxyServer(port, certificate, private_key)
            thread = start_server_thread(proxy, "service-smoke-tls")
            try:
                tls_port = int(proxy.server_address[1])
                check("https_health", "GET", "/health", tls_port, 200, tls=True,
                      body={"status": "ok", "devices": 0})
                check("https_read", "GET", f"/sources/{SOURCES[0]}/v1/meta", tls_port, 200, tls=True,
                      body={"sourceId": SOURCES[0], "apiVersion": 1})
                for method in FORBIDDEN_METHODS:
                    check("method_boundary", method, METHOD_PATH, tls_port, 405, tls=True)
            finally:
                stop_server(proxy, thread)
            for path in FORBIDDEN_GET_PATHS:
                check("forbidden_read", "GET", path, port, 404)
            for path in RAW_FORBIDDEN_GET_PATHS:
                record_check(checks, "raw_forbidden_read", "GET", path, 404, raw_http_status(port, path))
            for label, headers in [
                ("foreign host", {"host": "evil.example"}),
                ("wrong port", {"host": f"127.0.0.1:{port + 1}"}),
                ("foreign origin", {"origin": "http://evil.example"}),
            ]:
                record_check(checks, "authority_boundary", "GET", label, 403,
                             raw_http_status(port, METHOD_PATH, **headers))
        finally:
            stop_service(process)

    phase("missing", 503)
    for source, archive in zip(SOURCES, archives):
        if admin("plugin-inspect", str(archive))["sourceId"] != source:
            raise SmokeError("plugin inspection returned a different source")
        admin("plugin-install", str(archive))
    if [item["sourceId"] for item in admin("plugin-list")] != list(SOURCES):
        raise SmokeError("installed plugin list differs from the fixtures")
    if admin("plugin-post", SOURCES[0], "/api/v1/comments/1/replies")["sourceId"] != SOURCES[0]:
        raise SmokeError("local write did not reach the selected plugin")
    phase("installed", 200)
    for source in SOURCES:
        admin("plugin-remove", source)
    if admin("plugin-list"):
        raise SmokeError("plugins remained installed after removal")
    phase("removed", 503)

    failed = [item for item in checks if not item["passed"]]
    if failed:
        raise SmokeError(f"failed HTTP checks: {failed}")
    log(f"service checks passed ({len(checks)} checks)")


def parse_args(argv: Optional[List[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Test the signed ZIP runtime and the standalone HTTP boundary.",
    )
    parser.add_argument(
        "--binary",
        required=True,
        help="Path to the fqapi_server release binary.",
    )
    parser.add_argument(
        "--evidence",
        required=True,
        help="Path for the JSON evidence file.",
    )
    return parser.parse_args(argv)


def write_evidence(path: Path, evidence: Dict[str, Any]) -> None:
    write_json(path, evidence)


def main(argv: Optional[List[str]] = None) -> int:
    args = parse_args(argv)
    evidence: Dict[str, Any] = {
        "schema_version": 1,
        "generated_at": datetime.now(timezone.utc)
        .isoformat()
        .replace("+00:00", "Z"),
        "passed": False,
        "checks": [],
    }

    try:
        with tempfile.TemporaryDirectory(prefix="fq-service-smoke-") as temp_dir:
            run_smoke(args, Path(temp_dir), evidence)
        evidence["passed"] = True
        log("smoke passed")
    except BaseException as exc:
        if isinstance(exc, SmokeError):
            message = str(exc)
        else:
            message = type(exc).__name__
        evidence["error"] = message
        log(f"smoke failed: {message}")

    try:
        write_evidence(Path(args.evidence), evidence)
    except OSError as exc:
        evidence["passed"] = False
        log(f"could not write evidence ({type(exc).__name__})")
        return 1
    return 0 if evidence["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
