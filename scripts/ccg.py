#!/usr/bin/env python3
"""
CCG (Claude-Codex-Gemini) - Zero-dependency cross-platform multi-model orchestrator.
Calls Magpie Gateway (/v1/chat/completions) for debate, consult, and review modes.
"""

import argparse
import concurrent.futures
import json
import os
import re
import stat
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        try:
            _stream.reconfigure(encoding="utf-8", errors="replace")
        except Exception:
            pass

RETRYABLE_HTTP_CODES = {408, 429, 500, 502, 503, 504}
SENSITIVE_PATH_PARTS = {".env", ".ssh", ".git", ".aws", ".gnupg", ".ccg.json", ".magpie-council.json", "credentials", "credential", "secrets", "secret", "id_rsa", "id_ed25519"}
SENSITIVE_TEXT_PATTERNS = [
    ("private key", re.compile(r"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----", re.I)),
    ("bearer token", re.compile(r"\bBearer\s+[A-Za-z0-9._~+/=-]{16,}", re.I)),
    ("credential assignment", re.compile(r"\b(?:api[_-]?key|access[_-]?token|client[_-]?secret|password)['\"]?\s*[:=]\s*['\"]?[^\s'\"]{8,}", re.I)),
]


def check_outbound_text(text, source="request"):
    for label, pattern in SENSITIVE_TEXT_PATTERNS:
        if pattern.search(text):
            raise RuntimeError(f"Refusing to send {source}: possible {label} detected; remove or redact it first.")


def check_sensitive_path(path):
    fp = Path(path).absolute()
    if any(p.is_symlink() for p in (fp, *fp.parents)):
        raise RuntimeError(f"Refusing symlink context: {path}; select an explicit regular file.")
    parts = {part.lower() for part in fp.parts}
    has_env_file = any(part == ".env" or part.startswith(".env.") for part in parts)
    if has_env_file or parts & SENSITIVE_PATH_PARTS or Path(path).suffix.lower() in {".pem", ".key", ".p12", ".pfx"}:
        raise RuntimeError(f"Refusing to send sensitive-path file: {path}")


def load_config(args):
    cfg = {
        "baseUrl": "http://10.89.10.199:3425/v1",
        "apiKey": "",
        "planModel": "group/planner",
        "frontendModel": "group/gemini",
        "codeModel": "group/coder",
        "reviewModel": "group/reviewer",
        "timeoutSec": 120,
    }
    cfg_path = Path.home() / ".ccg.json"
    if not cfg_path.exists():
        cfg_path = Path.home() / ".magpie-council.json"
    if cfg_path.exists():
        if os.name != "nt":
            mode = stat.S_IMODE(cfg_path.stat().st_mode)
            if mode & 0o077:
                raise RuntimeError(
                    f"Refusing to read {cfg_path}: permissions are {oct(mode)}; run chmod 600 {cfg_path}."
                )
        try:
            with cfg_path.open("r", encoding="utf-8") as f:
                data = json.load(f)
            for k in cfg:
                if k in data and data[k] not in (None, ""):
                    cfg[k] = data[k]
        except Exception as e:
            raise RuntimeError(f"Failed to parse {cfg_path}; fix the config before sending.") from e

    if os.environ.get("MAGPIE_BASE_URL"):
        cfg["baseUrl"] = os.environ["MAGPIE_BASE_URL"]
    if os.environ.get("MAGPIE_API_KEY"):
        cfg["apiKey"] = os.environ["MAGPIE_API_KEY"]
    if getattr(args, "base_url", None):
        cfg["baseUrl"] = args.base_url
    if getattr(args, "api_key", None):
        cfg["apiKey"] = args.api_key

    if not cfg["apiKey"]:
        raise RuntimeError(
            "Missing Magpie API key. Set MAGPIE_API_KEY or create ~/.ccg.json."
        )
    cfg["baseUrl"] = cfg["baseUrl"].rstrip("/")
    endpoint = urllib.parse.urlsplit(cfg["baseUrl"])
    if endpoint.scheme not in {"https", "http"} or not endpoint.hostname or endpoint.username or endpoint.password or endpoint.query or endpoint.fragment:
        raise RuntimeError("Gateway URL must be HTTP(S) with a host and without credentials, query, or fragment.")
    if endpoint.scheme == "http":
        allow_http = getattr(args, "allow_insecure_http", False) or os.environ.get("CCG_ALLOW_INSECURE_HTTP") == "1"
        if not allow_http:
            raise RuntimeError(
                "Refusing plaintext HTTP (API key would be exposed in transit). Use HTTPS, or explicitly opt in for a trusted network with --allow-insecure-http / CCG_ALLOW_INSECURE_HTTP=1."
            )
        print("[WARN] Insecure HTTP explicitly enabled; API key and prompts are not encrypted in transit.", file=sys.stderr)
    return cfg


