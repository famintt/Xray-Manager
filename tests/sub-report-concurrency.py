#!/usr/bin/env python3
"""Local-only CAS regressions for lib/sub-report.sh; Python stdlib only.

Run on Linux/WSL: python3 tests/sub-report-concurrency.py
Requires bash, curl, jq and sha256sum. SUB_REPORT_TEST_LIB selects an alternate
uploader. SUB_REPORT_TEST_TMPDIR selects a native Linux temporary parent. No
manager, VPS or public service is contacted; real curl is limited to the mock.
"""

import collections
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote, urlsplit

ADAPTERS = ("official", "native")
NAME = "shared-test"
REMOTE = "vless://11111111-1111-1111-1111-111111111111@203.0.113.8:443?type=tcp#same-name"
LOCAL_A = "vless://22222222-2222-2222-2222-222222222222@203.0.113.8:443?type=tcp#same-name"
LOCAL_B = "vless://33333333-3333-3333-3333-333333333333@203.0.113.8:443?type=tcp#same-name"
LOCAL_C = "vless://44444444-4444-4444-4444-444444444444@203.0.113.8:443?type=tcp#same-name"
OTHER = "vless://55555555-5555-5555-5555-555555555555@198.51.100.9:443?type=tcp#other"

# Stub dependencies only. HTTP, merging, conditional headers, locking, verification,
# snapshots, retry policy and upload dispatch remain the real implementation.
HARNESS = r'''#!/usr/bin/env bash
set -uo pipefail
umask 077
source "$SUB_REPORT_LIB"
command_exists() { command -v "$1" >/dev/null 2>&1; }
manager_env_or_setting() {
  local key="$1" fallback="${2-}"
  printf '%s' "${!key:-$fallback}"
}
manager_env_or_setting_raw() { manager_env_or_setting "$@"; }
sub_validate_base_url() {
  case "$1" in http://127.0.0.1:*) printf '%s' "$1";; *) return 99;; esac
}
sub_links_file() { printf '%s/links.txt' "$CLIENT_DIR"; }
sub_url_file() { printf '%s/url' "$CLIENT_DIR"; }
sub_machine() { printf '%s' "$CLIENT_ID"; }
sub_content_hash() { sha256sum "$1" | awk '{print $1}'; }
url_encode() { jq -nr --arg s "$1" '$s|@uri'; }
set_setting() { printf '%s\n' "$2" >"$CLIENT_DIR/settings/$1"; }
print_err() { printf 'ERROR: %s\n' "$*" >&2; }
print_warn() { printf 'WARN: %s\n' "$*" >&2; }
print_ok() { printf 'OK: %s\n' "$*"; }
curl() {
  local target="${@: -1}"
  case "$target" in
    "$sub_domain"/api/*) command curl --noproxy '*' --proxy '' "$@";;
    *) printf 'Forbidden non-mock URL: %s\n' "$target" >&2; return 99;;
  esac
}
case "${1:-upload}" in
  upload) sub_report_substore;;
  merge) sub_merge_lines "$2" "$3" "$4";;
  *) exit 99;;
esac
'''


def lines(*values):
    return "".join(value + "\n" for value in values)


def snapshot_key(base, adapter, name):
    return hashlib.sha256(lines(base, adapter, name).encode()).hexdigest()


