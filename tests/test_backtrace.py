"""End-to-end checks: builds a fake home folder and runs the real program on it.

Usage: python3 -B -m unittest discover -s tests
Much of the sample data is Chinese on purpose: search has to handle both languages.
"""
import hashlib, json, os, pathlib, shutil, sqlite3, subprocess, tempfile, time, unittest, zipfile

os.environ["BACKTRACE_LANG"] = "en"  # the same result on a Mac set to Chinese
BIN = os.environ.get("BACKTRACE_BIN", os.path.expanduser("~/Applications/Backtrace.app/Contents/MacOS/backtrace"))
NOW = time.time()
iso = lambda t: time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(t))
FAKE_KEY = "sk-" + "Ab3" * 12
A, B, F, M, X, Y, Z = ("%08d-0000-4000-8000-000000000000" % i for i in range(1, 8))


class Backtrace(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        h = cls.home = pathlib.Path(cls.tmp.name)  # don't resolve(): the program deliberately skips temporary files under /private/
        cls.proj = h / ".claude/projects/-p"; cls.proj.mkdir(parents=True)
        (h / "work").mkdir()
        cls.report = h / "work/课程精华.html"; cls.report.write_text("x")
        day = 86400
        def msg(sid, uid, role, t, content, **k):
            return json.dumps({"type": role, "uuid": uid, "sessionId": sid, "cwd": str(h / "work"), "timestamp": iso(t), "message": {"content": content}, **k}, ensure_ascii=False)
        def put(sid, rows, tail=""):
            (cls.proj / f"{sid}.jsonl").write_text("\n".join(rows) + "\n" + tail)
        cls.msg = staticmethod(msg)
        orats = [msg(A, "1", "user", NOW - 9 * day, "Orats 的民间评价怎么样，密码是：hunter2secret"),
                 msg(A, "2", "assistant", NOW - 9 * day + 5, [{"type": "text", "text": "Orats 口碑一般，历史深度有限。" + FAKE_KEY}]),
                 msg(A, "3", "assistant", NOW - 9 * day + 6, [{"type": "text", "text": "Orats 还需要核对价格。要我现在去核对吗？"}])]
        put(A, orats + [msg(A, f"p{i}", "user", NOW - 9 * day - 100 - i, "orats 报价") for i in range(3)])
        put(B, [msg(B, "1", "user", NOW - 5 * day, "把网课整理成网页"),
                msg(B, "2", "assistant", NOW - 5 * day + 5, [{"type": "tool_use", "id": "t", "name": "Write", "input": {"file_path": str(cls.report), "content": "x"}}]),
                msg(B, "3", "assistant", NOW - 5 * day + 9, [{"type": "text", "text": "网课网页做好了。"}])],
            tail='{"type":"user","uuid":"9","message":{"content":"写到一半')
        # a fork: same first message
        put(F, [msg(F, "1", "user", NOW - 5 * day, "把网课整理成网页"), msg(F, "2", "user", NOW - 4 * day, "网课再改改")])
        # a mirror left by OpenCode running through Claude
        put(M, [msg(M, "1", "user", NOW - day, "镜像独角兽内容", entrypoint="opencode")])
        c = h / ".codex/sessions/2026"; c.mkdir(parents=True)
        (c / f"rollout-{X}.jsonl").write_text("\n".join(json.dumps(r, ensure_ascii=False) for r in [
            {"type": "session_meta", "timestamp": iso(NOW - day), "payload": {"id": X, "cwd": "/tmp/a'b; rm -rf x"}},
            {"type": "response_item", "timestamp": iso(NOW - day), "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "# AGENTS.md instructions 斑马规则"}]}},
            {"type": "response_item", "timestamp": iso(NOW - day), "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "安装量化环境的阿尔帕卡接口"}]}}]) + "\n")
        o = h / ".local/share/opencode"; o.mkdir(parents=True); cls.oc = o / "opencode.db"
        d = sqlite3.connect(cls.oc); ms = int((NOW - 3 * day) * 1000)
        d.executescript("CREATE TABLE session_v2(id,title,directory,parent_id,agent);CREATE TABLE session_message(id,session_id,type,time_created,time_updated,data);CREATE TABLE session_part(message_id,session_id,ordinal,type,time_created,time_updated,data);")
        d.execute("INSERT INTO session_v2 VALUES('ses_1','仓位规则','/tmp',NULL,'build')")
        d.execute("INSERT INTO session_message VALUES('m1','ses_1','user',?,?,?)", (ms, ms, json.dumps({"text": "期权卖方仓位怎么定"})))
        d.execute("INSERT INTO session_part VALUES('m2','ses_1',0,'text',?,?,?)", (ms + 9, ms + 9, json.dumps({"text": "单笔不超过百分之二。"})))
        d.commit(); d.close()
        s = h / ".hermes"; s.mkdir(); cls.hm = s / "state.db"
        d = sqlite3.connect(cls.hm)
        d.executescript("CREATE TABLE sessions(id,title,source,cwd);CREATE TABLE messages(id INTEGER PRIMARY KEY,session_id,role,content,tool_calls,timestamp);")
        d.execute("INSERT INTO sessions VALUES('h1',NULL,'local','')")
        d.execute("INSERT INTO messages VALUES(1,'h1','user','再給我列一遍定時任務',NULL,?)", (NOW - 2 * day,)); d.commit(); d.close()
        cls.before = cls.digest()
        cls.first = cls.run_("--index")

    @classmethod
    def digest(cls):
        fs = [p for r in (".claude", ".codex") for p in (cls.home / r).rglob("*") if p.is_file()] + [cls.oc, cls.hm]
        return {str(p): hashlib.sha256(p.read_bytes()).hexdigest() for p in fs}
    @classmethod
    def tearDownClass(cls): cls.tmp.cleanup()
    @classmethod
    def run_(cls, *a):
        return subprocess.run([BIN, *a], env={**os.environ, "BACKTRACE_HOME": str(cls.home)}, capture_output=True, text=True, timeout=60).stdout

    def test_misheard_word(self):
        for q in ("ORETS 民间评价", "orets评价"): self.assertIn("claude --resume " + A, self.run_(q))
    def test_homophone_and_traditional(self):
        self.assertIn(X, self.run_("阿耳帕咔 接口")); self.assertIn("h1", self.run_("定时任务"))
    def test_file_from_rambling_request(self):
        out = self.run_("帮我把之前那个网课做成的html给我"); self.assertIn(str(self.report), out); self.assertLess(out.index("Artifacts"), out.index("Conversations"))
    def test_all_four_agents(self): self.assertIn("ses_1", self.run_("期权卖方仓位"))
    def test_fork_collapsed(self):
        out = self.run_("网课网页"); self.assertEqual((B in out) + (F in out), 1)
    def test_noise_dropped(self):
        self.assertNotIn(M, self.run_("镜像独角兽")); self.assertNotIn(X, self.run_("斑马规则"))
    def test_secrets_never_stored(self):
        raw = b"".join(p.read_bytes() for p in (self.home / "Library/Application Support/Backtrace").iterdir())
        self.assertNotIn(FAKE_KEY.encode(), raw); self.assertNotIn(b"hunter2secret", raw)
        self.assertEqual((self.home / "Library/Application Support/Backtrace/index.sqlite").stat().st_mode & 0o777, 0o600)
    def test_date_filter(self):
        t = time.localtime(NOW - 3 * 86400); out = self.run_(f"{t.tm_mon}月{t.tm_mday}日")
        self.assertIn("ses_1", out); self.assertNotIn(A, out)
    def test_english_dates_and_types(self):
        t = time.localtime(NOW - 3 * 86400); mon = time.strftime("%B", t)
        for q in (f"{mon} {t.tm_mday}", f"{t.tm_mday} {mon[:3].lower()}", f"{t.tm_mday}th of {mon}"):
            out = self.run_(q); self.assertIn("ses_1", out, q); self.assertNotIn(A, out, q)
        self.assertIn(str(self.report), self.run_("the webpage I made")); self.assertNotIn(str(self.report), self.run_("the spreadsheet I made"))
    def test_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            h = pathlib.Path(tmp); s = h / "Library/Application Support/Backtrace"; s.mkdir(parents=True)
            for d in ("-p", "-skip-me"):
                (h / ".claude/projects" / d).mkdir(parents=True)
            new = h / "new/plan.pdf"; new.parent.mkdir(); new.write_text("x"); (h / "Done").mkdir(); (h / "Done/final.pdf").write_text("x")
            (h / ".claude/projects/-p" / f"{A}.jsonl").write_text(self.msg(A, "1", "assistant", NOW, [{"type": "tool_use", "id": "t", "name": "Write", "input": {"file_path": "/older/plan.pdf"}}, {"type": "text", "text": "wombat plan"}]) + "\n")
            (h / ".claude/projects/-skip-me" / f"{B}.jsonl").write_text(self.msg(B, "1", "user", NOW, "wombat secret") + "\n")
            (s / "config.json").write_text(json.dumps({"deliveryFolder": "~/Done", "movedFolders": {"~/mid/": "~/new/", "/older/": "/old/", "/old/": "~/mid/"}, "ignoreFoldersContaining": ["-skip-"]}))
            run = lambda *a: subprocess.run([BIN, *a], env={**os.environ, "BACKTRACE_HOME": tmp}, capture_output=True, text=True, timeout=60).stdout
            out = run("wombat"); self.assertIn(A, out); self.assertNotIn(B, out)
            out = run("--artifacts"); self.assertIn(str(new), out); self.assertIn("final.pdf", out)
    def test_title_before_first_message_keeps_folder(self):
        sid = "%08d-0000-4000-8000-000000000000" % 9
        (self.proj / f"{sid}.jsonl").write_text(json.dumps({"type": "ai-title", "aiTitle": "Platypus notes"}) + "\n" + self.msg(sid, "1", "user", NOW - 40 * 86400, "platypus") + "\n")
        self.assertIn(f"cd '{self.home}/work' && claude --resume {sid}", self.run_("platypus"))
    def test_waiting(self): self.assertIn("要我现在去核对吗", self.run_("--waiting"))
    def test_handoff(self):
        out = self.run_("--handoff", "网课网页"); self.assertIn("What the user said", out); self.assertIn("把网课整理成网页", out)
    def test_repeated_topic_outranks_passing_mention(self):
        for sid, n in ((Y, 1), (Z, 8)):
            (self.proj / f"{sid}.jsonl").write_text("\n".join(self.msg(sid, str(i), "user", NOW - (2 if sid == Y else 6) * 86400 + i, f"第{i}次说水獭计划" if i < n else "别的事") for i in range(8)) + "\n")
        out = self.run_("水獭计划"); self.assertLess(out.index(Z), out.index(Y))
    @unittest.skipUnless(os.environ.get("BACKTRACE_WINDOW_TEST") == "1", "opens a real window and takes the keyboard; ask whoever is using the Mac, then set BACKTRACE_WINDOW_TEST=1")
    def test_window_and_keyboard(self):
        for _ in range(3):  # someone using the Mac can take the keyboard away; only then is another try fair
            shutil.rmtree(self.home / "Library", ignore_errors=True); self.run_("--index"); out = self.run_("--selftest")
            if "focus-lost" not in out: break
        self.assertEqual((out.count("ok "), out.count("FAIL")), (21, 0), out)
    def test_shell_quoting(self): self.assertIn("cd '/tmp/a'\\''b; rm -rf x' && codex resume", self.run_("阿尔帕卡接口"))
    def test_same_line_logged_twice(self):
        (self.proj.parent / "-q").mkdir(exist_ok=True)
        (self.proj.parent / "-q" / f"{B}.jsonl").write_text(self.msg(B, "other-id", "user", NOW - 5 * 86400, "把网课整理成网页") + "\n")
        self.assertEqual(self.run_("--handoff", "网课 网页做好了").count("] 把网课整理成网页"), 1)
    def test_parallel_runs(self):
        ps = [subprocess.Popen([BIN, "--index"], env={**os.environ, "BACKTRACE_HOME": str(self.home)}, stdout=-1, stderr=-1, text=True) for _ in range(8)]
        for p in ps: self.assertEqual((p.communicate(timeout=30)[1], p.returncode), ("", 0))
    def test_artifacts_list(self):
        self.assertIn(str(self.report), self.run_("--artifacts")); self.assertIn(str(self.report), self.run_("--artifacts", "网课"))
    def test_opened_files(self):
        """Files opened in any app show up by the time they were opened. Spotlight cannot see the fake home, so its records are written by hand."""
        mine, gone = self.home / "work/租约扫描.pdf", self.home / "work/已删除.pdf"; mine.write_text("x")
        old = self.home / "work/很久以前.pdf"; old.write_text("x")
        d = sqlite3.connect(self.home / "Library/Application Support/Backtrace/index.sqlite", timeout=10)
        try:
            d.executemany("INSERT INTO opened VALUES(?,?,?,?)", [(str(p), p.name, p.suffix[1:], at) for p, at in ((self.report, NOW - 60), (mine, NOW - 30), (gone, NOW), (old, NOW - 40 * 86400))]); d.commit()
            out = self.run_("--artifacts").splitlines()
            self.assertIn("Opened today\tLocal file\t租约扫描.pdf", out[0]); self.assertIn("Opened today\tClaude\t课程精华.html", out[1])
            self.assertEqual(sum("课程精华.html" in l for l in out), 1)
            self.assertNotIn("已删除", "\n".join(out)); self.assertNotIn("很久以前", "\n".join(out))
            self.assertIn(str(mine), self.run_("租约扫描"))
            shown = dict(l.split(": ", 1) for l in self.run_("--snapshot", str(self.home / "s.png"), "light").splitlines() if ": " in l)
            self.assertTrue(shown["Recent"].startswith("租约扫描.pdf (Opened today) | 课程精华.html (Opened today) | "), shown)
            self.assertGreaterEqual(shown["Recent"].count(" | "), 4, shown)  # conversations keep their places
            self.assertTrue(shown["Files"].startswith("租约扫描.pdf"), shown)
            self.assertNotIn("租约扫描", self.run_("--snapshot", str(self.home / "s.png"), "light", "AI Artifacts")); self.assertNotIn("租约扫描", self.run_("--snapshot", str(self.home / "s.png"), "light", "AI Artifacts", "租约扫描"))
        finally: d.execute("DELETE FROM opened"); d.commit(); d.close(); mine.unlink(); old.unlink()
    def fresh(self):
        """A separate fake home, for tests that change or delete histories."""
        t = tempfile.TemporaryDirectory(); self.addCleanup(t.cleanup); h = pathlib.Path(t.name); (h / ".claude/projects/-p").mkdir(parents=True)
        run = lambda *a: subprocess.run([BIN, *a], env={**os.environ, "BACKTRACE_HOME": t.name}, capture_output=True, text=True, timeout=60).stdout
        put = lambda sid, *rows: (h / ".claude/projects/-p" / f"{sid}.jsonl").write_text("\n".join(self.msg(sid, str(i), r, NOW - age * 86400 + i, x) for i, (r, x, age) in enumerate(rows)) + "\n")
        return h, run, put
    def test_deleted_conversation_is_forgotten(self):
        h, run, put = self.fresh(); d = h / ".claude/projects/-p"; made = h / "wombat.pdf"; made.write_text("x")
        put(A, ("user", "quokkaplan for the island", 2), ("assistant", [{"type": "tool_use", "id": "t", "name": "Write", "input": {"file_path": str(made), "content": "x"}}], 2))
        put(B, ("user", "numbatplan stays", 2)); put(F, ("user", "echidnaplan is old", 45))
        c = h / ".codex/sessions/2026"; c.mkdir(parents=True); (h / ".codex/archived_sessions").mkdir()
        (c / f"rollout-{X}.jsonl").write_text("\n".join(json.dumps(r) for r in [{"type": "session_meta", "timestamp": iso(NOW), "payload": {"id": X, "cwd": "/tmp"}},
            {"type": "response_item", "timestamp": iso(NOW), "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": "bilbyplan"}]}}]) + "\n")
        self.assertIn(A, run("quokkaplan")); self.assertIn(X, run("bilbyplan"))
        (d / f"{A}.jsonl").unlink(); (d / f"{F}.jsonl").unlink(); (c / f"rollout-{X}.jsonl").rename(h / ".codex/archived_sessions" / f"rollout-{X}.jsonl")
        self.assertIn("Nothing found", run("quokkaplan")); self.assertIn(B, run("numbatplan"))
        self.assertIn(F, run("echidnaplan"), "Claude Code clears old conversations by itself; those are kept")
        self.assertIn(X, run("bilbyplan"), "archived is not deleted")
        self.assertIn(str(made), run("--artifacts"), "the file is still the user's")
        raw = b"".join(p.read_bytes() for p in (h / "Library/Application Support/Backtrace").iterdir()); self.assertNotIn(b"quokkaplan", raw)
        # A history that cannot be found at all is not a deletion
        (h / ".claude").rename(h / ".claude-away"); self.assertIn(B, run("numbatplan"))
    def test_keep_deleted_setting(self):
        h, run, put = self.fresh(); s = h / "Library/Application Support/Backtrace"; s.mkdir(parents=True); (s / "config.json").write_text('{"keepDeleted": true}')
        put(A, ("user", "quokkaplan", 2)); run("--index"); (h / ".claude/projects/-p" / f"{A}.jsonl").unlink(); self.assertIn(A, run("quokkaplan"))
    def test_only_real_questions_wait(self):
        h, run, put = self.fresh()
        real = ["Should I push it to GitHub?", "要我现在去核对吗？", "Do you want the PDF or the Word file?", "你想用哪个配色？"]
        polite = ["Done. Anything else?", "All set. Does that help?", "做完了。还有什么需要我帮忙的吗？", "改好了。这样可以吗？"]
        for i, q in enumerate(real + polite): put("%08d-0000-4000-8000-00000000000a" % i, ("user", f"task {i}", 1), ("assistant", [{"type": "text", "text": q}], 1))
        out = run("--waiting")
        for q in real: self.assertIn(q, out)
        for i in range(len(real), len(real + polite)): self.assertNotIn("%08d-0000-4000-8000-00000000000a" % i, out)
    def test_machine_text_is_not_the_user(self):
        h, run, put = self.fresh()
        put(A, ("user", "<bash-input>zorilla --run</bash-input>", 1), ("user", "[System: zorilla restarted]", 1), ("user", "my real words about zorilla", 1),
            ("assistant", [{"type": "text", "text": "<heartbeat><decision>NOTIFY</decision><message>zorilla price moved</message></heartbeat>"}], 1),
            ("assistant", [{"type": "text", "text": "<heartbeat><decision>DONT_NOTIFY</decision><message>zorilla quiet</message></heartbeat>"}], 1))
        out = run("--handoff", "zorilla")
        self.assertIn("my real words", out)
        for x in ("--run", "restarted", "heartbeat", "quiet"): self.assertNotIn(x, out)
    def wrote(self, put, sid, *paths, age=2):
        put(sid, ("user", "please do it", age), ("assistant", [{"type": "tool_use", "id": str(i), "name": "Write", "input": {"file_path": str(p), "content": "x"}} for i, p in enumerate(paths)], age))
    def test_search_inside_files(self):
        h, run, put = self.fresh(); w = h / "w"; w.mkdir()
        def office(p, **parts):
            with zipfile.ZipFile(p, "w") as z:
                for n, x in parts.items(): z.writestr(n.replace("__", "/") + ".xml", x)
        (w / "final.md").write_text("# 结论\n鸭嘴兽迁徙路线在三月改变。密码是：hunter2secret " + FAKE_KEY)
        (w / "a.html").write_text("<title>x</title><style>.quollstyle{}</style><script>var quollscript</script><p>考<b>拉</b>体温记录</p>")
        office(w / "b.docx", word__document="<w:p><w:r><w:t>袋</w:t></w:r><w:r><w:t>熊挖洞深度</w:t></w:r></w:p>")
        office(w / "c.xlsx", xl__workbook='<sheets><sheet name="wallabysheet" sheetId="1"/></sheets>', xl__sharedStrings="<si><t>bandicoot count</t></si>")
        office(w / "d.pptx", ppt__slides__slide1="<a:p><a:r><a:t>cassowary budget</a:t></a:r></a:p>")
        self.wrote(put, A, *sorted(w.iterdir()))
        for q, f in (("鸭嘴兽迁徙", "final.md"), ("考拉体温", "a.html"), ("袋熊挖洞", "b.docx"), ("wallabysheet", "c.xlsx"), ("bandicoot count", "c.xlsx"), ("cassowary budget", "d.pptx")):
            self.assertIn(str(w / f), run(q), q)
        self.assertIn("“", run("鸭嘴兽迁徙"), "shows the words that matched")
        for q in ("quollstyle", "quollscript", "hunter2secret"): self.assertIn("Nothing found", run(q))
        raw = lambda: b"".join(p.read_bytes() for p in (h / "Library/Application Support/Backtrace").iterdir())
        self.assertNotIn(FAKE_KEY.encode(), raw()); self.assertNotIn(b"hunter2secret", raw())
        (w / "final.md").write_text("针鼹食谱，已经改写"); self.assertIn("Nothing found", run("鸭嘴兽迁徙")); self.assertIn("final.md", run("针鼹食谱"))
        (w / "d.pptx").unlink(); self.assertIn("Nothing found", run("cassowary budget"))
        s = h / "Library/Application Support/Backtrace"; (s / "config.json").write_text('{"searchInsideFiles": false}')
        self.assertIn("Nothing found", run("针鼹食谱"))
        self.assertEqual(sqlite3.connect(s / "index.sqlite").execute("select count(*) from part").fetchone()[0], 0)
    def test_weak_match_inside_does_not_win(self):
        h, run, put = self.fresh(); w = h / "w"; w.mkdir()
        (w / "vendor.md").write_text("Orats 的用户口碑与价格"); fs = [w / "vendor.md"]
        for i in range(6): fs.append(w / f"n{i}.md"); fs[-1].write_text("评价方法说明，" * 5)
        self.wrote(put, A, *fs)
        out = run("--artifacts", "ORETS 用户评价"); self.assertIn("vendor.md", out.split("\n")[0])
        # Talking about the mistake must not make it a word of its own
        put(B, *[("user", f"note {i}: dictation wrote ORETS", 1) for i in range(8)]); put(F, *[("user", f"Orats quote {i}", 1) for i in range(90)])
        self.assertIn("vendor.md", run("--artifacts", "ORETS 用户评价").split("\n")[0])
    def test_opened_files_are_not_read(self):
        h, run, put = self.fresh(); p = h / "lease.md"; p.write_text("dingoclause"); run("--index")
        d = sqlite3.connect(h / "Library/Application Support/Backtrace/index.sqlite"); d.execute("INSERT INTO opened VALUES(?,?,?,?)", (str(p), "lease.md", "md", NOW)); d.commit(); d.close()
        self.assertIn(str(p), run("lease")); self.assertIn("Nothing found", run("dingoclause"))
    def test_date_in_name(self):
        h, run, put = self.fresh(); w = h / "w"; (w / "2026-11-30").mkdir(parents=True); (w / "x").mkdir(); (w / "y").mkdir()
        fs = [w / n for n in ("2026-11-30.pdf", "2026-11-03.pdf", "20261130_plan.md", "2026-11-30/audit.md", "x/audit.md", "y/audit.md", "v20261199.md")]
        for f in fs: f.write_text("emu" if f.suffix == ".md" else "x")
        self.wrote(put, A, *fs, age=1)  # all made on some other day
        for q in ("11月30号 emu", "2026-11-30 emu", "2026年11月30日 emu", "Nov 30 emu"):
            if time.strftime("%Y", time.gmtime(NOW)) != "2026" and "2026" not in q: continue
            out = run("--artifacts", q).split("\n"); top = "\n".join(out[:2])
            for f in ("20261130_plan.md", "2026-11-30/audit.md"): self.assertIn(f, top, q)
        out = run("--artifacts", "11月30号 pdf"); self.assertIn("2026-11-30.pdf", out); self.assertNotIn("2026-11-03.pdf", out)
        out = run("--artifacts", "emu audit"); self.assertIn("x/audit.md", out); self.assertIn("y/audit.md", out)
    def test_find_by_name(self):
        """The Files view: every name on the Mac, and changes show up without starting again."""
        h, run, put = self.fresh(); lib = h / "Library/Mobile Documents"
        for p in ("Taxes 2026/receipt.pdf", "deep/a/b/my taxes.txt", "code/node_modules/taxes.js", ".hidden/taxes.md", "Library/Caches/taxes.db", "work/Quarterly_Report.pdf", "work/季報-終稿.pdf", "Tax.app/Contents/taxes",
                  "Library/Mobile Documents/com~apple~CloudDocs/taxes-cloud.md", "Library/Mobile Documents/iCloud~md~obsidian/Documents/taxes-note.md", "Library/Mobile Documents/iCloud~md~obsidian/Data/taxes-raw.md", "Private/taxes-secret.txt", "backtrace/x", "work/Cafe\u0301.txt"):
            (h / p).parent.mkdir(parents=True, exist_ok=True); (h / p).write_text("x")
        s = h / "Library/Application Support/Backtrace"; s.mkdir(parents=True); (s / "config.json").write_text('{"filesSkip": ["~/Private/"]}')
        find = lambda q: run("--find", q).replace(str(h) + "/", "").splitlines()
        out = find("taxes"); self.assertEqual(out[0], "Taxes 2026/")
        self.assertEqual(set(out[1:]), {"deep/a/b/my taxes.txt", "Library/Mobile Documents/com~apple~CloudDocs/taxes-cloud.md", "Library/Mobile Documents/iCloud~md~obsidian/Documents/taxes-note.md"})
        for q, f in (("REPORT quarterly", "work/Quarterly_Report.pdf"), ("季报", "work/季報-終稿.pdf"), ("work *.pdf report", "work/Quarterly_Report.pdf"), ("back trace", "backtrace/"), ("café", "work/Cafe\u0301.txt"),
                     ("taxes receipt", "Taxes 2026/receipt.pdf"), ("node_modules", "code/node_modules/"), (str(h) + "/work/季報-終稿.pdf", "work/季報-終稿.pdf")):
            self.assertEqual(find(q)[:1], [f], q)
        self.assertEqual(find("wombat"), ["Nothing found"])
        self.assertFalse((s / "index.sqlite").exists(), "names are not written to disk")
        p = subprocess.Popen([BIN, "--find", "-"], env={**os.environ, "BACKTRACE_HOME": str(h)}, stdin=-1, stdout=-1, text=True); self.addCleanup(lambda: (p.stdin.close(), p.wait(), p.stdout.close()))
        p.stdout.readline()
        def ask(q):
            p.stdin.write(q + "\n"); p.stdin.flush(); out = []
            while not (l := p.stdout.readline()).startswith("= "): out.append(l.strip().replace(str(h) + "/", ""))
            return out
        def soon(q, want):
            end = time.time() + 10
            while (got := ask(q)) != want and time.time() < end: time.sleep(0.1)
            self.assertEqual(got, want, q)
        self.assertEqual(ask("wombat"), [])
        (h / "new/inner").mkdir(parents=True); (h / "new/inner/wombat.txt").write_text("x"); soon("wombat", ["new/inner/wombat.txt"])
        (h / "new").rename(h / "newer"); soon("wombat", ["newer/inner/wombat.txt"])
        (h / "newer/inner/wombat.txt").rename(h / "wombat2.txt"); soon("wombat", ["wombat2.txt"])
        (h / "wombat2.txt").unlink(); soon("wombat", []); shutil.rmtree(h / "newer"); soon("inner", [])
    def test_conversations_open_in_their_app(self):
        out = dict(l.split(": ", 1) for l in self.run_("--tabtest").splitlines())
        for sid, link in ((B, "claude://resume?session=" + B), (X, "codex://threads/" + X), ("ses_1", "opencode://session?id=ses_1"), ("h1", "terminal")):
            sid = sid if "app " + sid in out else F  # a fork stands in for the original
            self.assertEqual(out["app " + sid], link.replace(B, sid)); self.assertEqual(out["no-app " + sid], "terminal")
        self.assertEqual(out["forced"], "terminal"); (self.home / "Library/Application Support/Backtrace/tabs.json").unlink()
    def test_tabs_can_be_dragged(self):
        h, run, put = self.fresh(); got = lambda: dict(l.split(": ", 1) for l in run("--tabtest").splitlines())
        out = got(); self.assertEqual(out["start"], "All, AI Artifacts, Conversations, Running, Files")
        self.assertEqual(out["click"], "Conversations | " + out["start"], "a click selects and moves nothing")
        self.assertEqual(out["drag"], "Conversations | All, Files, AI Artifacts, Conversations, Running", "a drag moves and selects nothing")
        self.assertEqual(out["far"], "Files, AI Artifacts, Conversations, Running, All"); self.assertEqual((out["click-after"], out["next"], out["window-still"]), ("Files", "AI Artifacts", "true"))
        self.assertEqual(got()["start"], out["far"], "remembered")
        self.assertEqual(out["opens"], "All | true")
        s = h / "Library/Application Support/Backtrace/start-tab"; s.write_text("AI Artifacts\n"); self.assertEqual(got()["opens"], "AI Artifacts | true")
        s.write_text("Gone"); self.assertEqual(got()["opens"], "All | true")
        f = h / "Library/Application Support/Backtrace/tabs.json"; f.write_text('["Files", "Gone", "Files"]')
        self.assertEqual(got()["start"], "Files, All, AI Artifacts, Conversations, Running")
        f.write_text('["Files"]'); (h / "quokka.txt").write_text("x")
        for i in range(5): put("%08d-0000-4000-8000-00000000000b" % i, ("user", f"quokka talk {i}", 1))
        run("--index"); self.assertIn("Conversations · ⌘4 for all", run("--snapshot", str(h / "s.png"), "light", "All", "quokka"))
    def test_names_that_are_not_quite_right(self):
        h, run, put = self.fresh(); w = h / "研究"; w.mkdir(); (w / "projects").mkdir()
        for n in ("澳大利亚锂电池回收.pdf", "澳洲金融求职.md", "公里数统计.md", "Quarterly budget review.xlsx", "backtrace-notes.md", "新年计划.md", "status.txt"): (w / n).write_text("x")
        def find(q): return [l.replace(str(w) + "/", "") for l in run("--find", q).splitlines()]
        for q, f in (("澳洲锂矿", "澳大利亚锂电池回收.pdf"), ("澳洲里电", "澳大利亚锂电池回收.pdf"), ("澳洲锂矿 pdf", "澳大利亚锂电池回收.pdf"), ("lithium australia", "澳大利亚锂电池回收.pdf"), ("quaterly bugdet", "Quarterly budget review.xlsx"),
                     ("backtrase", "backtrace-notes.md"), ("budget report", "Quarterly budget review.xlsx"), ("projcets", "projects/"), ("我那个新年的计画", "新年计划.md")):
            self.assertEqual(find(q)[:2], ["Similar names:", f], q)
        self.assertNotIn("公里数统计.md", find("澳洲里电"), "one character that sounds the same is not enough")
        self.assertEqual(find("新年计划"), ["新年计划.md"]); self.assertEqual(find("zorbulent"), ["Nothing found"])
        run("--index"); shown = lambda *a: dict(l.split(": ", 1) for l in run("--snapshot", str(h / "s.png"), "light", *a).splitlines() if ": " in l)
        self.assertTrue(shown("Files", "澳洲锂矿")["Similar names"].startswith(str(w / "澳大利亚锂电池回收.pdf")))
        self.assertTrue(shown("All", "澳洲锂矿")["Files"].startswith(str(w / "澳大利亚锂电池回收.pdf")))
        self.assertEqual(shown("Files", "zorbulent"), {})
    def test_remove_from_list(self):
        h, run, put = self.fresh(); w = h / "w"; w.mkdir(); f, g = w / "wombat.pdf", w / "quokka.pdf"; f.write_text("x"); g.write_text("x")
        put(B, ("user", "numbat plan", 2)); self.wrote(put, A, f, g); run("--index")
        out = dict(l.split(": ", 1) for l in run("--tabtest").splitlines())
        self.assertIn("wombat.pdf", out["removed-file"] + "wombat.pdf"); self.assertEqual(sum(n in out["removed-file"] for n in ("wombat.pdf", "quokka.pdf")), 1, out["removed-file"]); self.assertEqual(out["undone"], "true")
        self.assertEqual(out["removed-all"], "4 | "); self.assertIn(A, out["removed-talks"]); self.assertIn(B, out["removed-talks"]); self.assertTrue(out["removed-talks"].startswith("Removed ")); self.assertEqual(out["all-back"], "true")
        d = sqlite3.connect(h / "Library/Application Support/Backtrace/index.sqlite"); d.execute("INSERT INTO removed VALUES('wombat.pdf',?)", (time.time(),)); d.commit()
        shown = lambda *a: run("--snapshot", str(h / "s.png"), "light", *a)
        self.assertNotIn("wombat.pdf", shown("All")); self.assertNotIn("wombat.pdf", shown("AI Artifacts")); self.assertIn("wombat.pdf", shown("All", "wombat"), "a search still finds it")
        self.assertIn("wombat.pdf", run("--artifacts")); self.assertTrue(f.exists())
        d.execute("INSERT OR REPLACE INTO opened VALUES(?,?,?,?)", (str(f), "wombat.pdf", "pdf", time.time() + 60)); d.commit(); d.close(); self.assertIn("wombat.pdf", shown("All"), "opened again, so it is back")
    def test_folders(self):
        h, run, put = self.fresh(); w = h / "w"; w.mkdir()
        for d in ("行业研究", "wombat research", "Wombat.app", "untitled folder"): (w / d).mkdir()
        for i in range(7): (w / f"wombat {i}").mkdir()
        for f in ("行业研究/锂电池.pdf", "行业研究.md", "wombat.pdf", "锂.txt", "folder icon.png"): (w / f).write_text("x")
        find = lambda q: [l.replace(str(w) + "/", "") for l in run("--find", q).splitlines()]
        for q in ("行业研究/", "行业研究文件夹", "文件夹 行业研究", "行业研究 folder", "Folder 行业研究"): self.assertEqual(find(q), ["行业研究/"], q)
        self.assertEqual(find("行业研究/锂")[0], "行业研究/锂电池.pdf"); self.assertEqual(find("行业研就文件夹")[:2], ["Similar names:", "行业研究/"])
        r = find("wombat/"); self.assertEqual(len(r), 8, r); self.assertNotIn("Wombat.app/", r); self.assertIn("folder icon.png", find("folder icon")); self.assertIn("untitled folder/", find("untitled folder"))
        run("--index"); shown = lambda *a: dict(l.split(": ", 1) for l in run("--snapshot", str(h / "s.png"), "light", *a).splitlines() if ": " in l)
        o = shown("Files", "wombat"); self.assertEqual(list(o), ["Folders · 8 matches, end with / for all", "Files"]); self.assertIn("Wombat.app", o["Files"])
        self.assertEqual(shown("Files", "wombat/")["Folders"].count(" | "), 7)
    def test_drag_out(self):
        h, run, put = self.fresh(); w = h / "w"; w.mkdir(); f = w / "wombat.pdf"; f.write_text("x"); (w / "dragme now").mkdir()
        self.wrote(put, A, f); run("--index"); out = dict(l.split(": ", 1) for l in run("--tabtest").splitlines() if ": " in l)
        self.assertTrue(out["drag-list-talk"].startswith("1 text # Handoff: "), out["drag-list-talk"])
        self.assertEqual((out["drag-list-file"], out["drag-list-file-option"]), (f"1 file {f}", f"1 text {f}"))
        self.assertEqual((out["drag-files-folder"], out["drag-files-folder-option"]), (f"1 text {w}/dragme now", f"1 file {w}/dragme now"))
        self.assertEqual((out["held-list-talk"], out["held-list-file"], out["held-files-folder"]), ("Handoff brief, Handoff brief", "File, File path", "Folder path, Folder"))
        for k in ("held-shows", "held-selected", "held-faint", "held-shrinks-once"): self.assertEqual(out[k], "true", k)
        self.assertEqual((out["rows-right"], out["double-click"]), ("true 0", "true"), out.get("row-wrong"))
        self.assertEqual((out["row-click"], out["drag-window"], out["window-still"]), ("true", "true", "true")); self.assertEqual(out["row-menu"], "Open, Show in Finder, Copy Path, -, Remove from List")
    def test_particles_inside_words(self):
        """请, 的 and 了 are left out of a search when they stand alone, never when they are part of a word."""
        h, run, put = self.fresh()
        for i, w in enumerate(("申请材料清单", "目的地列表", "邀请函模板", "了解情况", "把握机会")): put("%08d-0000-4000-8000-00000000000c" % i, ("user", w, 2))
        put(A, ("user", "别的什么都没有", 2))
        for i, q in enumerate(("申请", "目的", "邀请函", "了解", "把握")):
            out = run(q); self.assertIn("%08d-0000-4000-8000-00000000000c" % i, out, q); self.assertNotIn(A, out, q)
        self.assertIn("%08d-0000-4000-8000-00000000000c" % 0, run("请把我的申请材料找出来吧"))
    def test_words_that_start_like_a_month(self):
        h, run, put = self.fresh(); put(A, ("user", "marketing 12 slides, 5 junior roles", 2)); put(B, ("user", "something else", 2))
        shown = lambda q: run("--snapshot", str(h / "s.png"), "light", "All", q)
        for q in ("marketing 12", "5 junior"): self.assertIn("marketing 12", run(q), q); self.assertNotIn(B, run(q), q)
        d = time.localtime(NOW - 2 * 86400); self.assertIn(B, run(time.strftime("%B ", d) + str(d.tm_mday)), "a real date still works")
    def codex(self, h, name, sid, *said, start=0):
        c = h / ".codex/sessions/2026"; c.mkdir(parents=True, exist_ok=True); p = c / name
        p.write_text("\n".join(json.dumps(r, ensure_ascii=False) for r in [{"type": "session_meta", "timestamp": iso(NOW - 900 + start), "payload": {"id": sid, "cwd": "/tmp"}},
            *[{"type": "response_item", "timestamp": iso(NOW - 899 + start + i), "payload": {"type": "message", "role": "user", "content": [{"type": "input_text", "text": t}]}} for i, t in enumerate(said)]]) + "\n"); return p
    @unittest.skipUnless(shutil.which("zstd"), "needs zstd")
    def test_codex_compressed_logs(self):
        h, run, put = self.fresh(); pack = lambda p: subprocess.run(["zstd", "-q", "--rm", str(p)], check=True)
        pack(self.codex(h, f"rollout-1-{X}.jsonl", X, "quokka ledger")); self.assertIn("codex resume " + X, run("quokka"), "was compressed before it was ever read")
        p = self.codex(h, f"rollout-2-{Y}.jsonl", Y, "numbat ledger"); self.assertIn(Y, run("numbat")); pack(p)
        out = run("--handoff", "numbat"); self.assertIn("codex resume " + Y, out, "compressed is not deleted"); self.assertEqual(out.count("] numbat ledger"), 1); self.assertIn("Added 0 messages", run("--index"))
        (h / f".codex/sessions/2026/rollout-3-{Z}.jsonl.zst").write_bytes(b"not zstd"); self.assertIn(X, run("quokka"), "a damaged one is skipped")
    def test_codex_log_in_parts(self):
        h, run, put = self.fresh(); self.codex(h, f"rollout-1-{X}.jsonl", X, "quokka one"); self.codex(h, f"rollout-2-{X}_{Y}.jsonl", X, "quokka two", start=60)
        out = run("--handoff", "quokka"); self.assertIn("quokka one", out); self.assertIn("quokka two", out, "both parts belong to one conversation"); self.assertIn("codex resume " + X, out)
        (h / ".codex/session_index.jsonl").write_text(json.dumps({"id": X, "thread_name": "Renamed later"}) + "\n"); self.assertIn("Renamed later", run("quokka"))
    def test_answered_in_a_fork(self):
        h, run, put = self.fresh(); ask = ("assistant", [{"type": "text", "text": "Shall I push the wombat build?"}], 3)
        put(A, ("user", "wombat build", 3), ask); self.assertIn("Shall I push", run("--waiting"))
        rows = [self.msg(F, "0", "user", NOW - 3 * 86400, "wombat build"), self.msg(F, "1", "assistant", NOW - 3 * 86400 + 1, ask[1]), self.msg(F, "2", "user", NOW - 86400, "yes"), self.msg(F, "3", "assistant", NOW - 86400 + 5, [{"type": "text", "text": "Pushed."}])]
        (h / ".claude/projects/-p" / f"{F}.jsonl").write_text("\n".join(rows) + "\n"); self.assertNotIn("Shall I push", run("--waiting"))
    def test_list_changes_under_the_mouse_and_keyboard(self):
        h, run, put = self.fresh()
        for i in range(3): put("%08d-0000-4000-8000-00000000000d" % i, ("user", f"wombat {i}", i + 1))
        run("--index"); out = dict(l.split(": ", 1) for l in run("--tabtest").splitlines() if ": " in l)
        self.assertEqual(out["menu-row"], "true", "a right-click menu keeps its row")
        self.assertEqual((out["composing"], out["composed"]), ("ni hao | true | ''", "你好 | 你好"), "pinyin is not cut short")
    def test_language(self):
        h, run, put = self.fresh(); s = h / "Library/Application Support/Backtrace"; f = h / "wombat.pdf"; f.write_text("x"); (h / "wombat box").mkdir()
        self.wrote(put, A, f); run("--index")
        def groups(lang, *a):
            os.environ["BACKTRACE_LANG"] = lang
            try: return [l.split(": ")[0] for l in run("--snapshot", str(h / "s.png"), "light", *a).splitlines() if ": " in l]
            finally: os.environ["BACKTRACE_LANG"] = "en"
        for lang, want in (("en-US", ["Folders", "Files"]), ("zh-Hans-CN", ["文件夹", "文件"]), ("zh-Hant-TW", ["文件夾", "文件"]), ("fr-FR", ["Folders", "Files"])): self.assertEqual(groups(lang, "Files", "wombat"), want, lang)
        self.assertEqual(groups("zh-Hans", "All", "wombat").count("文件"), 1, "one list of files in Chinese too")
        (s / "language").write_text("zh"); self.assertEqual(groups("en-US", "Files", "wombat"), ["文件夹", "文件"])
        (s / "language").write_text("en"); self.assertEqual(groups("zh-Hans", "Files", "wombat"), ["Folders", "Files"])
        (s / "language").write_text("zh"); self.assertIn("2 days ago", run("--artifacts"), "agents read the command line, so it stays in English")
    def test_own_shortcut(self):
        h, run, put = self.fresh(); out = dict(l.split(": ", 1) for l in run("--tabtest").splitlines())
        self.assertEqual(out["bare"], "Add ⌘, ⌥ or ⌃, or ⇧G could no longer be typed | none"); self.assertEqual(out["cmd-only"], "Apps use ⌘C themselves. Add ⌥, ⌃ or ⇧ | none")
        self.assertEqual(out["good"], "done | ⌃⌥⇧⌘F18 | true"); self.assertEqual(out["cancel"], "done | ⌃⌥⇧⌘F18 | true"); self.assertEqual(out["taken-by-macOS"], "macOS already uses ⌘Space")
        self.assertEqual(out["shortcut-menu"], "Shortcut ⌥N, Shortcut ⌃⌥N, Shortcut ⌘⇧Space, ✓Shortcut ⌃⌥⇧⌘F18, Record Another Shortcut…")
    def test_tabs_can_be_hidden(self):
        h, run, put = self.fresh(); got = lambda: dict(l.split(": ", 1) for l in run("--tabtest").splitlines()); s = h / "Library/Application Support/Backtrace"
        out = got()
        self.assertEqual(out["menu"], "Hide “AI Artifacts”, -, ✓Files, ✓AI Artifacts, ✓Conversations, ✓Running, ✓All, -, Reset Tabs")
        self.assertEqual(out["hide"], "Files | Files, Conversations, Running, All | 4", "the tab in use was hidden, so its neighbour takes over")
        self.assertEqual(out["drag-hidden"], "Files | Conversations, Files, Running, All | 4 | Conversations, AI Artifacts, Files, Running, All", "a hidden tab keeps its place")
        self.assertEqual(out["key-4"], "All"); self.assertEqual(out["last"], "All | All | 1 | false", "the last tab stays"); self.assertEqual(out["back"], "All | Files, All | 2")
        (s / "tabs.json").unlink(); (s / "hidden-tabs.json").write_text('["All", "Conversations"]'); (h / "quokka.txt").write_text("x")
        self.assertEqual(got()["opens"].split(" |")[0], "AI Artifacts", "All is hidden, so the first visible tab opens")
        (s / "tabs.json").unlink(); (s / "hidden-tabs.json").write_text('["Conversations"]')
        for i in range(5): put("%08d-0000-4000-8000-00000000000b" % i, ("user", f"quokka talk {i}", 1))
        run("--index"); self.assertIn("Conversations: ", run("--snapshot", str(h / "s.png"), "light", "All", "quokka"), "no shortcut to a hidden tab")
        (s / "hidden-tabs.json").write_text('["All", "AI Artifacts", "Conversations", "Running", "Files"]'); self.assertTrue(got()["start"])
    def test_files_in_window(self):
        h, run, put = self.fresh(); w = h / "w"; w.mkdir(); (w / "quokka.pdf").write_text("x"); (h / "quokka").mkdir(); (w / "old quokka.pdf").write_text("x")
        self.wrote(put, A, w / "quokka.pdf"); run("--index")
        shown = lambda *a: dict(l.split(": ", 1) for l in run("--snapshot", str(h / "s.png"), "light", *a).splitlines() if ": " in l)
        out = shown("All", "quokka"); self.assertEqual(list(out), ["Files"]); names = out["Files"].split(" | "); self.assertEqual(names[0], str(h / "quokka")); self.assertEqual(len(names), 3, names); self.assertEqual(sum("/quokka.pdf" in n or n.startswith("quokka.pdf (") for n in names), 1, "one row per file")
        for i in range(5): put("%08d-0000-4000-8000-00000000000b" % i, ("user", f"quokka talk {i}", 1))
        run("--index"); many = shown("All", "quokka"); self.assertEqual(list(many)[:2], ["Conversations · ⌘3 for all", "Files"]); self.assertEqual(many["Conversations · ⌘3 for all"].count(" | "), 2)
        self.assertEqual(shown("Conversations", "quokka")["Conversations"].count(" | "), 4)
        (w / "notes.md").write_text("numbat census"); self.wrote(put, B, w / "notes.md"); run("--index"); (h / "numbat").mkdir()
        out = shown("All", "numbat"); self.assertEqual(out["Files"].split(" | ")[0], str(h / "numbat")); self.assertIn("notes.md (", out["Files"], "found by what is in it, in the same list")
        out = shown("Files", "quokka"); self.assertEqual(list(out), ["Folders", "Files"]); self.assertEqual(out["Folders"], str(h / "quokka"))
        self.assertEqual(shown("Files"), {})
        self.assertNotIn(str(h / "quokka"), shown("All", "please do it").get("Files", ""))
    def test_nothing_found(self): self.assertIn("Nothing found", self.run_("qzxwvk"))
    def test_z_incremental_and_readonly(self):
        self.assertIn("Added 0 messages", self.run_("--index")); now = self.digest(); self.assertEqual(self.before, {k: now[k] for k in self.before})
        p = self.proj / f"{B}.jsonl"
        with p.open("a") as f: f.write('完的那句海獭"},"timestamp":"' + iso(NOW) + '"}\n')  # finish the half-written line
        self.assertIn("Added 1 messages", self.run_("--index")); self.assertIn(B, self.run_("海獭"))


if __name__ == "__main__": unittest.main()