def normalize_paths(raw_paths):
    expanded = []
    for item in raw_paths or []:
        if not item:
            continue
        p = Path(item)
        if not p.exists() and "," in item:
            for part in item.split(","):
                part = part.strip()
                if part:
                    expanded.append(part)
        else:
            expanded.append(item)
    return expanded


def read_bounded_file(fp, limit):
    with fp.open("rb") as bf:
        sample = bf.read(min(4096, limit + 1))
        if b"\x00" in sample:
            return None, True
    with fp.open("r", encoding="utf-8", errors="strict") as tf:
        text = tf.read(limit + 1)
    return (None, True) if "\x00" in text else (text, False)


def read_context_files(paths, max_chars=24000):
    norm = normalize_paths(paths)
    if not norm:
        return ""
    chunks = []
    used = 0
    for p in norm:
        fp = Path(p)
        check_sensitive_path(fp)
        if not fp.is_file():
            raise RuntimeError(f"[INCOMPLETE] Context is missing or not a file: {p}")
        prefix, suffix = f"### File: {p}\n```\n", "\n```"
        overhead = len(prefix) + len(suffix) + (2 if chunks else 0)
        remaining = max_chars - used - overhead
        if remaining < 0:
            raise RuntimeError(f"[INCOMPLETE] Context budget exceeded at {p}; split the scope.")
        text, is_bin = read_bounded_file(fp, remaining)
        if is_bin:
            raise RuntimeError(f"[INCOMPLETE] Binary context cannot be reviewed: {p}")
        if len(text) > remaining:
            raise RuntimeError(f"[INCOMPLETE] Context would be truncated: {p}; split the scope.")
        check_outbound_text(text, f"context file {p}")
        used += overhead + len(text)
        chunks.append(prefix + text + suffix)
    return "\n\n".join(chunks)


