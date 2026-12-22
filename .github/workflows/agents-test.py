#!/usr/bin/env python3
"""Run a vendor CLI through a released CodeConnect against a stub model API, and assert what reaches the API.

  agents-test.py claude|codex <dir holding ccd, codeconnect, cc-agent-host> <cli> [<previously approved cli>]

A paired client starts a session, picks every model its list offers, and runs a shell command that needs an approval;
each turn is read from the request the CLI then makes. Then: a model and effort change, stop, resume. With a previously
approved cli, a session that one wrote is resumed by <cli>. Everything lives in a temporary folder.
"""
import base64, hashlib, http.server, json, os, re, shutil, socket, sqlite3, subprocess, sys, tempfile, threading, time

agent, release, cli = sys.argv[1], os.path.abspath(sys.argv[2]), os.path.abspath(sys.argv[3])
previous = os.path.abspath(sys.argv[4]) if len(sys.argv) > 4 else None

# `touch` asks for an approval, and CC-42 is in no request unless the command ran.
COMMAND = "touch ran && echo CC-$((6*7))"
MARK = re.compile(r"cc-turn-(\d+)-(say|tool)")
turns = []  # one per request that offers a shell tool


def text_of(value):
    if isinstance(value, str):
        return value
    if isinstance(value, list):
        return " ".join(text_of(v) for v in value)
    if isinstance(value, dict):
        return " ".join(text_of(v) for k, v in value.items() if k in ("text", "content", "output"))
    return ""


def blocks(content):
    return [content] if isinstance(content, str) else [b.get("text", "") for b in content or []]


def names(tools):
    for tool in tools or []:
        yield tool.get("name"), tool.get("type")
        yield from names(tool.get("tools"))


class Stub(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    do_HEAD = do_GET

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("content-length", 0))))
        if self.path.split("?")[0].endswith("/count_tokens"):
            return self.reply("application/json", b'{"input_tokens":1}')
        claude = "messages" in body
        items = body.get("messages" if claude else "input") or []
        if claude:
            offered = list(names(body.get("tools")))
            results = {b["tool_use_id"]: text_of(b.get("content")) for m in items if isinstance(m.get("content"), list)
                       for b in m["content"] if b.get("type") == "tool_result"}
        else:
            extra = [t for i in items if i.get("type") == "additional_tools" for t in i.get("tools", [])]
            offered = list(names((body.get("tools") or []) + extra))
            results = {i.get("call_id"): text_of(i.get("output")) for i in items
                       if str(i.get("type", "")).endswith("_output")}
        # A message of this test's alone: the request that names the session quotes it inside its own prompt.
        said = [mark.groups() for i in items if i.get("role") == "user" for text in blocks(i.get("content"))
                if (mark := MARK.fullmatch(text.strip()))]
        tools = [n for n, _ in offered]
        shell = next((n for n in ("Bash", "exec", "exec_command", "shell_command") if n in tools), None)
        call = None
        if said and shell:
            number, kind = int(said[-1][0]), said[-1][1]
            result = results.get("call_%d" % number)
            turns.append({
                "turn": number,
                "model": body.get("model"),
                "effort": (body.get("output_config" if claude else "reasoning") or {}).get("effort"),
                "result": result,
                "history": {int(n) for n, _ in said},
            })
            if kind == "tool" and result is None:
                call = ("call_%d" % number, shell)
        self.claude(body, call) if claude else self.codex(call)

    def reply(self, kind, data):
        self.send_response(200)
        self.send_header("content-type", kind)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def events(self, events):
        self.reply("text/event-stream", "".join(
            "event: %s\ndata: %s\n\n" % (kind, json.dumps(dict(type=kind, **data))) for kind, data in events).encode())

    def claude(self, body, call):
        usage = {"input_tokens": 1, "output_tokens": 1}
        block = ({"type": "tool_use", "id": call[0], "name": call[1], "input": {}} if call
                 else {"type": "text", "text": ""})
        stop = "tool_use" if call else "end_turn"
        message = {"id": "msg_%d" % time.time_ns(), "type": "message", "role": "assistant", "model": body.get("model"),
                   "content": [], "stop_reason": None, "usage": usage}
        if not body.get("stream"):
            message.update(content=[{"type": "text", "text": "ok"}], stop_reason="end_turn")
            return self.reply("application/json", json.dumps(message).encode())
        delta = ({"type": "input_json_delta",
                  "partial_json": json.dumps({"command": COMMAND, "description": "stub"})} if call
                 else {"type": "text_delta", "text": "ok"})
        self.events([
            ("message_start", {"message": message}),
            ("content_block_start", {"index": 0, "content_block": block}),
            ("content_block_delta", {"index": 0, "delta": delta}),
            ("content_block_stop", {"index": 0}),
            ("message_delta", {"delta": {"stop_reason": stop, "stop_sequence": None}, "usage": usage}),
            ("message_stop", {}),
        ])

    def codex(self, call):
        item = {"type": "message", "role": "assistant", "id": "msg_%d" % time.time_ns(),
                "content": [{"type": "output_text", "text": "ok"}]}
        if call:
            call_id, tool = call
            escalate = {"sandbox_permissions": "require_escalated", "justification": "stub"}
            if tool == "exec":  # code mode: the tool takes a program that calls the shell
                program = "const r = await tools.exec_command(%s); text(r.output);" % json.dumps(
                    dict(cmd=COMMAND, **escalate))
                item = {"type": "custom_tool_call", "call_id": call_id, "name": tool, "input": program}
            else:
                command = {"cmd": COMMAND} if tool == "exec_command" else {"command": COMMAND}
                item = {"type": "function_call", "call_id": call_id, "name": tool,
                        "arguments": json.dumps(dict(command, **escalate))}
        usage = {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}
        self.events([
            ("response.created", {"response": {"id": "resp"}}),
            ("response.output_item.done", {"item": item}),
            ("response.completed", {"response": {"id": "resp_%d" % time.time_ns(), "usage": usage}}),
        ])


