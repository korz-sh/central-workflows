#!/usr/bin/env python3
"""scripts/migrate/lint.py (db-migrations-discipline 2.1, design 5): the PR check for migrations/*.sql.

Usage: lint.py --base <ref> [--dir migrations]   (run at the repo root; compares <base>...HEAD)
Exit: 0 clean; 1 findings, one per line as `file:line: rule: message`; 2 usage or git error.

Only top-level files of the dir count (rollback/ and foreign/ are not run by the runner). Existing files at <base>
are immutable; added files must be named, ordered after every base id, and pass the content rules below.

A regex lint, not a SQL parser. Comments, string and quoted-identifier literals and dollar-quoted bodies are blanked
before any keyword is looked for, so text inside them never counts. Known limit, accepted: DDL assembled inside an
EXECUTE format(...) string is not seen. ponytail: regexes, not libpg_query; switch to pg_query bindings if a false
negative ever ships.
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys

RULE_DOC = "see korz-root .claude/rules/db-migrations.md"
NAME_RE = re.compile(r"[0-9]{14}_[A-Za-z0-9_]+\.sql")
DOLLAR_TAG = re.compile(r"\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$")
TX_WORDS = {"BEGIN", "START", "COMMIT", "END", "ROLLBACK", "SAVEPOINT", "RELEASE"}
NO_TX_MARKER = "-- migrate:no-transaction"
DESTRUCTIVE = [
    (re.compile(r"\bDROP\s+TABLE\b", re.I), "DROP TABLE"),
    (re.compile(r"\bDROP\s+COLUMN\b", re.I), "DROP COLUMN"),
    (re.compile(r"\bRENAME\b", re.I), "RENAME"),
    (re.compile(r"\bALTER\s+COLUMN\s+\w+\s+(?:SET\s+DATA\s+)?TYPE\b", re.I), "ALTER COLUMN ... TYPE"),
    (re.compile(r"\bSET\s+NOT\s+NULL\b", re.I), "SET NOT NULL"),
    # Name optional, quoted or not (mask() keeps a quoted name as "___"). Unnamed `ADD FOREIGN KEY` is the same validating add.
    (re.compile(r'\bADD\s+(?:CONSTRAINT\s+(?:\w+|"[^"\n]*")\s+)?(?:FOREIGN\s+KEY|CHECK)\b', re.I),
     "ADD CONSTRAINT ... FOREIGN KEY|CHECK"),
]
NOT_VALID = re.compile(r"\bNOT\s+VALID\b", re.I)


def mask(text: str) -> tuple[str, list[bool]]:
    """Return (code, in_body). code is `text` with comments, literals and dollar bodies replaced by spaces
    (newlines kept, same length, so positions map back); in_body[i] is True inside a dollar-quoted body."""
    n = len(text)
    out = list(text)
    in_body = [False] * n

    def blank(a: int, b: int, body: bool = False) -> None:
        for k in range(a, min(b, n)):
            if out[k] != "\n":
                out[k] = " "
            if body:
                in_body[k] = True

    i = 0
    while i < n:
        c = text[i]
        if text.startswith("--", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            blank(i, j)
            i = j
            continue
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            blank(i, j)
            i = j
            continue
        if c in ("'", '"'):
            j = i + 1
            while j < n:
                if text[j] == c:
                    if j + 1 < n and text[j + 1] == c:
                        j += 2
                        continue
                    j += 1
                    break
                j += 1
            blank(i, j)
            if c == '"':
                # A quoted identifier is a name, not a literal: keep the quotes and a filler so
                # `ADD CONSTRAINT "FK_x" FOREIGN KEY` still parses. The filler cannot spell a keyword.
                out[i] = '"'
                if j - 1 > i and text[j - 1] == '"':
                    out[j - 1] = '"'
                for k in range(i + 1, j - 1):
                    if out[k] != "\n":
                        out[k] = "_"
            i = j
            continue
        if c == "$" and (i == 0 or not (text[i - 1].isalnum() or text[i - 1] == "_")):
            m = DOLLAR_TAG.match(text, i)
            if m:
                tag = m.group(0)
                end = text.find(tag, m.end())
                j = n if end < 0 else end + len(tag)
                blank(i, j, body=True)
                i = j
                continue
        i += 1
    return "".join(out), in_body


def statements(code: str):
    """(start, text) for each ;-terminated statement of the code view, blank ones skipped."""
    start = 0
    for m in re.finditer(";", code):
        seg = code[start:m.start()]
        if seg.strip():
            yield start, seg
        start = m.end()
    tail = code[start:]
    if tail.strip():
        yield start, tail


def line_of(text: str, pos: int) -> int:
    return text.count("\n", 0, pos) + 1


def contract_id(text: str) -> str | None:
    """The `-- migrate:contract <id>` header: in the leading comment block only."""
    for line in text.splitlines():
        if not line.startswith("--"):
            break
        m = re.fullmatch(r"-- migrate:contract ([0-9A-Za-z_]+)\s*", line)
        if m:
            return m.group(1)
    return None


def check_added(rel: str, text: str, base_names: set[str]) -> list[str]:
    findings: list[str] = []
    name = rel.rsplit("/", 1)[-1]
    code, in_body = mask(text)

    # psql meta-command: a line whose first non-blank character is a backslash, outside a dollar body.
    pos = 0
    for lineno, line in enumerate(text.split("\n"), 1):
        stripped = line.lstrip()
        if stripped.startswith("\\"):
            at = pos + (len(line) - len(stripped))
            if code[at] == "\\" and not in_body[at]:
                findings.append(f"{rel}:{lineno}: meta-command: a psql meta-command runs in the build "
                                f"(a shell escape with \\!); remove the line")
        pos += len(line) + 1

    for start, seg in statements(code):
        words = re.match(r"\s*([A-Za-z]+)", seg)
        if words and words.group(1).upper() in TX_WORDS:
            at = start + words.start(1)
            findings.append(f"{rel}:{line_of(text, at)}: transaction-control: {words.group(1).upper()} is not "
                            f"allowed: the runner wraps each file in its own transaction")

    if re.search(r"\bCONCURRENTLY\b", code, re.I):
        if text.split("\n", 1)[0].rstrip() != NO_TX_MARKER:
            findings.append(f"{rel}:1: concurrently: CONCURRENTLY needs `{NO_TX_MARKER}` as line 1")
        stmts = list(statements(code))
        if len(stmts) != 1:
            findings.append(f"{rel}:1: concurrently: a CONCURRENTLY file must contain exactly one statement "
                            f"(found {len(stmts)})")
        elif not re.search(r"\bIF\s+(?:NOT\s+)?EXISTS\b", stmts[0][1], re.I):
            findings.append(f"{rel}:{line_of(text, stmts[0][0])}: concurrently: the CONCURRENTLY statement needs "
                            f"IF NOT EXISTS (create) or IF EXISTS (drop)")

    contract = contract_id(text)
    for start, seg in statements(code):
        labels = []
        for rx, label in DESTRUCTIVE:
            if rx.search(seg):
                if label.startswith("ADD ") and NOT_VALID.search(seg):
                    continue
                labels.append(label)
        if not labels:
            continue
        at = line_of(text, start)
        if contract is None:
            findings.append(f"{rel}:{at}: destructive: {', '.join(labels)} needs a header `-- migrate:contract <id>` "
                            f"naming a migration merged at the base commit; {RULE_DOC}")
        elif f"{contract}.sql" not in base_names:
            findings.append(f"{rel}:{at}: contract: -- migrate:contract {contract} must name a migration that exists "
                            f"at the base commit (the expand step shipped in an earlier deploy); {RULE_DOC}")
    return findings


def git(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", *args], capture_output=True, text=True, check=False)


def die(msg: str) -> None:
    print(f"lint: {msg}", file=sys.stderr)
    sys.exit(2)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    ap.add_argument("--base", required=True, help="the PR's base commit or ref")
    ap.add_argument("--dir", default="migrations")
    args = ap.parse_args()
    d = args.dir.rstrip("/")

    listed = git("ls-tree", "--name-only", args.base, d + "/")
    if listed.returncode != 0:
        die(f"git ls-tree {args.base} failed: {listed.stderr.strip()}")
    base_names = {p.rsplit("/", 1)[-1] for p in listed.stdout.split()
                  if p.startswith(d + "/") and "/" not in p[len(d) + 1:] and p.endswith(".sql")}

    diff = git("diff", "--no-renames", "--name-status", f"{args.base}...HEAD", "--", d)
    if diff.returncode != 0:
        die(f"git diff {args.base}...HEAD failed: {diff.stderr.strip()}")

    findings: list[str] = []
    for line in diff.stdout.splitlines():
        status, _, path = line.partition("\t")
        if not path.startswith(d + "/") or "/" in path[len(d) + 1:] or not path.endswith(".sql"):
            continue
        name = path.rsplit("/", 1)[-1]
        if status != "A" or name in base_names:
            findings.append(f"{path}:1: immutable: existing migrations are immutable: add a new file "
                            f"(this PR {'modifies' if status == 'M' else 'changes'} {name})")
            continue
        if not NAME_RE.fullmatch(name):
            findings.append(f"{path}:1: name: file name does not match ^[0-9]{{14}}_[A-Za-z0-9_]+\\.sql$")
        last = max(base_names) if base_names else ""
        if last and name < last:
            findings.append(f"{path}:1: order: {name} is out of order: it sorts before {last}, the last id at base")
        shown = git("show", f"HEAD:{path}")
        if shown.returncode != 0:
            die(f"git show HEAD:{path} failed: {shown.stderr.strip()}")
        findings.extend(check_added(path, shown.stdout, base_names))

    for f in findings:
        print(f)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