def get_git_diff(repo_path, max_chars=30000):
    def git(*args):
        result = subprocess.run(
            ["git", "-C", repo_path, *args], capture_output=True,
            text=True, encoding="utf-8", errors="strict", timeout=10,
        )
        if result.returncode:
            raise RuntimeError(f"[INCOMPLETE] git {' '.join(args)} failed in {repo_path} (exit {result.returncode}).")
        return result.stdout

    repo_path = git("rev-parse", "--show-toplevel").rstrip("\r\n")
    diff_options = ("--no-ext-diff", "--no-textconv", "--ignore-submodules=none", "--no-relative", "--no-color", "--no-renames", "--submodule=short")

    def collection_state():
        # Guard independent Git scopes with matching before/after metadata. This
        # detects observed changes during collection; it is not an atomic repo snapshot.
        return (
            git("status", "--porcelain=v2", "--untracked-files=all", "-z"),
            git("diff", "--cached", "--patch", *diff_options),
            git("diff", "--patch", *diff_options),
        )

    state_before = collection_state()
    # Capture metadata and its patch in one Git invocation per scope. Never
    # collect a later patch from mutable state after checking earlier raw output.
    patches = []
    for scope in (["--cached"], []):
        snapshot = git("diff", *scope, "--raw", "-z", "--patch", *diff_options)
        if not snapshot:
            continue
        raw, separator, patch_text = snapshot.partition("\x00\x00")
        records = raw.split("\x00")
        if not separator or len(records) % 2 or not patch_text.startswith("diff --git ") or "\x00" in patch_text:
            raise RuntimeError("[INCOMPLETE] Invalid raw/patch Git snapshot; cannot check changed paths.")
        for i in range(0, len(records), 2):
            header = re.fullmatch(r":([0-7]{6}) ([0-7]{6}) [0-9a-f]+ [0-9a-f]+ [ADMTUXB][0-9]*", records[i])
            if not header or not records[i + 1]:
                raise RuntimeError("[INCOMPLETE] Invalid raw Git record; cannot check changed paths.")
            if "160000" in header.groups():
                raise RuntimeError("[INCOMPLETE] Submodule changes require separate review.")
            check_sensitive_path(Path(repo_path) / records[i + 1])
        patches.append(patch_text.strip())
    untracked_files = list(filter(None, git("ls-files", "--others", "--exclude-standard", "-z").split("\x00")))

    sections = []
    used = 0
    untracked_snapshots = []
    tracked_diff = "\n".join(patches)
    check_outbound_text(tracked_diff, "git diff")
    if re.search(r"(?m)^(?:Binary files |GIT binary patch|[ +-]Subproject commit )", tracked_diff):
        raise RuntimeError("[INCOMPLETE] Binary or submodule changes require separate review.")
    if tracked_diff:
        section = f"### Tracked Git Diff\n```diff\n{tracked_diff}\n```"
        if len(section) > max_chars:
            raise RuntimeError("[INCOMPLETE] Git diff would be truncated; split the scope.")
        sections.append(section)
        used += len(section)

    for rel in untracked_files:
        fp = Path(repo_path) / rel
        check_sensitive_path(fp)
        if not fp.is_file():
            raise RuntimeError(f"[INCOMPLETE] Untracked file is unavailable: {rel}")
        prefix, suffix = f"### Untracked New File: {rel}\n```\n", "\n```"
        overhead = len(prefix) + len(suffix) + (2 if sections else 0)
        rem = max_chars - used - overhead
        if rem < 0:
            raise RuntimeError(f"[INCOMPLETE] Diff budget exceeded at {rel}; split the scope.")
        text, is_bin = read_bounded_file(fp, rem)
        if is_bin:
            raise RuntimeError(f"[INCOMPLETE] Binary untracked file cannot be reviewed: {rel}")
        if len(text) > rem:
            raise RuntimeError(f"[INCOMPLETE] Untracked file would be truncated: {rel}; split the scope.")
        check_outbound_text(text, f"untracked file {rel}")
        used += overhead + len(text)
        sections.append(prefix + text + suffix)
        untracked_snapshots.append((rel, text))

    # Re-read untracked contents and the Git inventory after all scopes have
    # been collected. Refuse if changes are observed between independent reads.
    for rel, original_text in untracked_snapshots:
        fp = Path(repo_path) / rel
        check_sensitive_path(fp)
        if not fp.is_file():
            raise RuntimeError("[INCOMPLETE] Repository changed during input collection; retry with a stable worktree.")
        current_text, is_bin = read_bounded_file(fp, len(original_text))
        if is_bin or current_text != original_text:
            raise RuntimeError("[INCOMPLETE] Repository changed during input collection; retry with a stable worktree.")

    if collection_state() != state_before:
        raise RuntimeError("[INCOMPLETE] Repository changed during input collection; retry with a stable worktree.")

    if not sections:
        git("status", "--short")  # Status failures must not look like a clean review.
        raise RuntimeError("[INCOMPLETE] No changes to review; select explicit context files if needed.")
    return "\n\n".join(sections)


