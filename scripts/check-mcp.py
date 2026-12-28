"""Exercise a built or bundled helper over real pipes with a private synthetic home."""

import datetime
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
EXAMPLES = ROOT / "docs" / "coordinator"
MODERN = "2026-07-28"
LEGACY = "2025-11-25"
PREFIX = "io.modelcontextprotocol/"
META = {PREFIX + "protocolVersion": MODERN, PREFIX + "clientCapabilities": {}}
CLIENT = {"name": "synthetic-private-client", "version": "1"}
LIMIT = 1024 * 1024


def read(name):
    return json.loads((EXAMPLES / (name + ".json")).read_text())


def frame(method, request_id=None, **params):
    message = {"jsonrpc": "2.0", "method": method, "params": params}
    if request_id is not None:
        message["id"] = request_id
    return json.dumps(message, separators=(",", ":")).encode() + b"\n"


def check(helper, home):
    support = home / "Library/Application Support"
    snapshot = support / "AgentMeter/status.json"
    snapshot.parent.mkdir(parents=True)
    ledger = support / "AgentMeterCoordinator"
    # Fail closed if Foundation ever ignores the test home. Apply only to
    # this child, never to the installed app or the caller's configuration.
    profile = r'''(version 1)
        (allow default)
        (deny file-read* (require-all
            (regex #"/AgentMeter/status\.json$" #"/AgentMeterCoordinator(/|$)")
            (require-not (subpath (param "HOME")))))'''
    command = ["/usr/bin/sandbox-exec", "-D", "HOME=" + str(home), "-p", profile,
               str(helper), "mcp", "--preferences", str(EXAMPLES / "routing-preferences.json"),
               "--quota-policy", str(EXAMPLES / "quota-policy.json")]
    env = {"HOME": str(home), "CFFIXED_USER_HOME": str(home), "PATH": "/usr/bin:/bin"}
    child = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             env=env, bufsize=0)
    pending = bytearray()

    def send(data):
        view = memoryview(data)
        while view:
            assert select.select([], [child.stdin], [], 5)[1], "blocked reading a request"
            view = view[os.write(child.stdin.fileno(), view[:4096]):]

    def receive(request_id=None, code=None, modern=True):
        while b"\n" not in pending:
            assert select.select([child.stdout], [], [], 5)[0], "no reply before EOF"
            chunk = os.read(child.stdout.fileno(), 16384)
            assert chunk, "premature EOF"
            pending.extend(chunk)
            assert len(pending) <= LIMIT + 16384
        end = pending.index(10)
        line = bytes(pending[:end])
        del pending[:end + 1]
        assert len(line) <= LIMIT and CLIENT["name"].encode() not in line
        response = json.loads(line)
        assert response["jsonrpc"] == "2.0" and response.get("id") == request_id
        if code:
            assert response["error"]["code"] == code and "result" not in response
            return response["error"]
        result = response["result"]
        if modern:
            assert result["resultType"] == "complete"
            assert result["_meta"][PREFIX + "serverInfo"]["name"] == "agentmeter-coordinator"
        else:
            assert "resultType" not in result
        if "structuredContent" in result:
            assert json.loads(result["content"][0]["text"]) == result["structuredContent"]
        return result

    try:
        initial = frame("server/discover", 1, _meta=META)
        send(initial[:7])
        send(initial[7:] + frame("tools/list", "two", _meta=META))
        assert receive(1)["supportedVersions"] == [MODERN, LEGACY]
        tools = receive("two")["tools"]
        assert [item["name"] for item in tools] == ["agentmeter_recommend", "agentmeter_preview"]
        assert all(item["annotations"]["readOnlyHint"] for item in tools)
        assert tools[1]["inputSchema"] == read("schemas/routing-queue.schema")
        send(frame("tools/list", 3))
        receive(3, -32602)
        send(frame("tools/list", 4, _meta={**META, PREFIX + "protocolVersion": "1900-01-01"}))
        assert receive(4, -32022)["data"] == {"requested": "1900-01-01", "supported": [MODERN, LEGACY]}
        send(frame("notifications/cancelled", requestId=4) + frame("unknown", 5, _meta=META))
        receive(5, -32601)
        send(b"{broken\n\xff\n" + b"x" * (LIMIT + 1) + b"\n")
        receive(code=-32700)
        receive(code=-32700)
        receive(code=-32600)
        send(frame("tools/call", 6, name="agentmeter_recommend", _meta=META))
        assert receive(6)["structuredContent"]["error"]["code"] == "snapshot_missing"

        data = read("status-total-limit")
        now = datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)

        def stamp(seconds):
            return (now + datetime.timedelta(seconds=seconds)).strftime("%Y-%m-%dT%H:%M:%SZ")

        data["generatedAt"] = stamp(0)
        for provider in data["providers"]:
            provider["asOf"] = stamp(-20)
            for window in provider["windows"]:
                window["resetsAt"] = stamp(1200)
        identity = data["providers"][0]["codexIdentity"]
        identity.update(observedAt=stamp(-30), expiresAt=stamp(240))
        snapshot.write_text(json.dumps(data))
        send(frame("tools/call", 7, name="agentmeter_recommend", _meta={**META, PREFIX + "clientInfo": CLIENT}))
        assert receive(7)["structuredContent"]["decision"] == "recommend"
        send(frame("tools/call", 8, name="agentmeter_preview", arguments=read("routing-queue"), _meta=META))
        decisions = receive(8)["structuredContent"]["decisions"]
        assert decisions[1]["routeIndex"] == 0 and "total_slots_full" in decisions[2]["blockedReasonCodes"]
        assert "retryGuidance" not in decisions[1]
        assert decisions[2]["retryGuidance"] == [{"routeIndexes": [1], "actions": ["wait_for_slot"]}]
        assert not ledger.exists()
        send(frame("tools/call", "bad-queue", name="agentmeter_preview", arguments={"path": "private"}, _meta=META))
        assert receive("bad-queue")["structuredContent"]["error"]["code"] == "invalid_routing_queue"
        snapshot.unlink()
        send(frame("tools/call", 9, name="agentmeter_preview", arguments=read("routing-queue"), _meta=META))
        assert receive(9)["structuredContent"]["error"]["code"] == "snapshot_missing"
        send(frame("initialize", 10, protocolVersion=LEGACY, capabilities={}, clientInfo=CLIENT))
        assert receive(10, modern=False)["protocolVersion"] == LEGACY
        send(frame("notifications/initialized") + frame("ping", 11) + frame("tools/list", 12))
        assert receive(11, modern=False) == {}
        assert receive(12, modern=False)["tools"] == tools
        send(frame("tools/call", 13, name="agentmeter_recommend"))
        assert receive(13, modern=False)["structuredContent"]["error"]["code"] == "snapshot_missing"
        send(frame("tools/call", 14, name="agentmeter_preview", arguments={"path": "private"}))
        assert receive(14, modern=False)["structuredContent"]["error"]["code"] == "snapshot_missing"
        send(b'{"jsonrpc":"2.0"')
        child.stdin.close()
        assert child.wait(timeout=5) == 0
        assert not pending and not child.stdout.read() and not child.stderr.read()
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()

    # A disconnected reader must not leave the server blocked on more input.
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=env, bufsize=0) as child:
        try:
            child.stdout.close()
            send(frame("server/discover", 1, _meta=META))
            assert child.wait(timeout=5) == 0 and not child.stderr.read()
        finally:
            if child.poll() is None:
                child.kill()


if __name__ == "__main__":
    helper = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory() as private:
        check(helper, Path(private).resolve())
    print("MCP stdio walkthrough passed")