class Phone:
    """A paired device on ccd's websocket, on loopback."""

    def __init__(self, port, code):
        self.sock = socket.create_connection(("127.0.0.1", port), 10)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall(("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                           "Sec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % key).encode())
        self.buffer = b""
        while b"\r\n\r\n" not in self.buffer:
            self.fill()
        self.buffer = self.buffer.split(b"\r\n\r\n", 1)[1]
        self.events = []
        self.send(type="hello", protocol_version=2, pairing_code=code, device_name="agents-test")
        self.receive("hello_ack")

    def fill(self):
        data = self.sock.recv(1 << 16)
        if not data:
            raise SystemExit("FAIL: ccd closed the connection")
        self.buffer += data

    def take(self, count):
        while len(self.buffer) < count:
            self.fill()
        data, self.buffer = self.buffer[:count], self.buffer[count:]
        return data

    def frame(self, opcode, data):
        mask = os.urandom(4)
        size = (bytes([0x80 | len(data)]) if len(data) < 126
                else bytes([0xfe]) + len(data).to_bytes(2, "big"))
        self.sock.sendall(bytes([0x80 | opcode]) + size + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def send(self, **message):
        self.frame(1, json.dumps(message).encode())

    def message(self):
        data = b""
        while True:
            head, size = self.take(2)
            size &= 0x7f
            if size > 125:
                size = int.from_bytes(self.take(2 if size == 126 else 8), "big")
            payload = self.take(size)
            if head & 0x0f == 9:
                self.frame(10, payload)
            elif head & 0x0f in (0, 1):
                data += payload
                if head & 0x80:
                    return json.loads(data)

    def receive(self, kind):
        while True:
            message = self.message()
            if message["type"] == "event":
                self.events.append(message["event"])
            elif message["type"] == kind:
                return message
            elif message["type"] == "error":
                raise SystemExit("FAIL: ccd: %s" % message)

    def ask(self, kind, **message):
        self.send(**message)
        return self.receive(kind)

    def session(self, uid):
        return next(s for s in self.ask("sessions", type="sessions")["sessions"] if s["session_uid"] == uid)


def until(what, check, seconds=90):
    end = time.time() + seconds
    while time.time() < end:
        found = check()
        if found:
            return found
        time.sleep(0.5)
    raise SystemExit("FAIL: waited %ds for %s" % (seconds, what))


def require(holds, what):
    if not holds:
        raise SystemExit("FAIL: " + what)
    print("ok: " + what, flush=True)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


root = tempfile.mkdtemp(prefix="agt.", dir="/tmp")  # short: a unix socket path has little room
home, state, project = (os.path.join(root, d) for d in ("home", "cc", "project"))
for folder in (home, state, project, os.path.join(home, ".codex"), os.path.join(home, ".claude")):
    os.makedirs(folder, mode=0o700)
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Stub)
threading.Thread(target=server.serve_forever, daemon=True).start()
api = "http://127.0.0.1:%d" % server.server_port
# An account's start drops the vendor's key variables; the settings both accounts share still give the key.
with open(os.path.join(home, ".claude/settings.json"), "w") as f:
    json.dump({"apiKeyHelper": "echo stub"}, f)
