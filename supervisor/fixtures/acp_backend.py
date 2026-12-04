#!/usr/bin/env python3
import json, sys, threading, time
lock = threading.Lock()
release = threading.Event()
allowed = False

def emit(value):
    with lock:
        print(json.dumps(value), flush=True)

def prompt(message):
    global allowed
    with open("executions", "a") as log:
        log.write("executed\n")
    release.clear()
    allowed = False
    emit({"method":"session/request_permission", "id":0, "params":{"sessionId":"session", "options":[{"optionId":"once","kind":"allow_once","name":"Allow"},{"optionId":"no","kind":"reject_once","name":"Reject"}]}})
    release.wait(10)
    text = "done" if allowed else "rejected"
    emit({"method":"session/update","params":{"sessionId":"session","update":{"sessionUpdate":"agent_message_chunk","messageId":"reply-"+message["id"],"content":{"type":"text","text":text}}}})
    emit({"id":message["id"],"result":{"stopReason":"end_turn" if allowed else "cancelled"}})

def codex_prompt(message):
    global allowed
    with open("executions", "a") as log:
        log.write("executed\n")
    release.clear()
    allowed = False
    emit({"method":"turn/started", "params":{"threadId":"thread", "turn":{"id":"turn"}}})
    emit({"method":"item/completed", "params":{"threadId":"thread", "item":{"id":"user", "type":"userMessage", "content":[{"type":"text", "text":"complete this task"}]}}})
    emit({"method":"item/commandExecution/requestApproval", "id":0, "params":{"threadId":"thread", "turnId":"turn", "itemId":"tool", "command":"pwd"}})
    release.wait(10)
    item = {"id":"reply", "type":"agentMessage", "text":"done" if allowed else "rejected"}
    emit({"method":"turn/completed", "params":{"threadId":"thread", "turn":{"id":"turn", "status":"completed" if allowed else "interrupted", "items":[item]}}})

for line in sys.stdin:
    message = json.loads(line)
    method = message.get("method")
    result = {}
    if method == "initialize":
        result = {"protocolVersion":1,"agentCapabilities":{"sessionCapabilities":{"list":{},"resume":{},"close":{}}}}
    elif method in ("thread/start", "thread/resume"): result = {"thread":{"id":"thread", "turns":[]}, "model":"fake-model"}
    elif method == "thread/list": result = {"data":[]}
    elif method == "turn/start":
        emit({"id":message["id"], "result":{"turn":{"id":"turn"}}})
        threading.Thread(target=codex_prompt,args=(message,),daemon=True).start()
        continue
    elif method == "turn/interrupt": release.set()
    elif method == "session/new": result = {"sessionId":"session"}
    elif method == "session/list": result = {"sessions":[]}
    elif method == "session/prompt":
        threading.Thread(target=prompt,args=(message,),daemon=True).start()
        continue
    elif method == "session/cancel": release.set(); continue
    elif not method:
        allowed = message.get("result",{}).get("outcome",{}).get("optionId") == "once" or message.get("result",{}).get("decision") == "accept"
        release.set(); continue
    if "id" in message:
        emit({"id":message["id"],"result":result})
