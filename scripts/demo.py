"""Builds a made-up home folder and renders the README screenshots from it. No real conversations are read.

Usage: python3 scripts/demo.py [path to the backtrace binary]
"""
import json, os, pathlib, sqlite3, subprocess, sys, tempfile, time

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.expanduser("~/Applications/Backtrace.app/Contents/MacOS/backtrace")
DOCS = pathlib.Path(__file__).resolve().parent.parent / "docs"
NOW, DAY = time.time(), 86400
iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(t))
PAGE = """<!doctype html><meta charset=utf-8><style>body{{margin:0;font:22px/1.5 -apple-system;color:#1d1d1f}}header{{background:{c};color:#fff;padding:56px 60px}}h1{{margin:0;font-size:58px;letter-spacing:-.02em}}
main{{padding:36px 60px;display:grid;grid-template-columns:1fr 1fr 1fr;gap:24px}}div{{background:#f5f5f7;border-radius:16px;padding:24px}}b{{display:block;font-size:26px}}</style><header><h1>{t}</h1>{s}</header><main>{b}</main>"""


def page(title, sub, colour, *cards):
    return PAGE.format(t=title, s=sub, c=colour, b="".join(f"<div><b>{a}</b>{b}</div>" for a, b in cards))


def build(h):
    work = h / "Projects"
    files = {
        "coffee-order/coffee-order.html": page(
            "Coffee order", "Harbour Street Café · Autumn drinks", "#2e6b4f",
            ("Honey latte · $5", "Espresso, milk and a little wildflower honey"),
            ("Iced matcha · $6", "Whisked matcha over cold milk"),
            ("Your order", "Choose a drink to start · Total $0"),
        ),
        "coffee-order/prices.csv": "Item,Price\nHoney latte,5\nIced matcha,6\n",
        "rent/rental-comparison.html": page("Which flat?", "Six listings, one table", "#1f5fbf", ("Newtown", "$720 a week, 12 min walk"), ("Marrickville", "$640 a week, 25 min bus"), ("Ashfield", "$590 a week, 18 min train")),
        "rent/moving-costs.csv": "Item,Cost\nBond,2560\nVan hire,180\nCleaning,240\nInternet setup,99\n",
        "cafe/menu-board.html": page("Autumn menu", "Harbour Street Café", "#2e6b4f", ("Pumpkin toast", "$16"), ("Miso eggs", "$19"), ("Chai", "$6")),
        "cafe/supplier-notes.md": "# Suppliers\n\nMilk: Tuesday and Friday.\n",
    }
    for p, t in files.items():
        (work / p).parent.mkdir(parents=True, exist_ok=True); (work / p).write_text(t)

    def claude(sid, title, cwd, start, *turns):
        d = h / ".claude/projects" / ("-" + cwd); d.mkdir(parents=True, exist_ok=True)
        rows = [{"type": "ai-title", "aiTitle": title}]
        for i, (role, text, *made) in enumerate(turns):
            content = text if role == "user" else [{"type": "text", "text": text}] + [{"type": "tool_use", "id": f"t{i}", "name": "Write", "input": {"file_path": str(work / m)}} for m in made]
            rows.append({"type": role, "uuid": str(i), "cwd": str(work / cwd), "timestamp": iso(start + i * 60), "message": {"content": content}})
        (d / f"{sid}.jsonl").write_text("\n".join(map(json.dumps, rows)) + "\n")

    claude("11111111-0000-4000-8000-000000000001", "Design coffee order page", "coffee-order", NOW - 7 * DAY,
           ("user", "Design a café coffee order page. Put the drinks on the left and the order summary on the right."),
           ("user", "Use a warm autumn palette and keep the prices in a separate file."),
           ("assistant", "The autumn coffee order page is ready, with drinks on the left and an order summary on the right. The menu prices are in a separate CSV. The cart still needs item quantities, a running total and a local order confirmation.",
            "coffee-order/coffee-order.html", "coffee-order/prices.csv"))
    claude("11111111-0000-4000-8000-000000000002", "Autumn menu for the café", "cafe", NOW - 3600,
           ("user", "Turn the autumn menu into a board we can show on the TV."),
           ("assistant", "The board is ready, with prices large enough to read from the door.", "cafe/menu-board.html"),
           ("assistant", "The chai price is $6 on the menu but $5.50 in the supplier notes. Which one should I use?"))
    c = h / ".codex/sessions/2026"; c.mkdir(parents=True)
    sid = "22222222-0000-4000-8000-000000000001"
    (h / ".codex/session_index.jsonl").write_text(json.dumps({"id": sid, "thread_name": "Compare rental listings"}) + "\n")
    t0 = NOW - 2 * DAY
    say = lambda i, role, text: {"type": "response_item", "timestamp": iso(t0 + i * 60), "payload": {"type": "message", "role": role, "content": [{"type": "input_text", "text": text}]}}
    (c / f"rollout-{sid}.jsonl").write_text("\n".join(map(json.dumps, [
        {"type": "session_meta", "timestamp": iso(t0), "payload": {"id": sid, "cwd": str(work / "rent")}},
        say(1, "user", "Compare these six rental listings by weekly rent and travel time to campus. Put them in one table."),
        {"type": "response_item", "timestamp": iso(t0 + 90), "payload": {"type": "function_call", "arguments": "write `rental-comparison.html` `moving-costs.csv`"}},
        say(2, "assistant", "Ashfield is cheapest at $590 a week. Newtown is closest, a 12 minute walk, but costs $130 more."),
        say(3, "assistant", "Two listings do not say whether bills are included. Should I leave them out of the ranking?")])) + "\n")
    o = h / ".local/share/opencode"; o.mkdir(parents=True); d = sqlite3.connect(o / "opencode.db"); ms = int((NOW - DAY) * 1000)
    d.executescript("CREATE TABLE session_v2(id,title,directory,parent_id,agent);CREATE TABLE session_message(id,session_id,type,time_created,time_updated,data);CREATE TABLE session_part(message_id,session_id,ordinal,type,time_created,time_updated,data);")
    d.execute("INSERT INTO session_v2 VALUES('ses_1','Supplier delivery days',?,NULL,'build')", (str(work / "cafe"),))
    d.execute("INSERT INTO session_message VALUES('m1','ses_1','user',?,?,?)", (ms, ms, json.dumps({"text": "Which days does the milk arrive? Write it down somewhere I will find it."})))
    d.execute("INSERT INTO session_part VALUES('m2','ses_1',0,'text',?,?,?)", (ms + 9, ms + 9, json.dumps({"text": "Tuesday and Friday. I saved it in `supplier-notes.md`."})))
    d.execute("INSERT INTO session_part VALUES('m2','ses_1',1,'tool',?,?,?)", (ms + 9, ms + 9, json.dumps({"name": "write", "state": {"input": {"path": str(work / "cafe/supplier-notes.md")}}})))
    d.commit(); d.close()
    (h / ".hermes").mkdir(); d = sqlite3.connect(h / ".hermes/state.db")
    d.executescript("CREATE TABLE sessions(id,title,source,cwd);CREATE TABLE messages(id INTEGER PRIMARY KEY,session_id,role,content,tool_calls,timestamp);")
    d.execute("INSERT INTO sessions VALUES('h1','Remind me about the bond','local',?)", (str(work / "rent"),))
    d.execute("INSERT INTO messages VALUES(1,'h1','user','When is the bond due?',NULL,?)", (NOW - 3 * DAY,))
    d.execute("INSERT INTO messages VALUES(2,'h1','assistant','The bond of $2,560 is due when you sign the lease.',NULL,?)", (NOW - 3 * DAY + 60,)); d.commit(); d.close()


SHOTS = [("home", "light", "All"), ("home-dark", "dark", "All"), ("artifacts", "light", "AI Artifacts"), ("search", "light", "All", "that coffee order web page from last week")]
if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        build(pathlib.Path(tmp)); env = {**os.environ, "BACKTRACE_HOME": tmp}; DOCS.mkdir(exist_ok=True)
        subprocess.run([BIN, "--index"], env=env, check=True)
        ps = [subprocess.Popen([BIN, "--snapshot", str(DOCS / f"{n}.png"), *a], env=env) for n, *a in SHOTS]
        sys.exit(max(p.wait(timeout=60) for p in ps))