with open(os.path.join(home, ".codex/config.toml"), "w") as f:
    f.write('model_provider = "stub"\ncheck_for_update_on_startup = false\n[model_providers.stub]\nname = "stub"\n'
            'base_url = "%s/v1"\nenv_key = "STUB_KEY"\nwire_api = "responses"\n' % api)
environment = {
    "HOME": home, "CODECONNECT_HOME": state, "PATH": os.environ["PATH"], "SHELL": "/bin/bash",
    "ANTHROPIC_BASE_URL": api, "STUB_KEY": "stub",
    "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1",
}
daemon = None
phone = None
number = 0  # of the turn last sent
ended = 0  # turns the session being driven has completed


def start_daemon(binary):
    """ccd on `binary`, which its config names, and a device paired with it."""
    global daemon, phone
    if daemon:
        daemon.terminate()
        daemon.wait(30)
    port = free_port()
    with open(os.path.join(state, "config.json"), "w") as f:
        json.dump({"ws_port": port, "ws_bind": "127.0.0.1", "tls": False, "push_enabled": False,
                   agent + "_bin": binary}, f)
    daemon = subprocess.Popen([os.path.join(release, "ccd")], env=environment, cwd=home,
                              stdin=subprocess.DEVNULL, stdout=open(os.path.join(root, "ccd.log"), "ab"),
                              stderr=subprocess.STDOUT)

    def pair():
        try:
            link = socket.socket(socket.AF_UNIX)
            link.settimeout(10)
            link.connect(os.path.join(state, "ccd.sock"))
            link.sendall(b'{"type":"create_pairing","ttl_secs":300}\n')
            code = json.loads(link.makefile().readline())["code"]
            socket.create_connection(("127.0.0.1", port), 1).close()
            return code
        except (OSError, ValueError, KeyError):
            return None

    code = until("ccd to listen", pair, 30)
    # A start needs an added account, and adding one signs in at the vendor. The row is written here instead: its
    # folder holds no sign-in, and the CLI takes the stub's key.
    with sqlite3.connect(os.path.join(state, "events.db"), timeout=30) as db:
        db.execute("INSERT OR IGNORE INTO accounts(id, agent, label, created_at, slot_id) "
                   "VALUES ('test', ?, 'Test', '', ?)", (agent, "0" * 26))
        db.execute("INSERT OR IGNORE INTO account_selection(agent, account_id) VALUES (?, 'test')", (agent,))
    phone = Phone(port, code)


def allow(uid):
    """Answer the approval card the run is waiting on, once it shows one."""
    pending = phone.session(uid).get("pending")
    for event in phone.events:
        card = event["payload"].get("card", {})
        if pending and event["kind"] == "approval_request" and card.get("request_id") == pending[0]["request_id"]:
            decision = {"type": "allow"} if agent == "claude" else {"type": "option_id", "option_id": "accept"}
            answer = phone.ask("answer_result", type="answer", request_id=card["request_id"],
                               payload_hash=card["payload_hash"], session_id=uid, decision=decision)
            print("answered:", json.dumps(answer["result"]))
            return True
    return False


def served(uid, n, tool):
    """The request that carries turn `n` to the API: for a tool turn, the one with the command's output."""
    approved = False

    def check():
        nonlocal approved
        approved = approved or (tool and allow(uid))
        return next((t for t in turns if t["turn"] == n and (not tool or t["result"] is not None)), None)

    turn = until("turn %d to reach the API" % n, check)
    if tool:
        require("CC-42" in turn["result"], "turn %d: the command's output came back, got %r" % (n, turn["result"]))
        require(approved, "turn %d asked for an approval" % n)
    global ended
    ended += 1
    # Asking for the session reads the events that have arrived.
    until("turn %d to end" % n,
          lambda: phone.session(uid) and sum(e["kind"] == "turn_complete" for e in phone.events) >= ended)
    return turn


