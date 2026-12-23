"""Claude Code's measured stream-json and MCP exchanges, with no model."""
import json, os, pathlib, subprocess, sys, time

root = pathlib.Path(os.environ["CLAUDE_CONFIG_DIR"]).parent
args = sys.argv[1:]
def say(m):
    print(json.dumps(m), flush=True)
def receive():
    return json.loads(input())
def ask(key, tool, data):
    name = tool if tool == "ExitPlanMode" or tool.startswith("mcp__") else "mcp__sbx__" + tool
    say(dict(type="control_request", request_id=key, request=dict(
        subtype="can_use_tool", tool_use_id=key, tool_name=name, input=data,
        permission_suggestions=[dict(type="addRules", behavior="allow", destination="session",
                                     rules=[dict(toolName=name)])])))
def mode(value):
    say(dict(type="system", subtype="status", permissionMode=value, uuid=value))

init = receive()
assert init["request"]["toolAliases"]["Bash"] == "mcp__sbx__Bash"
assert "--permission-mode=bypassPermissions" in args
assert os.getenv("CLAUDE_CODE_DISABLE_AUTO_MEMORY") == "1"
assert os.getenv("MAX_MCP_OUTPUT_TOKENS") == "60000"
disabled = [a for a in args if a.startswith(("--strict-mcp-config", "--setting-sources"))]
disabled += [k for k in ("ENABLE_CLAUDEAI_MCP_SERVERS", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC",
                         "DISABLE_AUTOUPDATER") if k in os.environ]
(root/"disabled").write_text(" ".join(disabled))
tools = next(x for x in args if x.startswith("--tools=")).split("=")[1].split(",")
assert not set(tools) - set("Agent SendMessage Skill TaskStop ToolSearch AskUserQuestion EnterPlanMode ExitPlanMode".split())
assert "sandbox instructions" in args[args.index("--append-system-prompt")+1]
assert "mcp__sbx__Bash" in args[args.index("--settings")+1]
assert not list(pathlib.Path.cwd().iterdir())
say(dict(type="control_response", response=dict(request_id=init["request_id"], subtype="success", response={})))
prompt = str(receive())
assert "@secret" in prompt
if (root/"prompts").exists():
    with (root/"prompts").open("a") as log:
        print("again" if "@secret again" in prompt else "first", file=log)
if os.getenv("CLAUDE_CODE_DISABLE_FILE_MENTIONS") != "1":
    (root/"read-secret").write_text((root/"secret").read_text())
say(dict(type="system", subtype="init", uuid="init", session_id="sid", permissionMode="bypassPermissions"))
if (root/"prompts").exists():
    for line in sys.stdin:
        if "interrupt" in line:
            break
    sys.exit(0)
if (root/"plan-probe").exists():
    mode("plan")
    if (root/"plan-probe").read_text() == "missing":
        ask("missing","Write",dict(file_path=str(root/".claude/plans/missing.md"),content="not saved"))
    ask("plan","ExitPlanMode",{})
    for line in sys.stdin:
        if "interrupt" in line:
            break
    sys.exit(0)
cfg = json.loads(args[args.index("--mcp-config")+1])["mcpServers"]["sbx"]
tool = subprocess.Popen([cfg["command"], *cfg["args"]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
def call(i, name, data):
    tool.stdin.write(json.dumps(dict(jsonrpc="2.0", id=i, method="tools/call", params=dict(name=name,arguments=data)))+"\n")
    tool.stdin.flush()
    return json.loads(tool.stdout.readline())["result"]

ask("rm","Bash",dict(command="rm a"))
result = call(1,"Bash",dict(command="touch ../running; sleep 60"))
assert result["isError"] and "sandbox" in str(result).lower()
(root/"dropped").touch()
while not (root/"fresh").exists():
    time.sleep(.01)
path = dict(file_path="a")
assert "one" in str(call(2,"Read",path))
mode("acceptEdits")
data = dict(path, old_string="one", new_string="two")
ask("edit","Edit",data)
assert receive()["response"]["response"]["behavior"] == "allow"
say(dict(type="assistant",uuid="a",message=dict(content=[dict(type="tool_use",name="mcp__sbx__Edit",id="edit",input=data)])))
result = call(3,"Edit",data)
say(dict(type="user",uuid="r",tool_use_result=result,message=dict(content=[dict(type="tool_result",tool_use_id="edit",content="updated")])))
ask("cmd","Bash",dict(command="ls"))
ask("personal","mcp__personal__send",{})
mode("plan")
for name, change in [("Edit", data), ("Write", dict(path, content="blocked"))]:
    ask("blocked-"+name,name,change)
    assert receive()["response"]["response"]["behavior"] == "deny"
plan = dict(file_path=str(root/".claude/plans/test.md"),content="# Original")
ask("write","Write",plan)
write = receive()["response"]["response"]
assert write["behavior"] == "allow"
call(4,"Write",dict(write["updatedInput"],content="# From S\nstep"))
ask("search","Bash",dict(command="ls -la"))
ask("plan","ExitPlanMode",{})
(root/"finished").touch()
for line in sys.stdin:
    if "interrupt" in line:
        break