def extract_served_model(resp_headers, body, requested_model):
    served = body.get("model") or "unreported"
    metadata = [f"{key}={resp_headers[key]}" for key in
                ("x-magpie-model", "x-upstream-model", "x-magpie-provider", "openai-model")
                if resp_headers.get(key)]
    return f"requested={requested_model}; reported={served}; metadata={', '.join(metadata) or 'none'}; identity unverified"


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise RuntimeError("Gateway redirect refused; verify the configured endpoint.")


def call_model(cfg, model, system_prompt, user_prompt, max_tokens=8192, max_retries=2):
    check_outbound_text(system_prompt, "system prompt")
    check_outbound_text(user_prompt, "prompt/context")
    url = f"{cfg['baseUrl']}/chat/completions"
    payload = json.dumps({
        "model": model,
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": user_prompt},
        ],
        "max_tokens": max_tokens,
    }).encode("utf-8")

    last_err = ""
    for attempt in range(max_retries + 1):
        req = urllib.request.Request(
            url,
            data=payload,
            headers={
                "Authorization": f"Bearer {cfg['apiKey']}",
                "Content-Type": "application/json; charset=utf-8",
            },
            method="POST",
        )
        try:
            with urllib.request.build_opener(NoRedirect()).open(req, timeout=int(cfg["timeoutSec"])) as resp:
                raw_bytes = resp.read()
                body = json.loads(raw_bytes.decode("utf-8", errors="strict"))
                hdrs = {k.lower(): v for k, v in resp.headers.items()}
            choice = (body.get("choices") or [{}])[0]
            msg = choice.get("message") or {}
            content = msg.get("content")
            served = extract_served_model(hdrs, body, model)
            if not isinstance(content, str) or not content.strip():
                return {"ok": False, "model": served, "text": "[INCOMPLETE] Empty or invalid final response (reasoning alone is not an answer)."}
            content = content.strip()
            if choice.get("finish_reason") != "stop":
                return {"ok": False, "model": served, "text": content + "\n\n[INCOMPLETE] Output truncated or finish_reason is not stop."}
            return {"ok": True, "model": served, "text": content}
        except urllib.error.HTTPError as e:
            last_err = f"HTTP {e.code} (response body omitted to avoid exposing echoed input)"
            if e.code in RETRYABLE_HTTP_CODES and attempt < max_retries:
                time.sleep(1.5 * (attempt + 1))
                continue
            return {"ok": False, "model": model, "text": last_err}
        except Exception as e:
            last_err = f"Error: {e}"
            if attempt < max_retries:
                time.sleep(1.5 * (attempt + 1))
                continue
            return {"ok": False, "model": model, "text": last_err}
    return {"ok": False, "model": model, "text": last_err}


