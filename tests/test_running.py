"""What is running now, and on which Claude account. Uses a fake home folder and harmless stand-in processes."""
import fcntl, json, os, pathlib, shutil, sqlite3, subprocess, tempfile, time, unittest

BIN = os.environ.get("BACKTRACE_BIN", os.path.expanduser("~/Applications/Backtrace.app/Contents/MacOS/backtrace"))
iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(t))
sid = lambda n: "%08d-0000-4000-8000-000000000000" % n


class Running(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.home = pathlib.Path(self.tmp.name)
        self.account(".claude", ".claude.json", "org-1", "me@example.com's Organization", "claude_pro")
        self.born = subprocess.run(["ps", "-o", "lstart=", "-p", str(os.getpid())], env={**os.environ, "TZ": "UTC", "LC_ALL": "C"}, capture_output=True, text=True).stdout.strip()

    def account(self, folder, settings, org, name, kind):
        for d in ("projects/-p", "sessions"): (self.home / folder / d).mkdir(parents=True)
        (self.home / settings).write_text(json.dumps({"oauthAccount": {"organizationUuid": org, "organizationName": name, "organizationType": kind, "emailAddress": "me@example.com"}}))
    def second(self): self.account(".claude-work", ".claude-work/.claude.json", "org-2", "Harbour Café", "claude_team")

    def claude(self, folder, n, text, status=None, pid=None, born=None, **extra):
        row = {"type": "user", "uuid": str(n), "cwd": "/w", "timestamp": iso(time.time() - 600), "message": {"content": text}}
        (self.home / folder / "projects/-p" / f"{sid(n)}.jsonl").write_text(json.dumps(row) + "\n")
        if status:
            now = time.time() * 1000
            (self.home / folder / "sessions" / f"{n}.json").write_text(json.dumps({"pid": pid or os.getpid(), "sessionId": sid(n), "cwd": "/w", "procStart": born or self.born, "status": status,
                "promptedAt": now - 5 * 60000, "statusUpdatedAt": now - 5 * 60000, "name": text, **extra}))

    def run_(self, *a):
        r = subprocess.run([BIN, *a], env={**os.environ, "BACKTRACE_HOME": str(self.home)}, capture_output=True, text=True, timeout=60)
        self.assertEqual(r.stderr, ""); return r.stdout

    def test_claude_states_on_two_accounts(self):
        self.second()
        self.claude(".claude", 1, "wombat menu", "busy"); self.claude(".claude-work", 2, "quokka invoice", "idle"); self.claude(".claude", 3, "numbat email", "waiting")
        out = self.run_("--running").splitlines()
        self.assertEqual([l.split("\t")[:3] for l in out], [["Working · 5 min", "Claude (Personal)", "wombat menu"], ["Needs you", "Claude (Personal)", "numbat email"], ["Idle · 5 min", "Claude (Harbour Café)", "quokka invoice"]])

    def test_running_comes_first_in_all(self):
        self.claude(".claude", 1, "wombat menu", "busy"); self.claude(".claude", 2, "wombat invoice"); self.claude(".claude", 3, "wombat email", "idle"); self.claude(".claude", 4, "numbat", "busy")
        (self.home / "wombat.pdf").write_text("x"); self.run_("--index")
        shown = lambda *q: [l.split(": ", 1) for l in self.run_("--snapshot", str(self.home / "s.png"), "light", "All", *q).splitlines() if ": " in l]
        out = shown("wombat"); self.assertEqual([g for g, _ in out], ["Running", "Conversations", "Files"])
        self.assertEqual(out[0][1], "wombat menu (Working · 5 min)"); self.assertNotIn("wombat menu", out[1][1]); self.assertIn("wombat email", out[1][1])
        self.assertEqual(shown()[0][0], "Running")

    def test_open_in_two_places(self):
        self.claude(".claude", 1, "wombat menu", "idle"); d = self.home / ".claude/sessions"; o = json.loads((d / "1.json").read_text())
        o.update(status="busy"); (d / "2.json").write_text(json.dumps(o)); o.update(sessionId=sid(7), name="numbat", status="idle", statusUpdatedAt=None, startedAt=None); (d / "3.json").write_text(json.dumps(o))
        out = [l.split("\t")[::2] for l in self.run_("--running").splitlines()]; self.assertEqual(out, [["Working · 5 min", "wombat menu"], ["Idle", "numbat"]])

    def test_sessions_that_ended_are_not_running(self):
        gone = subprocess.Popen(["/usr/bin/true"]); gone.wait()
        self.claude(".claude", 1, "crashed", "busy", pid=gone.pid)
        self.claude(".claude", 2, "number reused", "busy", born="Mon Jan  5 03:04:05 2026")
        self.claude(".claude", 3, "mirror", "busy", entrypoint="opencode")
        self.assertEqual(self.run_("--running"), "Nothing is running\n")

    def test_second_account_is_searched_and_resumed_in_its_own_folder(self):
        self.second(); self.claude(".claude-work", 2, "quokka invoice"); self.claude(".claude", 1, "wombat menu")
        out = self.run_("quokka"); self.assertIn("Claude · Harbour Café", out)
        self.assertIn(f"CLAUDE_CONFIG_DIR='{self.home}/.claude-work' claude --resume {sid(2)}", out)
        out = self.run_("wombat"); self.assertIn("Claude · Personal", out); self.assertNotIn("CLAUDE_CONFIG_DIR", out)
        # Deleting in one account must not touch the other
        (self.home / ".claude-work/projects/-p" / f"{sid(2)}.jsonl").write_text(""); os.remove(self.home / ".claude-work/projects/-p" / f"{sid(2)}.jsonl")
        self.assertIn("Nothing found", self.run_("quokka")); self.assertIn(sid(1), self.run_("wombat"))

    def test_one_account_has_no_label(self):
        self.claude(".claude", 1, "wombat menu", "busy")
        self.assertIn("\tClaude\t", self.run_("--running")); self.assertNotIn("Personal", self.run_("wombat"))

    def test_account_names_can_be_set(self):
        self.second(); self.claude(".claude-work", 2, "quokka invoice", "busy")
        s = self.home / "Library/Application Support/Backtrace"; s.mkdir(parents=True)
        (s / "config.json").write_text(json.dumps({"claudeAccounts": {"~/.claude-work": "Work"}}))
        self.assertIn("Claude (Work)", self.run_("--running"))

    def test_codex_turns(self):
        base = self.home / ".codex"; (base / "sessions").mkdir(parents=True); (base / "thread-writer-locks").mkdir()
        line = lambda t, kind, **p: json.dumps({"timestamp": iso(t), "type": kind, "payload": p}, separators=(",", ":"))
        now = time.time()
        def talk(n, *events, lock=True, big=False):
            say = line(now - 900, "response_item", type="message", role="user", content=[{"type": "input_text", "text": f"thread {n}"}])
            # A quoted event inside a message must not count, and the real one may be far back in the log
            tail = [line(now, "response_item", type="function_call_output", output='{"type":"task_complete"}' + "x" * (3 << 20 if big else 9))]
            (base / "sessions" / f"rollout-{sid(n)}.jsonl").write_text("\n".join([line(now - 900, "session_meta", id=sid(n), cwd="/w"), say, *[line(now - 570 + i, "event_msg", type=e) for i, e in enumerate(events)], *tail]) + "\n")
            f = open(base / "thread-writer-locks" / f"{sid(n)}.lock", "w")
            if lock: fcntl.flock(f, fcntl.LOCK_EX); self.addCleanup(f.close)
            else: f.close()
        talk(4); talk(1, "task_started", "task_complete", "task_started", big=True); talk(2, "task_started", "turn_aborted"); talk(3, "task_started", lock=False)
        out = self.run_("--running").splitlines()
        self.assertEqual([l.split("\t")[:3] for l in out], [["Working · 9 min", "Codex", "thread 1"], ["Idle · 9 min", "Codex", "thread 2"]])

    def test_opencode_turns_and_account(self):
        self.second(); (self.home / ".config/opencode").mkdir(parents=True)
        (self.home / ".config/opencode/opencode.json").write_text(json.dumps({"provider": {"x": {"configDir": str(self.home / ".claude-work")}}}))
        o = self.home / ".local/share/opencode"; o.mkdir(parents=True); d = sqlite3.connect(o / "opencode.db")
        d.executescript("CREATE TABLE session_v2(id,title,directory,parent_id,agent);CREATE TABLE session_message(id,session_id,type,time_created,time_updated,data);CREATE TABLE session_part(message_id,session_id,ordinal,type,time_created,time_updated,data);")
        exe = self.home / "opencode-cli"; shutil.copy("/bin/sleep", exe); subprocess.run(["codesign", "-f", "-s", "-", exe], capture_output=True)
        p = subprocess.Popen([exe, "50"]); self.addCleanup(p.wait); self.addCleanup(p.kill); ms = int(time.time() * 1000) + 1000
        def talk(i, provider, *types, parent=None, at=ms):
            d.execute("INSERT INTO session_v2 VALUES(?,?,'/w',?,'build')", (i, i, parent))
            for n, t in enumerate(types):
                data = {"text": f"{i} hello"} if t == "user" else {"model": {"providerID": provider}} if t == "assistant" else {}
                d.execute("INSERT INTO session_message VALUES(?,?,?,?,?,?)", (f"{i}{n}", i, t, at + n, at + n, json.dumps(data)))
        talk("ses_busy", "claude-agent", "user", "assistant", "idle", "user", "assistant"); talk("ses_done", "claude-agent", "user", "assistant", "idle")
        talk("ses_other", "openai", "user", "assistant"); talk("ses_sub", "openai", "user", parent="ses_other"); talk("ses_cut_off", "openai", "user", at=ms - 2 * 3600_000)
        d.commit(); d.close()
        out = {l.split("\t")[2]: l.split("\t")[:2] for l in self.run_("--running").splitlines()}
        self.assertEqual(out, {"ses_busy": ["Working", "OpenCode (Harbour Café)"], "ses_other": ["Working", "OpenCode"]})
        p.kill(); p.wait()
        if subprocess.run(["pgrep", "-q", "^opencode"]).returncode: self.assertEqual(self.run_("--running"), "Nothing is running\n") # a real OpenCode on this Mac would count


if __name__ == "__main__":
    unittest.main()