class MockStore:
    """Versioned official/native resources with an initial-read rendezvous."""

    def __init__(self, resources, *, rendezvous=None, conflict=412,
                 etag="strong", persistent=False):
        self.resources = dict(resources)
        self.versions = {key: 1 for key in resources}
        self.rendezvous = rendezvous
        self.barrier = threading.Barrier(2) if rendezvous else None
        self.first_readers = set()
        self.conflict = conflict
        self.etag_mode = etag
        self.persistent = persistent
        self.events = []
        self.errors = []
        self.lock = threading.Lock()
        store = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def reply(self, status, payload, etag=None):
                body = json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                if etag is not None:
                    self.send_header("eTaG", etag)
                self.end_headers()
                self.wfile.write(body)

            def route(self):
                path = urlsplit(self.path).path
                if path == "/api/subs":
                    return "official", None
                if path == "/api/sources":
                    return "native", None
                for prefix, adapter in (("/api/sub/", "official"),
                                        ("/api/sources/", "native")):
                    if path.startswith(prefix):
                        return adapter, unquote(path[len(prefix):])
                return None, None

            def event(self, status, *, key=None, content=None, etag=None,
                      initial=False):
                return {"method": self.command, "path": self.path,
                        "client": self.headers.get("Authorization", ""),
                        "status": status, "key": key, "content": content,
                        "etag": etag, "initial": initial,
                        "if_match": self.headers.get("If-Match"),
                        "if_none_match": self.headers.get("If-None-Match")}

            def do_GET(self):
                prefix = "/api/link/source/"
                if urlsplit(self.path).path.startswith(prefix):
                    name = unquote(urlsplit(self.path).path[len(prefix):])
                    with store.lock:
                        store.events.append(self.event(200))
                    self.reply(200, {"status": "success", "data": {
                        "url": store.base + "/download/" + name}})
                    return
                adapter, name = self.route()
                key = (adapter, name)
                if adapter is None or name is None:
                    with store.lock:
                        store.errors.append("Unexpected GET " + self.path)
                    self.reply(404, {"status": "error"})
                    return
                with store.lock:
                    content = store.resources.get(key)
                    etag = store.response_etag(key) if content is not None else None
                    client = self.headers.get("Authorization", "")
                    initial = (key == store.rendezvous
                               and client not in store.first_readers)
                    if initial:
                        store.first_readers.add(client)
                    status = 200 if content is not None else 404
                    store.events.append(self.event(status, key=key, content=content,
                                                    etag=etag, initial=initial))
                # Freeze both bodies and validators BEFORE releasing either client.
                if initial:
                    try:
                        store.barrier.wait(timeout=8)
                    except threading.BrokenBarrierError:
                        with store.lock:
                            store.errors.append("Both clients did not reach initial GET")
                        self.reply(503, {"status": "error"})
                        return
                if content is None:
                    self.reply(404, {"status": "error", "error": {
                        "code": "SUBSCRIPTION_NOT_FOUND"}})
                else:
                    self.reply(200, store.envelope(key, content), etag)

            def write_resource(self):
                adapter, name = self.route()
                try:
                    payload = json.loads(self.rfile.read(
                        int(self.headers.get("Content-Length", "0"))))
                except ValueError:
                    self.reply(400, {"status": "error"})
                    return
                if self.command == "POST":
                    name = payload.get("name")
                key = (adapter, name)
                content = payload.get("content")
                with store.lock:
                    if adapter is None or not name or not isinstance(content, str):
                        store.errors.append("Invalid write payload or route")
                        status = 400
                    elif self.command == "POST" and (
                            self.headers.get("If-None-Match") != "*"
                            or self.headers.get("If-Match") is not None):
                        store.errors.append("POST omitted If-None-Match: *")
                        status = 428
                    elif self.command == "PATCH" and (
                            not self.headers.get("If-Match")
                            or self.headers.get("If-None-Match") is not None):
                        store.errors.append("PATCH omitted its exclusive If-Match")
                        status = 428
                    elif store.persistent:
                        count = len(store.writes()) + 1
                        store.resources[key] = store.resources.get(key, "") + lines(
                            "external-writer-" + str(count))
                        store.versions[key] = store.versions.get(key, 0) + 1
                        status = store.conflict
                    elif self.command == "POST" and key in store.resources:
                        status = store.conflict
                    elif self.command == "PATCH" and (
                            self.headers.get("If-Match") != store.strong_etag(key)):
                        status = store.conflict
                    else:
                        store.resources[key] = content
                        store.versions[key] = store.versions.get(key, 0) + 1
                        status = 201 if self.command == "POST" else 200
                    store.events.append(self.event(status, key=key, content=content))
                    response = (store.envelope(key, content) if status in (200, 201)
                                else {"status": "error", "error": {
                                    "code": ("DUPLICATE_KEY" if self.command == "POST"
                                             else "VERSION_CONFLICT")}})
                self.reply(status, response)

            do_POST = write_resource
            do_PATCH = write_resource

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.base = "http://127.0.0.1:" + str(self.server.server_port)
        self.thread = threading.Thread(target=self.server.serve_forever,
                                       kwargs={"poll_interval": 0.05}, daemon=True)

    def strong_etag(self, key):
        return '"revision-' + str(self.versions.get(key, 0)) + '"'

    def response_etag(self, key):
        if self.etag_mode == "missing":
            return None
        if self.etag_mode == "weak":
            return "W/" + self.strong_etag(key)
        if self.etag_mode == "unquoted":
            return self.strong_etag(key).strip('"')
        return self.strong_etag(key)

    @staticmethod
    def envelope(key, content):
        adapter, name = key
        data = {"name": name, "content": content}
        if adapter == "official":
            data["source"] = "local"
        else:
            data.update(id=name, type="local")
        return {"status": "success", "data": data}

    def writes(self):
        return [e for e in self.events if e["method"] in ("POST", "PATCH")]

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_args):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)


class SubscriptionConcurrencyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        for executable in ("bash", "curl", "jq", "sha256sum"):
            if not shutil.which(executable):
                raise RuntimeError("Required executable unavailable: " + executable)
        temp_parent = os.environ.get("SUB_REPORT_TEST_TMPDIR", tempfile.gettempdir())
        if str(Path(temp_parent).resolve()).startswith("/mnt/"):
            raise RuntimeError("Select a native Linux temporary directory, not /mnt")
        cls.suite_tmp = tempfile.TemporaryDirectory(
            prefix="sub-report-concurrency-", dir=temp_parent)
        cls.addClassCleanup(cls.suite_tmp.cleanup)
        cls.suite_root = Path(cls.suite_tmp.name)
        source = Path(os.environ.get("SUB_REPORT_TEST_LIB", str(
            Path(__file__).resolve().parents[1] / "lib" / "sub-report.sh")))
        code = source.read_bytes()
        cls.library = cls.suite_root / "sub-report.sh"
        cls.library.write_bytes(code)
        cls.harness = cls.suite_root / "harness.sh"
        cls.harness.write_text(HARNESS, encoding="utf-8", newline="\n")
        print("\nUploader under test sha256=" + hashlib.sha256(code).hexdigest(), flush=True)

    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="case-", dir=self.suite_root)
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def client(self, name, content):
        directory = Path(tempfile.mkdtemp(prefix=name + "-", dir=self.root))
        (directory / "settings").mkdir()
        (directory / "tmp").mkdir()
        (directory / "links.txt").write_text(content, encoding="utf-8", newline="\n")
        return directory

    def environment(self, client, server, adapter, *, name=NAME, cas="etag"):
        return {"PATH": os.environ["PATH"], "HOME": str(client),
                "LC_ALL": "C.UTF-8", "TMPDIR": str(client / "tmp"),
                "SUB_REPORT_LIB": str(self.library), "CLIENT_DIR": str(client),
                "CLIENT_ID": client.name, "sub_domain": server.base,
                "sub_api": adapter, "sub_token": client.name,
                "sub_shared": "1", "sub_shared_name": name,
                "sub_shared_cas": cas, "sub_target": "SingBox",
                "sub_request_timeout": "8", "sub_connect_timeout": "2"}

    def start(self, client, server, adapter, **kwargs):
        process = subprocess.Popen(["bash", "--noprofile", "--norc", str(self.harness)],
                                   cwd=client, env=self.environment(
                                       client, server, adapter, **kwargs),
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                   text=True)
        self.addCleanup(self.stop, process)
        return process

    @staticmethod
    def stop(process):
        if process.poll() is None:
            process.kill()
            process.communicate()

    def finish(self, process):
        try:
            stdout, stderr = process.communicate(timeout=25)
        except subprocess.TimeoutExpired:
            process.kill()
            stdout, stderr = process.communicate()
            self.fail("Uploader timed out:\n" + stdout + stderr)
        return process.returncode, stdout, stderr

    def upload(self, client, server, adapter, **kwargs):
        return self.finish(self.start(client, server, adapter, **kwargs))

    @staticmethod
    def committed_state(client):
        paths = list((client / "settings").iterdir())
        paths += list(client.glob("last-uploaded*.txt"))
        if (client / "url").exists():
            paths.append(client / "url")
        return {str(p.relative_to(client)): p.read_bytes() for p in paths}

    def seed_success(self, client, server, adapter):
        (client / ("last-uploaded-" + snapshot_key(
            server.base, adapter, NAME) + ".txt")).write_text(lines(OTHER))
        for key in ("sub_hash", "sub_links_hash", "sub_url", "sub_shared"):
            (client / "settings" / key).write_text("previous-success\n")
        (client / "url").write_text("previous-success-url\n")

    def assert_success(self, result, client):
        self.assertEqual(result[0], 0, "Uploader failed:\n" + result[1] + result[2])
        digest = hashlib.sha256((client / "links.txt").read_bytes()).hexdigest()
        for key in ("sub_hash", "sub_links_hash"):
            self.assertEqual((client / "settings" / key).read_text().strip(), digest)
        self.assertEqual((client / "settings" / "sub_shared").read_text().strip(), "1")
        snapshots = list(client.glob("last-uploaded-*.txt"))
        self.assertTrue(snapshots, "No partitioned successful snapshot was saved")
        self.assertIn((client / "links.txt").read_bytes(),
                      [path.read_bytes() for path in snapshots])
        self.assertFalse(list(client.glob(".report.*")), "Upload work directory leaked")

    def assert_failed_without_commit(self, result, client, before):
        self.assertNotEqual(result[0], 0, "Unsafe upload unexpectedly succeeded")
        self.assertEqual(self.committed_state(client), before,
                         "A failed upload changed successful hashes/snapshots/settings")
        self.assertFalse(list(client.glob(".report.*")), "Upload work directory leaked")

    def test_concurrent_updates_keep_remote_and_both_clients(self):
        for adapter in ADAPTERS:
            for conflict in (409, 412):
                with self.subTest(adapter=adapter, conflict=conflict):
                    key = (adapter, NAME)
                    with MockStore({key: lines(REMOTE)}, rendezvous=key,
                                   conflict=conflict) as server:
                        clients = [self.client("A", lines(LOCAL_A)),
                                   self.client("B", lines(LOCAL_B))]
                        processes = [self.start(c, server, adapter) for c in clients]
                        for client, process in zip(clients, processes):
                            self.assert_success(self.finish(process), client)
                        self.assertEqual(collections.Counter(server.resources[key].splitlines()),
                                         collections.Counter([REMOTE, LOCAL_A, LOCAL_B]))
                        initial = [e for e in server.events if e["initial"]]
                        self.assertEqual(len(initial), 2)
                        self.assertEqual([e["etag"] for e in initial],
                                         ['"revision-1"', '"revision-1"'])
                        self.assertEqual([e["content"] for e in initial],
                                         [lines(REMOTE), lines(REMOTE)])
                        writes = server.writes()
                        self.assertEqual(len(writes), 3, server.events)
                        self.assertEqual(sum(e["status"] == conflict for e in writes), 1)
                        rejected = next(e for e in writes if e["status"] == conflict)
                        retry = writes[-1]
                        self.assertEqual(retry["client"], rejected["client"])
                        self.assertEqual(retry["if_match"], '"revision-2"')
                        self.assertEqual(collections.Counter(retry["content"].splitlines()),
                                         collections.Counter([REMOTE, LOCAL_A, LOCAL_B]))
                        self.assertTrue(all(e["method"] == "PATCH" for e in writes))
                        self.assertEqual(server.errors, [])

    def test_concurrent_creates_use_if_none_match_then_reread(self):
        for adapter in ADAPTERS:
            for conflict in (409, 412):
                with self.subTest(adapter=adapter, conflict=conflict):
                    key = (adapter, NAME)
                    with MockStore({}, rendezvous=key, conflict=conflict) as server:
                        clients = [self.client("A", lines(LOCAL_A)),
                                   self.client("B", lines(LOCAL_B))]
                        processes = [self.start(c, server, adapter) for c in clients]
                        for client, process in zip(clients, processes):
                            self.assert_success(self.finish(process), client)
                        self.assertEqual(collections.Counter(server.resources[key].splitlines()),
                                         collections.Counter([LOCAL_A, LOCAL_B]))
                        self.assertEqual([e["status"] for e in server.events if e["initial"]],
                                         [404, 404])
                        writes = server.writes()
                        self.assertEqual(len(writes), 3, server.events)
                        creates = [e for e in writes if e["method"] == "POST"]
                        self.assertEqual(len(creates), 2)
                        self.assertTrue(all(e["if_none_match"] == "*" for e in creates))
                        self.assertEqual(sorted(e["status"] for e in creates), [201, conflict])
                        self.assertEqual(writes[-1]["method"], "PATCH")
                        self.assertEqual(writes[-1]["if_match"], '"revision-1"')
                        self.assertEqual(collections.Counter(writes[-1]["content"].splitlines()),
                                         collections.Counter([LOCAL_A, LOCAL_B]))
                        self.assertEqual(server.errors, [])

    def test_shared_requires_explicit_cas_without_committing_state(self):
        for adapter in ADAPTERS:
            for cas in ("", "off"):
                for seeded in (False, True):
                    with self.subTest(adapter=adapter, cas=cas, seeded=seeded):
                        key = (adapter, NAME)
                        with MockStore({key: lines(REMOTE)}) as server:
                            client = self.client("disabled", lines(LOCAL_A))
                            if seeded:
                                self.seed_success(client, server, adapter)
                            before = self.committed_state(client)
                            result = self.upload(client, server, adapter, cas=cas)
                            self.assert_failed_without_commit(result, client, before)
                            self.assertEqual(server.writes(), [])
                            self.assertEqual(server.resources[key], lines(REMOTE))
                            self.assertEqual(server.errors, [])

    def test_missing_weak_or_malformed_etag_never_writes_or_commits(self):
        for adapter in ADAPTERS:
            for etag in ("missing", "weak", "unquoted"):
                for seeded in (False, True):
                    with self.subTest(adapter=adapter, etag=etag, seeded=seeded):
                        key = (adapter, NAME)
                        with MockStore({key: lines(REMOTE)}, etag=etag) as server:
                            client = self.client("no-strong-etag", lines(LOCAL_A))
                            if seeded:
                                self.seed_success(client, server, adapter)
                            before = self.committed_state(client)
                            result = self.upload(client, server, adapter)
                            self.assert_failed_without_commit(result, client, before)
                            self.assertEqual(server.writes(), [])
                            self.assertEqual(server.resources[key], lines(REMOTE))
                            self.assertEqual(server.errors, [])

    def test_persistent_conflicts_stop_at_three_fresh_merges_without_commit(self):
        for adapter in ADAPTERS:
            for conflict in (409, 412):
                for seeded in (False, True):
                    with self.subTest(adapter=adapter, conflict=conflict, seeded=seeded):
                        key = (adapter, NAME)
                        with MockStore({key: lines(REMOTE)}, conflict=conflict,
                                       persistent=True) as server:
                            client = self.client("always-conflicting", lines(LOCAL_A))
                            if seeded:
                                self.seed_success(client, server, adapter)
                            before = self.committed_state(client)
                            result = self.upload(client, server, adapter)
                            self.assert_failed_without_commit(result, client, before)
                            writes = server.writes()
                            self.assertEqual(len(writes), 3, server.events)
                            self.assertEqual([e["status"] for e in writes], [conflict] * 3)
                            self.assertEqual([e["if_match"] for e in writes],
                                             ['"revision-1"', '"revision-2"', '"revision-3"'])
                            for index, event in enumerate(writes):
                                expected = [REMOTE, LOCAL_A] + [
                                    "external-writer-" + str(n) for n in range(1, index + 1)]
                                self.assertEqual(collections.Counter(event["content"].splitlines()),
                                                 collections.Counter(expected))
                            self.assertNotIn(LOCAL_A, server.resources[key].splitlines())
                            self.assertEqual(len([e for e in server.events
                                                  if e["method"] == "GET"]), 3)
                            self.assertEqual(server.errors, [])

    def test_successful_snapshots_are_partitioned_by_base_api_and_name(self):
        for dimension in ("base", "api", "name"):
            with self.subTest(dimension=dimension):
                origin_key = ("official", NAME)
                target_key = ("native" if dimension == "api" else "official",
                              "second-name" if dimension == "name" else NAME)
                with MockStore({origin_key: lines(REMOTE)}) as origin:
                    with MockStore({target_key: lines(REMOTE, LOCAL_A)}) as other_server:
                        target = other_server if dimension == "base" else origin
                        if dimension != "base":
                            origin.resources[target_key] = lines(REMOTE, LOCAL_A)
                            origin.versions[target_key] = 1
                        client = self.client("partition", lines(LOCAL_A))
                        legacy = client / "last-uploaded.txt"
                        legacy.write_text(lines(REMOTE))
                        self.assert_success(self.upload(client, origin, "official"), client)
                        first_snapshots = {p.name: p.read_bytes()
                                           for p in client.glob("last-uploaded-*.txt")}
                        (client / "links.txt").write_text(lines(LOCAL_B))
                        adapter, name = target_key
                        self.assert_success(self.upload(client, target, adapter, name=name), client)
                        self.assertEqual(collections.Counter(target.resources[target_key].splitlines()),
                                         collections.Counter([REMOTE, LOCAL_A, LOCAL_B]))
                        self.assertEqual(len(list(client.glob("last-uploaded-*.txt"))), 2)
                        for filename, body in first_snapshots.items():
                            self.assertEqual((client / filename).read_bytes(), body)
                        (client / "links.txt").write_text(lines(LOCAL_C))
                        self.assert_success(self.upload(client, target, adapter, name=name), client)
                        self.assertEqual(collections.Counter(target.resources[target_key].splitlines()),
                                         collections.Counter([REMOTE, LOCAL_A, LOCAL_C]))
                        self.assertEqual(legacy.read_text(), lines(REMOTE))
                        self.assertEqual(origin.errors + other_server.errors, [])

    def test_merge_removes_only_previous_full_lines_with_same_name_and_ip(self):
        for previous in ("", lines(LOCAL_B)):
            with self.subTest(has_previous=bool(previous)):
                client = self.client("merge", lines(LOCAL_A, LOCAL_A))
                remote = client / "remote.txt"
                old = client / "previous.txt"
                remote.write_text(lines(REMOTE, LOCAL_B, REMOTE, LOCAL_A, OTHER))
                old.write_text(previous)
                env = {"PATH": os.environ["PATH"], "SUB_REPORT_LIB": str(self.library)}
                result = subprocess.run(["bash", "--noprofile", "--norc", str(self.harness),
                                         "merge", str(remote), str(client / "links.txt"), str(old)],
                                        cwd=client, env=env, text=True, capture_output=True,
                                        timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                expected = ([REMOTE, REMOTE, OTHER, LOCAL_A] if previous
                            else [REMOTE, LOCAL_B, REMOTE, OTHER, LOCAL_A])
                self.assertEqual(result.stdout.splitlines(), expected)


if __name__ == "__main__":
    unittest.main(verbosity=2)