def run_debate(cfg, prompt, context, rounds):
    arch_sys = (
        "You are the Adversarial Architect (Pre-Mortem Reviewer) in the CCG council. "
        "Assume the naive solution will fail in production: uncover hidden assumptions, concurrency/state traps, "
        "security boundaries, and edge cases, then propose a resilient architecture & verification plan. Respond in Chinese."
    )
    eng_sys = (
        "You are the Pragmatic Staff Engineer in the CCG council. "
        "Optimize for simplicity, minimal code churn, zero unnecessary abstractions, and concrete step-by-step execution "
        "with exact file boundaries and failure handling. Respond in Chinese."
    )
    user_msg = f"## Task\n{prompt}"
    if context:
        user_msg += f"\n\n## Context\n{context}"

    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        f_arch = pool.submit(call_model, cfg, cfg["planModel"], arch_sys, user_msg)
        f_eng = pool.submit(call_model, cfg, cfg["codeModel"], eng_sys, user_msg)
        arch_r1 = f_arch.result()
        eng_r1 = f_eng.result()

    print("=== [Round 1] Architect (Pre-Mortem & Architecture) ===")
    print(f"(model: {arch_r1['model']})\n{arch_r1['text']}\n")
    print("=== [Round 1] Engineer (Pragmatic Minimal Implementation) ===")
    print(f"(model: {eng_r1['model']})\n{eng_r1['text']}\n")

    if not arch_r1["ok"] and not eng_r1["ok"]:
        print("[WARN / DEGRADED] Both Round 1 requests failed or were incomplete; no debate completed.")
        return False

    if not (arch_r1["ok"] and eng_r1["ok"]):
        failed_side = "Architect" if not arch_r1["ok"] else "Engineer"
        print(
            f"[WARN / DEGRADED] {failed_side} failed or was incomplete; Round 2 cross-critique skipped (single-response degraded mode)!\n"
        )
        return False

    if rounds >= 2:
        critique_sys = (
            "You are reviewing a peer model's engineering proposal. Point out concrete flaws, "
            "missing edge cases, unnecessary complexity, or security risks, then state the optimal merged steps. "
            "Be concise and respond in Chinese."
        )
        arch_r2_prompt = (
            f"Original Task:\n{prompt}\n\nYour Proposal:\n{arch_r1['text']}\n\n"
            f"Peer Engineer Proposal:\n{eng_r1['text']}\n\nCritique the peer proposal and merge into the best final plan."
        )
        eng_r2_prompt = (
            f"Original Task:\n{prompt}\n\nYour Proposal:\n{eng_r1['text']}\n\n"
            f"Peer Architect Proposal:\n{arch_r1['text']}\n\nCritique the peer proposal and flag any over-engineering or feasibility issues."
        )
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            f_a2 = pool.submit(call_model, cfg, cfg["planModel"], critique_sys, arch_r2_prompt)
            f_e2 = pool.submit(call_model, cfg, cfg["codeModel"], critique_sys, eng_r2_prompt)
            arch_r2 = f_a2.result()
            eng_r2 = f_e2.result()

        print("=== [Round 2] Architect Cross-Critique & Merged Plan ===")
        print(f"(model: {arch_r2['model']})\n{arch_r2['text']}\n")
        print("=== [Round 2] Engineer Cross-Critique ===")
        print(f"(model: {eng_r2['model']})\n{eng_r2['text']}\n")
        if not (arch_r2["ok"] and eng_r2["ok"]):
            print("[WARN / DEGRADED] Round 2 failed or was incomplete; cross-critique did not complete.")
            return False
    return True


def run_review(cfg, prompt, context, repo_path):
    diff_text = get_git_diff(repo_path) if repo_path else ""
    rev_sys = (
        "You are a strict Senior Code Reviewer. Audit the changes (both tracked diffs and newly created files) "
        "for bugs, security issues, missing edge cases, encoding/concurrency traps, and regressions. "
        "Categorize every finding strictly as [Blocker], [Concern], or [Nit] with exact file/line references. "
        "If any material or evidence is missing, state [INCOMPLETE] and explain the missing scope. "
        "Only when complete with no Blocker or Concern, conclude with LGTM on its own line. Respond in Chinese."
    )
    parts = []
    if prompt:
        parts.append(f"## Review Goal\n{prompt}")
    if diff_text:
        parts.append(f"## Repository Changes\n{diff_text}")
    if context:
        parts.append(f"## Files Context\n{context}")
    if not parts:
        raise RuntimeError("Review requires --repo, --context-file, or --prompt.")

    res = call_model(cfg, cfg["reviewModel"], rev_sys, "\n\n".join(parts))
    print("=== Senior Diff Review ===")
    print(f"(model: {res['model']})\n{res['text']}\n")
    if not res["ok"]:
        return False
    if re.search(r"\[Blocker\]", res["text"], re.I):
        print("[REVIEW BLOCKED] Blocker finding detected; review is not passing.", file=sys.stderr)
        return False
    if re.search(r"\[Concern\]", res["text"], re.I):
        print("[REVIEW PENDING] Concern requires a fix or explicit disclosure and disposition; not an automatic pass.", file=sys.stderr)
        return False
    if re.search(r"\[INCOMPLETE\]", res["text"], re.I) or not re.search(r"(?im)^\s*(?:\*\*)?LGTM(?:\*\*)?[.!。！]?\s*$", res["text"]):
        print("[REVIEW INCOMPLETE] No explicit complete review conclusion; not passing.", file=sys.stderr)
        return False
    print("[REVIEW RESULT] Explicit LGTM for supplied scope only; tests, findings triage, and identity checks remain required.")
    return True


