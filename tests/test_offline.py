"""Offline regression checks: temporary repos/config, mocked transport, no gateway."""
import argparse
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

SPEC = importlib.util.spec_from_file_location("ccg", Path(__file__).resolve().parents[1] / "scripts" / "ccg.py")
ccg = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(ccg)
CFG = {"baseUrl": "https://gateway.invalid/v1", "apiKey": "offline-fixture", "timeoutSec": 1,
       "planModel": "group/planner", "frontendModel": "group/gemini",
       "codeModel": "group/coder", "reviewModel": "group/reviewer"}


class OfflineTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.addCleanup(patch.stopall)
        patch.object(ccg.Path, "home", return_value=self.root).start()
        patch.dict(os.environ, {"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
                                "GIT_TERMINAL_PROMPT": "0"}, clear=True).start()
        # An accidental unmocked network call must fail this test, never leave the host.
        patch("socket.socket.connect", side_effect=AssertionError("network forbidden")).start()
        patch.object(ccg.time, "sleep").start()

    def config(self, **overrides):
        data = dict(CFG, **overrides)
        path = self.root / ".ccg.json"
        path.write_text(json.dumps(data))
        path.chmod(0o600)
        return path

    def args(self, **kwargs):
        return argparse.Namespace(base_url="", api_key="", allow_insecure_http=kwargs.get("allow", False))

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.root), *args], check=True, capture_output=True, text=True, timeout=10).stdout

    def repo(self):
        self.git("init", "-q")
        (self.root / "code.txt").write_text("before\n")
        self.git("add", "code.txt")
        self.git("-c", "user.name=Offline", "-c", "user.email=offline@example.invalid", "commit", "-qm", "base")

    def quiet(self, fn, *args):
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return fn(*args)

    def test_config_routes_and_transport_are_separate(self):
        path = self.config(baseUrl="http://gateway.invalid/v1")
        original = path.read_bytes()
        with self.assertRaisesRegex(RuntimeError, "plaintext HTTP"):
            ccg.load_config(self.args())
        cfg = self.quiet(ccg.load_config, self.args(allow=True))
        self.assertEqual(cfg["planModel"], CFG["planModel"])
        self.assertEqual(cfg["codeModel"], CFG["codeModel"])
        self.assertEqual(original, path.read_bytes())
        with self.assertRaisesRegex(RuntimeError, "credential"):
            ccg.check_outbound_text('"apiKey": "offline-secret-value"')
        with patch.dict(os.environ, {"CCG_ALLOW_INSECURE_HTTP": "1"}):
            self.assertEqual(self.quiet(ccg.load_config, self.args())["baseUrl"], cfg["baseUrl"])
        for url in ("file:///tmp/example", "https://user:pass@gateway.invalid/v1", "https://gateway.invalid/v1?key=value"):
            self.config(baseUrl=url)
            with self.assertRaisesRegex(RuntimeError, "Gateway URL"):
                ccg.load_config(self.args())

    def test_config_permissions_parse_and_precedence(self):
        path = self.config(planModel="group/custom-plan", codeModel="group/custom-code")
        with patch.dict(os.environ, {"MAGPIE_BASE_URL": "https://env.invalid/v1"}):
            args = self.args()
            args.base_url = "https://cli.invalid/v1"
            cfg = ccg.load_config(args)
            self.assertEqual(cfg["baseUrl"], args.base_url)
            self.assertEqual(cfg["planModel"], "group/custom-plan")
            self.assertEqual(cfg["codeModel"], "group/custom-code")
        if os.name != "nt":
            path.chmod(0o644)
            with self.assertRaisesRegex(RuntimeError, "permissions"):
                ccg.load_config(self.args())
            path.chmod(0o600)
        path.write_text("{invalid")
        with self.assertRaisesRegex(RuntimeError, "Failed to parse"):
            ccg.load_config(self.args())

    def test_context_missing_binary_overflow_and_read_failure(self):
        file = self.root / "input.txt"
        with self.assertRaisesRegex(RuntimeError, "missing"):
            ccg.read_context_files([str(file)])
        for data in (b"a\x00b", b"a" * 4096 + b"\x00"):
            file.write_bytes(data)
            with self.assertRaisesRegex(RuntimeError, "Binary"):
                ccg.read_context_files([str(file)])
        file.write_bytes(b"\xff")
        with self.assertRaises(UnicodeDecodeError):
            ccg.read_context_files([str(file)])
        file.write_text("abcdef")
        with self.assertRaisesRegex(RuntimeError, "budget|truncated"):
            ccg.read_context_files([str(file)], 5)
        section = f"### File: {file}\n```\nabcdef\n```"
        self.assertEqual(section, ccg.read_context_files([str(file)], len(section)))
        with self.assertRaisesRegex(RuntimeError, "truncated"):
            ccg.read_context_files([str(file)], len(section) - 1)
        with self.assertRaisesRegex(RuntimeError, "budget"):
            ccg.read_context_files([str(file), str(file)], len(section))
        with patch.object(ccg, "read_bounded_file", side_effect=PermissionError("denied")):
            with self.assertRaises(PermissionError):
                ccg.read_context_files([str(file)])

    def test_sensitive_paths_symlinks_and_patterns(self):
        for name in (".env.local", ".ccg.json", ".magpie-council.json", ".ssh/config", "credentials/a", "a.pem"):
            with self.subTest(name=name), self.assertRaises(RuntimeError):
                ccg.check_sensitive_path(self.root / name)
        target = self.root / "regular.txt"
        target.write_text("ordinary")
        link = self.root / "alias.txt"
        try:
            link.symlink_to(target)
        except OSError:
            self.skipTest("symlinks unavailable")
        with self.assertRaisesRegex(RuntimeError, "symlink"):
            ccg.read_context_files([str(link)])
        for text in ("-----BEGIN PRIVATE KEY-----", "Bearer abcdefghijklmnopqrst", "password=abcdefghijk", '"apiKey": "abcdefghijk"'):
            with self.subTest(text=text), self.assertRaises(RuntimeError):
                ccg.check_outbound_text(text)

    def test_repo_staged_unstaged_and_odd_untracked_names(self):
        self.repo()
        (self.root / "code.txt").write_text("staged\n")
        self.git("add", "code.txt")
        (self.root / "code.txt").write_text("unstaged\n")
        (self.root / ' new\n"file.txt').write_text("untracked-content")
        text = ccg.get_git_diff(str(self.root))
        for expected in ("+staged", "+unstaged", "untracked-content"):
            self.assertIn(expected, text)
        with self.assertRaisesRegex(RuntimeError, "truncated"):
            ccg.get_git_diff(str(self.root), 1)

    def test_repo_sensitive_tracked_and_binary_changes(self):
        self.repo()
        (self.root / ".env.local").write_text("ordinary-looking content")
        self.git("add", ".env.local")
        with self.assertRaisesRegex(RuntimeError, "sensitive-path"):
            ccg.get_git_diff(str(self.root))
        self.git("rm", "--cached", "-q", ".env.local")
        (self.root / ".env.local").unlink()
        (self.root / "code.txt").write_bytes(b"\x00new\x00")
        with self.assertRaisesRegex(RuntimeError, "Binary"):
            ccg.get_git_diff(str(self.root))

    def test_repo_subdirectory_and_sensitive_rename(self):
        self.repo()
        subdir = self.root / "nested"
        subdir.mkdir()
        (self.root / "code.txt").write_text("outside nested folder\n")
        (self.root / "new.txt").write_text("root untracked")
        self.git("config", "diff.relative", "true")
        text = ccg.get_git_diff(str(subdir))
        self.assertIn("outside nested folder", text)
        self.assertIn("root untracked", text)
        (self.root / ".env").write_text("private but no secret pattern\n")
        self.git("add", ".env")
        self.git("-c", "user.name=Offline", "-c", "user.email=offline@example.invalid", "commit", "-qm", "fixture")
        self.git("mv", ".env", "renamed.txt")
        with self.assertRaisesRegex(RuntimeError, "sensitive-path"):
            ccg.get_git_diff(str(self.root))

    def submodule_repo(self):
        self.repo()
        nested = self.root / "vendor"
        nested.mkdir()
        self.git("-C", str(nested), "init", "-q")
        (nested / "module.txt").write_text("module base\n")
        self.git("-C", str(nested), "add", "module.txt")
        self.git("-C", str(nested), "-c", "user.name=Offline", "-c", "user.email=offline@example.invalid", "commit", "-qm", "module base")
        old = self.git("-C", str(nested), "rev-parse", "HEAD").strip()
        self.git("update-index", "--add", "--cacheinfo", f"160000,{old},vendor")
        self.git("-c", "user.name=Offline", "-c", "user.email=offline@example.invalid", "commit", "-qm", "gitlink base")
        # The explicit diff option must override repository-level ignoring.
        self.git("config", "diff.ignoreSubmodules", "all")
        self.git("config", "diff.submodule", "log")
        return nested

    def assert_submodule_refused_before_model(self):
        with patch.object(ccg, "call_model", return_value={"ok": True, "model": "fixture", "text": "LGTM"}) as remote:
            with self.assertRaisesRegex(RuntimeError, r"\[INCOMPLETE\].*[Ss]ubmodule"):
                self.quiet(ccg.run_review, CFG, "review", "", str(self.root))
            remote.assert_not_called()
            with patch.object(ccg, "load_config", return_value=CFG), patch.object(ccg.sys, "argv", ["ccg.py", "review", "-r", str(self.root)]):
                with self.assertRaises(SystemExit) as result:
                    self.quiet(ccg.main)
                self.assertEqual(result.exception.code, 1)
            remote.assert_not_called()

    def test_repo_submodule_staged_and_unstaged(self):
        nested = self.submodule_repo()
        (nested / "module.txt").write_text("module next\n")
        self.git("-C", str(nested), "add", "module.txt")
        self.git("-C", str(nested), "-c", "user.name=Offline", "-c", "user.email=offline@example.invalid", "commit", "-qm", "module next")
        with self.subTest(scope="unstaged commit"):
            self.assert_submodule_refused_before_model()
        new = self.git("-C", str(nested), "rev-parse", "HEAD").strip()
        self.git("update-index", "--cacheinfo", f"160000,{new},vendor")
        with self.subTest(scope="staged commit"):
            self.assert_submodule_refused_before_model()

    def test_repo_submodule_dirty_and_untracked(self):
        nested = self.submodule_repo()
        (nested / "module.txt").write_text("dirty\n")
        with self.subTest(scope="dirty tracked content"):
            self.assert_submodule_refused_before_model()
        (nested / "module.txt").write_text("module base\n")
        (nested / "new.txt").write_text("untracked inside module\n")
        with self.subTest(scope="untracked module content"):
            self.assert_submodule_refused_before_model()

    def test_repo_submodule_add_delete_and_type_change(self):
        self.repo()
        head = self.git("rev-parse", "HEAD").strip()
        self.git("update-index", "--add", "--cacheinfo", f"160000,{head},vendor")
        with self.subTest(scope="staged addition"):
            self.assert_submodule_refused_before_model()
        self.git("-c", "user.name=Offline", "-c", "user.email=offline@example.invalid", "commit", "-qm", "gitlink")
        self.git("update-index", "--force-remove", "vendor")
        with self.subTest(scope="staged deletion"):
            self.assert_submodule_refused_before_model()
        (self.root / "vendor").write_text("regular file\n")
        self.git("add", "vendor")
        with self.subTest(scope="gitlink to regular file"):
            self.assert_submodule_refused_before_model()

    def test_repo_submodule_summary_never_reaches_model(self):
        # A short-format summary need not contain a 'Subproject commit' line.
        self.submodule_repo()
        real_run = ccg.subprocess.run
        for cached, modes in ((False, "160000 160000"), (True, "000000 160000"), (True, "160000 000000")):
            patch_calls = []
            def run(cmd, *args, **kwargs):
                if cmd[3] == "diff" and ("--cached" in cmd) == cached:
                    summary = "diff --git a/vendor b/vendor\nSubmodule vendor 1234567..7654321 (commits not present)\n"
                    if "--raw" in cmd:
                        raw = f":{modes} 1234567 7654321 M\x00vendor\x00"
                        return subprocess.CompletedProcess(cmd, 0, raw + ("\x00" + summary if "--patch" in cmd else ""), "")
                    patch_calls.append(cmd)
                    return subprocess.CompletedProcess(cmd, 0, summary, "")
                return real_run(cmd, *args, **kwargs)
            with self.subTest(cached=cached, modes=modes), patch.object(ccg.subprocess, "run", side_effect=run):
                self.assert_submodule_refused_before_model()
                # Patch-only output is a before/after consistency guard, not
                # the material sent; the raw+patch capture blocks before transport.
                self.assertEqual(len(patch_calls), 2)

    def test_repo_change_between_git_scopes_is_refused_before_model(self):
        self.repo()
        (self.root / "code.txt").write_text("staged\n")
        self.git("add", "code.txt")
        (self.root / "code.txt").write_text("unstaged before race\n")
        real_run = ccg.subprocess.run
        changed = False

        def run(cmd, *args, **kwargs):
            nonlocal changed
            result = real_run(cmd, *args, **kwargs)
            if cmd[3] == "diff" and "--cached" in cmd and "--patch" in cmd and "--raw" in cmd and not changed:
                changed = True
                (self.root / "code.txt").write_text("late concurrent edit\n")
            return result

        with patch.object(ccg.subprocess, "run", side_effect=run), patch.object(ccg, "call_model") as remote:
            with self.assertRaisesRegex(RuntimeError, "changed during input collection"):
                self.quiet(ccg.get_git_diff, str(self.root))
            remote.assert_not_called()

    def test_repo_untracked_inventory_change_is_refused_before_model(self):
        self.repo()
        (self.root / "code.txt").write_text("tracked edit\n")
        real_run = ccg.subprocess.run
        added = False

        def run(cmd, *args, **kwargs):
            nonlocal added
            result = real_run(cmd, *args, **kwargs)
            if cmd[3] == "ls-files" and not added:
                added = True
                (self.root / "late.txt").write_text("late untracked file\n")
            return result

        with patch.object(ccg.subprocess, "run", side_effect=run), patch.object(ccg, "call_model") as remote:
            with self.assertRaisesRegex(RuntimeError, "changed during input collection"):
                self.quiet(ccg.get_git_diff, str(self.root))
            remote.assert_not_called()

    def test_repo_untracked_content_change_is_refused_before_model(self):
        self.repo()
        (self.root / "code.txt").write_text("tracked edit\n")
        untracked = self.root / "new.txt"
        untracked.write_text("initial content\n")
        real_read = ccg.read_bounded_file
        changed = False

        def read_file(fp, limit):
            nonlocal changed
            result = real_read(fp, limit)
            if Path(fp) == untracked and not changed:
                changed = True
                untracked.write_text("late replacement content\n")
            return result

        with patch.object(ccg, "read_bounded_file", side_effect=read_file), patch.object(ccg, "call_model") as remote:
            with self.assertRaisesRegex(RuntimeError, "changed during input collection"):
                self.quiet(ccg.get_git_diff, str(self.root))
            remote.assert_not_called()

    def test_repo_submodule_race_does_not_recollect_patch(self):
        self.repo()
        (self.root / "code.txt").write_text("authorized captured edit\n")
        self.git("add", "code.txt")
        (self.root / "code.txt").write_text("authorized unstaged edit\n")
        real_run = ccg.subprocess.run
        for cached in (False, True):
            captured = []
            patch_calls = []
            def run(cmd, *args, **kwargs):
                if cmd[3] == "diff" and ("--cached" in cmd) == cached and "--raw" not in cmd:
                    patch_calls.append(cmd)
                    return subprocess.CompletedProcess(cmd, 0, "diff --git a/vendor b/vendor\nSubmodule vendor 1234567..7654321 (commits not present)\n", "")
                result = real_run(cmd, *args, **kwargs)
                if cmd[3] == "diff" and ("--cached" in cmd) == cached and "--raw" in cmd and "--patch" in cmd:
                    captured.append(result.stdout)
                return result
            with self.subTest(cached=cached), patch.object(ccg.subprocess, "run", side_effect=run), patch.object(ccg, "call_model", return_value={"ok": True, "model": "fixture", "text": "LGTM"}) as remote:
                self.assertTrue(self.quiet(ccg.run_review, CFG, "review", "", str(self.root)))
                self.assertEqual(len(patch_calls), 2)
                remote.assert_called_once()
                sent = remote.call_args.args[3]
                self.assertNotIn("Submodule vendor", sent)
                self.assertIn(captured[0].split("\x00\x00", 1)[-1].strip(), sent)

    def test_repo_malformed_snapshot_refused_before_model(self):
        self.repo()
        raw = ":100644 100644 abc def M\x00code.txt"
        body = "diff --git a/code.txt b/code.txt\n"
        real_run = ccg.subprocess.run
        for output in (raw + "\x00", raw + "\x00\x00", body,
                       "invalid\x00code.txt\x00\x00" + body,
                       raw + "\x00extra\x00\x00" + body,
                       raw + "\x00\x00" + body + "\x00"):
            def run(cmd, *args, **kwargs):
                if cmd[3] == "diff":
                    return subprocess.CompletedProcess(cmd, 0, output, "")
                return real_run(cmd, *args, **kwargs)
            with self.subTest(output=repr(output)), patch.object(ccg.subprocess, "run", side_effect=run), patch.object(ccg, "call_model") as remote, patch.object(ccg, "load_config", return_value=CFG), patch.object(ccg.sys, "argv", ["ccg.py", "review", "-r", str(self.root)]):
                with self.assertRaises(SystemExit) as result:
                    self.quiet(ccg.main)
                self.assertEqual(result.exception.code, 1)
                remote.assert_not_called()

    def test_repo_raw_header_like_filename_is_not_a_gitlink(self):
        self.repo()
        name = ":160000 160000 abc def M\nordinary.txt"
        (self.root / name).write_text("ordinary tracked addition\n")
        self.git("add", "--", "./" + name)
        self.assertIn("ordinary tracked addition", ccg.get_git_diff(str(self.root)))

    def test_context_and_git_budgets_include_framing(self):
        files = [self.root / "first.txt", self.root / "second.txt"]
        for file in files:
            file.write_text("")
        context = ccg.read_context_files([str(file) for file in files])
        self.assertEqual(context, ccg.read_context_files([str(file) for file in files], len(context)))
        with self.assertRaisesRegex(RuntimeError, "budget|truncated"):
            ccg.read_context_files([str(file) for file in files], len(context) - 1)
        self.repo()
        (self.root / "code.txt").write_text("updated\n")
        diff = ccg.get_git_diff(str(self.root))
        self.assertEqual(diff, ccg.get_git_diff(str(self.root), len(diff)))
        with self.assertRaisesRegex(RuntimeError, "budget|truncated"):
            ccg.get_git_diff(str(self.root), len(diff) - 1)
        for file in files:
            file.unlink()
        tracked = ccg.get_git_diff(str(self.root))
        with self.assertRaisesRegex(RuntimeError, "truncated"):
            ccg.get_git_diff(str(self.root), len(tracked) - 1)

    def test_repo_no_changes_and_git_failures(self):
        self.repo()
        with self.assertRaisesRegex(RuntimeError, "No changes"):
            ccg.get_git_diff(str(self.root))
        real_run = ccg.subprocess.run
        for failed in ("rev-parse", "diff", "ls-files", "status"):
            def run(cmd, *args, **kwargs):
                if cmd[3] == failed:
                    return subprocess.CompletedProcess(cmd, 128, "", "fixture failure")
                return real_run(cmd, *args, **kwargs)
            with self.subTest(failed=failed), patch.object(ccg.subprocess, "run", side_effect=run):
                with self.assertRaisesRegex(RuntimeError, "failed"):
                    ccg.get_git_diff(str(self.root))

    def response(self, content="LGTM", reason="stop", **message):
        body = {"choices": [{"message": dict(content=content, **message), "finish_reason": reason}]}
        class Response:
            headers = {}
            def __enter__(self):
                return self
            def __exit__(self, *args):
                pass
            def read(self):
                return json.dumps(body).encode()
        return Response()

    def test_response_completeness_and_identity(self):
        cases = [("LGTM", "stop", True), ("", "stop", False), ("  ", "stop", False),
                 ("LGTM", "length", False), ("LGTM", None, False), ("LGTM", "content_filter", False),
                 (None, "stop", False), ([], "stop", False)]
        for content, reason, expected in cases:
            with self.subTest(content=content, reason=reason), patch.object(ccg.urllib.request, "build_opener") as opener:
                opener.return_value.open.return_value = self.response(content, reason, reasoning_content="internal notes")
                result = ccg.call_model(CFG, CFG["planModel"], "system", "question")
                self.assertEqual(result["ok"], expected)
                self.assertIn("reported=unreported", result["model"])
                self.assertIn("identity unverified", result["model"])
        with self.assertRaisesRegex(RuntimeError, "redirect refused"):
            ccg.NoRedirect().redirect_request(None, None, 302, "", {}, "http://other.invalid")

    def test_secret_blocked_before_transport(self):
        with patch.object(ccg.urllib.request, "build_opener") as opener:
            with self.assertRaises(RuntimeError):
                ccg.call_model(CFG, CFG["planModel"], "system", "password=abcdefghijk")
            opener.assert_not_called()

    def test_review_findings_and_missing_conclusion(self):
        for text, ok, expected in [("LGTM", True, True), ("**LGTM**", True, True),
                                   ("- **[Blocker]** bug\nLGTM", True, False),
                                   ("1. [Concern] unresolved\nLGTM", True, False),
                                   ("[INCOMPLETE] missing tests\nLGTM", True, False),
                                   ("looks fine", True, False), ("LGTM", False, False)]:
            with self.subTest(text=text), patch.object(ccg, "call_model", return_value={"ok": ok, "model": "fixture", "text": text}):
                self.assertEqual(self.quiet(ccg.run_review, CFG, "review supplied design", "", ""), expected)

    def test_debate_round_failures_and_explicit_one_round(self):
        for fail in ("first-architect", "first-both", "second-architect", "second-engineer", "second-both", "none"):
            def call(cfg, model, system, prompt):
                second = "peer model" in system
                side = "architect" if model == CFG["planModel"] else "engineer"
                bad = fail in (("second-" if second else "first-") + side,
                               ("second-" if second else "first-") + "both")
                return {"ok": not bad, "model": model, "text": "fixture"}
            with self.subTest(fail=fail), patch.object(ccg, "call_model", side_effect=call):
                self.assertEqual(self.quiet(ccg.run_debate, CFG, "task", "context", 2), fail == "none")
        with patch.object(ccg, "call_model", return_value={"ok": True, "model": "fixture", "text": "answer"}) as mock:
            self.assertTrue(self.quiet(ccg.run_debate, CFG, "task", "", 1))
            self.assertEqual(mock.call_count, 2)

    def test_four_role_routing_frontend_review_and_consult(self):
        with patch.object(ccg, "call_model", return_value={"ok": True, "model": "fixture", "text": "ui code"}) as mock:
            self.assertTrue(self.quiet(ccg.run_frontend, CFG, "build header", ""))
            self.assertEqual(mock.call_args[0][1], CFG["frontendModel"])
        with patch.object(ccg, "call_model", return_value={"ok": True, "model": "fixture", "text": "LGTM"}) as mock:
            self.assertTrue(self.quiet(ccg.run_review, CFG, "check diff", "ctx", ""))
            self.assertEqual(mock.call_args[0][1], CFG["reviewModel"])
        for role, expected in (
            ("planner", CFG["planModel"]),
            ("frontend", CFG["frontendModel"]),
            ("coder", CFG["codeModel"]),
            ("reviewer", CFG["reviewModel"]),
        ):
            with self.subTest(role=role), patch.object(ccg, "call_model", return_value={"ok": True, "model": "fixture", "text": "ok"}) as mock:
                self.assertTrue(self.quiet(ccg.run_consult, CFG, "q", "", role))
                self.assertEqual(mock.call_args[0][1], expected)

    def test_cli_incomplete_context_never_calls_transport(self):
        self.config()
        with patch.object(ccg.sys, "argv", ["ccg.py", "review", "-f", str(self.root / "missing")]), patch.object(ccg, "call_model") as remote:
            with self.assertRaises(SystemExit) as result:
                self.quiet(ccg.main)
            self.assertEqual(result.exception.code, 1)
            remote.assert_not_called()


if __name__ == "__main__":
    unittest.main()