def start(kind):
    """A new session whose first message is turn 1 of its kind."""
    global number, ended
    number += 1
    ended = 0
    phone.events.clear()
    result = phone.ask("start_session_result", type="start_session", request_id="start-%d" % number, path=project,
                       agent=agent, prompt="cc-turn-%d-%s" % (number, kind), trust="trusted")["result"]
    require(result["status"] == "started", "start: %s" % json.dumps(result))
    uid = result["session_uid"]
    phone.send(type="subscribe", session_id=uid, after_seq=0)
    return uid, served(uid, number, kind == "tool")


def say(uid, kind):
    global number
    number += 1
    text = "cc-turn-%d-%s" % (number, kind)
    kind_of, fields = (("send_text", [uid, "submit", text]) if agent == "claude" else ("compose", [uid, text]))
    material = "codeconnect.%s.v1" % kind_of + "".join("\n%d:%s" % (len(field), field) for field in fields)
    result = phone.ask(kind_of + "_result", type=kind_of, session_id=uid, request_id="say-%d" % number, text=text,
                       payload_hash=hashlib.sha256(material.encode()).hexdigest())["result"]
    print("sent turn %d:" % number, json.dumps(result))
    return served(uid, number, kind == "tool")


def pick(uid, **setting):
    result = phone.ask("setting_result", type="set_model", session_id=uid, request_id="set-%d" % time.time_ns(),
                       **setting)["result"]
    require(result["status"] == "applied", "set %s: %s" % (setting, json.dumps(result)))


def stop(uid):
    phone.ask("stop_run_result", type="stop_run", session_id=uid, request_id="stop-%d" % number)
    until("the session to end and be resumable", lambda: phone.session(uid).get("relaunchable"))
    print("ok: stopped", flush=True)


def requested(model):
    return re.sub(r"\[.*\]$", "", model.get("resolved_model") or model["value"])


try:
    start_daemon(cli)
    uid, first = start("tool")
    models = phone.session(uid)["menus"]["models"]
    require(models, "the session lists models: %s" % [m["value"] for m in models])
    for model in models:
        pick(uid, model=model["value"])
        got = say(uid, "say")["model"]
        require(got == requested(model), "model %s is requested as %s, got %s" % (model["value"], requested(model), got))
    with_efforts = [m for m in models if len(m["efforts"]) > 1]
    require(with_efforts, "a listed model offers efforts")
    model = next((m for m in with_efforts if requested(m) != turns[-1]["model"]), with_efforts[0])
    effort = next(e for e in model["efforts"] if e != turns[-1]["effort"])
    pick(uid, model=model["value"], effort=effort)
    turn = say(uid, "tool")
    require((turn["model"], turn["effort"]) == (requested(model), effort),
            "model and effort change to %s %s, got %s %s" % (requested(model), effort, turn["model"], turn["effort"]))
    stop(uid)
    turn = say(uid, "tool")
    require(1 in turn["history"], "the resumed session carries its first turn")
    stop(uid)

    if previous:
        start_daemon(previous)
        uid, old = start("tool")
        stop(uid)
        start_daemon(cli)
        phone.events.clear()
        ended = 0
        phone.send(type="subscribe", session_id=uid, after_seq=phone.session(uid)["last_seq"])
        turn = say(uid, "tool")
        require(old["turn"] in turn["history"], "a session the previous version wrote is resumed with its turn")
        stop(uid)
    print("PASS %s %s" % (agent, cli))
except BaseException:
    log = os.path.join(root, "ccd.log")
    if os.path.exists(log):
        print("----- ccd.log\n" + open(log, errors="replace").read()[-6000:])
    print("----- turns: %s" % turns[-5:])
    print("----- events: %s" % json.dumps(phone.events[-8:] if phone else [])[-4000:])
    raise
finally:
    if daemon:
        daemon.terminate()
        daemon.wait(30)
    server.shutdown()
    shutil.rmtree(root, ignore_errors=True)