def resolve_role_model(cfg, role):
    mapping = {
        "planner": cfg["planModel"],
        "frontend": cfg["frontendModel"],
        "coder": cfg["codeModel"],
        "reviewer": cfg["reviewModel"],
    }
    return mapping.get(role or "planner", cfg["planModel"])


def run_frontend(cfg, prompt, context):
    fe_sys = (
        "You are the Frontend Specialist (Gemini) in the CCG team. "
        "Design clean, accessible, responsive UI components and client-side state/interactions "
        "matching the project's existing stack and conventions. Respond in Chinese."
    )
    user_msg = prompt + (f"\n\n## Context\n{context}" if context else "")
    res = call_model(cfg, cfg["frontendModel"], fe_sys, user_msg)
    print("=== Frontend Specialist (Gemini) ===")
    print(f"(model: {res['model']})\n{res['text']}\n")
    return res["ok"]


def run_consult(cfg, prompt, context, role="planner"):
    con_sys = (
        "You are a Senior Technical Advisor. Give a direct, grounded, pragmatic recommendation "
        "and point out pitfalls to avoid. Respond in Chinese."
    )
    user_msg = prompt + (f"\n\n## Context\n{context}" if context else "")
    res = call_model(cfg, resolve_role_model(cfg, role), con_sys, user_msg)
    print(f"=== Technical Advisor ({role}) ===")
    print(f"(model: {res['model']})\n{res['text']}\n")
    return res["ok"]


def main():
    parser = argparse.ArgumentParser(description="CCG (Claude-Codex-Gemini) multi-model orchestrator")
    parser.add_argument("mode", choices=["debate", "frontend", "review", "consult"])
    parser.add_argument("--prompt", "-p", default="", help="Task description or question")
    parser.add_argument("--context-file", "-f", nargs="*", default=[], help="Optional context files")
    parser.add_argument("--repo", "-r", default="", help="Git repository path for review mode")
    parser.add_argument("--role", choices=["planner", "frontend", "coder", "reviewer"], default="planner", help="Role group for consult mode")
    parser.add_argument("--rounds", type=int, default=2, choices=[1, 2], help="Debate rounds (1 or 2)")
    parser.add_argument("--base-url", default="", help="Override Magpie base URL")
    parser.add_argument("--api-key", default="", help="Override Magpie API key (prefer ~/.ccg.json)")
    parser.add_argument("--allow-insecure-http", action="store_true", help="Explicitly permit plaintext HTTP; only for trusted networks")
    args = parser.parse_args()

    try:
        context = read_context_files(args.context_file)
        cfg = load_config(args)

        if args.mode == "debate":
            if not args.prompt:
                raise RuntimeError("--prompt is required for debate mode.")
            ok = run_debate(cfg, args.prompt, context, args.rounds)
        elif args.mode == "frontend":
            if not args.prompt:
                raise RuntimeError("--prompt is required for frontend mode.")
            ok = run_frontend(cfg, args.prompt, context)
        elif args.mode == "review":
            ok = run_review(cfg, args.prompt, context, args.repo)
        else:
            if not args.prompt:
                raise RuntimeError("--prompt is required for consult mode.")
            ok = run_consult(cfg, args.prompt, context, args.role)

        if not ok:
            sys.exit(1)
    except Exception as e:
        print(f"[ERROR] {e}", file=sys.stderr)
        sys.exit(1)


if __name__ == "__main__":
    main()
