"""Validation inputs from Git trees; no CI history is trusted here."""

import hashlib
import html
import json
import os
from pathlib import Path, PurePosixPath
import posixpath
import re
import struct
import subprocess
from urllib.parse import unquote, urlsplit
import zlib


SCHEMA = 1
SWIFT_LANES = {
    "core": "DoorayBoardCoreTests",
    "adapters": "DoorayBoardAdaptersTests",
    "ui": "DoorayBoardUITests",
}
CORE = "DoorayBoardCore"
ADAPTERS = "DoorayBoardAdapters"
UI = "DoorayBoardUI"
APP = "DoorayBoard"
SCREENSHOTS = "DoorayBoardScreenshots"
GRAPH = {
    CORE: ("regular", ()),
    ADAPTERS: ("regular", (CORE,)),
    UI: ("regular", (CORE,)),
    APP: ("executable", (CORE, ADAPTERS, UI)),
    SCREENSHOTS: ("executable", (CORE, UI)),
    SWIFT_LANES["core"]: ("test", (CORE,)),
    SWIFT_LANES["adapters"]: ("test", (ADAPTERS, CORE, SCREENSHOTS, APP)),
    SWIFT_LANES["ui"]: ("test", (UI, CORE, ADAPTERS, APP)),
}


def _closure(target):
    seen = set()
    pending = [target]
    while pending:
        node = pending.pop()
        if node not in seen:
            seen.add(node)
            pending.extend(GRAPH[node][1])
    return seen


SWIFT_INPUTS = {lane: _closure(target) for lane, target in SWIFT_LANES.items()}
SOURCE_DIRS = {f"Sources/{name}" for name, (kind, _) in GRAPH.items() if kind != "test"}
TARGET_DIRS = SOURCE_DIRS | {f"Tests/{name}" for name in SWIFT_LANES.values()}
DOMAIN = f"Sources/{CORE}/DomainModels.swift"
LAUNCH_FILES = {"install-launchagent.sh", "uninstall.sh", "launchagent-common.sh"}
BUILD_FILES = {"build.sh", "setup-signing-cert.sh", "signing-identity.sh"}
VERSION_DOCS = {"README.md", "AGENTS.md", "docs/PARITY_MATRIX.md", "docs/USAGE.md"}
PACKAGE_FILES = BUILD_FILES | LAUNCH_FILES | {"bump-version.sh", "package-dmg.sh"}
COMMON_FILES = {
    "Package.swift", "test.sh", "test-checks.sh", "test-lifecycle.sh",
    "lifecycle-paths.sh", "check-docs.sh", "test-docs.sh",
}
COMMON_DIRS = (".github/workflows/", ".githooks/", "ci/")
UNIT_FILES = {
    "launch": LAUNCH_FILES,
    "bundle": BUILD_FILES | LAUNCH_FILES | {
        "test-lifecycle-build.sh", DOMAIN, f"Sources/{ADAPTERS}/UpdateBundleSwap.swift",
        "Tests/Fixtures/UpdateBundleSwapFixture.swift",
    },
    "scanner": {".githooks/commit-msg"},
    "cli": {
        "Tests/test-cli-diagnostics.sh", f"Sources/{APP}/DoorayBoardMain.swift",
        f"Sources/{APP}/CLIOptions.swift", f"Sources/{ADAPTERS}/ConsoleLogger.swift",
        f"Sources/{ADAPTERS}/SystemClock.swift", f"Sources/{ADAPTERS}/OperationMemoryMeter.swift",
    },
    "version": VERSION_DOCS | {"bump-version.sh", "build.sh", DOMAIN},
    "dmg": {"package-dmg.sh", "signing-identity.sh", "install-launchagent.sh", "launchagent-common.sh", DOMAIN},
    "sign": {"Tests/test-signing-setup-race.sh", "setup-signing-cert.sh", "signing-identity.sh"},
    "publish": {"package-dmg.sh", "bump-version.sh"},
    "updater": {
        "Tests/Fixtures/test-updater-bundle-version.sh", f"Sources/{ADAPTERS}/GitHubReleaseUpdater.swift",
        f"Sources/{ADAPTERS}/UpdateBundleSwap.swift", f"Sources/{CORE}/AppUpdatePolicy.swift",
        f"Sources/{CORE}/LoginItemPolicy.swift",
    },
    "voiceover": {
        "Tests/test-voiceover-focus.sh", f"Sources/{APP}/AppDelegate+Actions.swift",
        f"Sources/{APP}/BannerVoiceOverNavigation.swift",
    },
}
UNITS = (*SWIFT_LANES, *UNIT_FILES)
REQUIRED = COMMON_FILES | PACKAGE_FILES | set().union(*UNIT_FILES.values()) | {
    ".github/workflows/ci.yml", ".github/workflows/validation.yml", ".github/workflows/release.yml",
    "Tests/Fixtures/PNGPublicationFixture.swift", "Tests/Fixtures/ScreenLock.swift",
    "Tests/Fixtures/UpdateRelaunch.swift", "Tests/Fixtures/AccessibilityStatusIcon.swift",
}
REGULAR_MODES = {b"100644", b"100755"}
OID = re.compile(rb"(?:[0-9a-f]{40}|[0-9a-f]{64})\Z")


class PolicyError(RuntimeError):
    """A required input could not be validated."""


def _command(*args, env=None):
    result = subprocess.run(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    if result.returncode:
        # Do not echo Git's diagnostics, which can contain filenames or ref values.
        raise PolicyError(f"Cannot execute {args[0]} {args[1]} (exit {result.returncode})")
    return result.stdout


def _commit(ref):
    if not isinstance(ref, str) or not ref or "\0" in ref:
        raise PolicyError("Invalid Git commit reference")
    oid = _command("git", "rev-parse", "--verify", "--end-of-options", f"{ref}^{{commit}}").strip()
    if not OID.fullmatch(oid):
        raise PolicyError("Invalid Git commit object ID")
    return oid.decode("ascii")


def _tree(sha):
    entries = {}
    for entry in _command("git", "ls-tree", "-rz", "--full-tree", sha).split(b"\0")[:-1]:
        header, path = entry.split(b"\t", 1)
        mode, kind, oid = header.split(b" ")
        entries[path] = (mode, kind, oid)
    return entries


def _rules(path):
    """Return (units, package, common, docs, known) for a regular path."""
    if path in COMMON_FILES or path.startswith(COMMON_DIRS):
        return set(UNITS), True, True, False, True
    parent, _, name = path.rpartition("/")
    units = {unit for unit, files in UNIT_FILES.items() if path in files}
    if path in {"install-launchagent.sh", "launchagent-common.sh"}:
        units.add("adapters")
    package = path in PACKAGE_FILES
    if name.endswith(".swift"):
        folder = "/".join(path.split("/", 2)[:2])
        if folder in TARGET_DIRS:
            target = folder.split("/", 1)[1]
            units.update(unit for unit, dependencies in SWIFT_INPUTS.items() if target in dependencies)
            package = folder in SOURCE_DIRS
            if target == CORE:
                units.add("cli")
        elif parent == "Tests/Fixtures":
            units.add("adapters")
    if name.endswith(".sh") and parent in ("", "Tests", "Tests/Fixtures"):
        units.add("scanner")
    docs = not units and (
        path in {"HISTORY.md", "GLOSSARY.md"} or
        (path.startswith("docs/") and name.endswith(".md")) or
        (parent == "docs/images" and name.endswith(".png"))
    )
    return units, package, False, docs, bool(units or package or docs)


def _regular(entry):
    return entry[0] in REGULAR_MODES and entry[1] == b"blob" and OID.fullmatch(entry[2]) is not None


def _require_inputs(tree):
    for path in sorted(REQUIRED):
        entry = tree.get(os.fsencode(path))
        if entry is None or not _regular(entry):
            raise PolicyError(f"Missing or non-regular required input: {path}")
    occupied = {
        b"/".join(path.split(b"/", 2)[:2]) for path, entry in tree.items()
        if path.count(b"/") >= 2 and path.endswith(b".swift") and _regular(entry)
    }
    for path in sorted(TARGET_DIRS):
        if os.fsencode(path) not in occupied:
            raise PolicyError(f"No regular Swift inputs for required target: {path}")


def _fingerprint(digest, *values):
    for value in values:
        digest.update(len(value).to_bytes(8, "big"))
        digest.update(value)


def snapshot(sha):
    """Return policy, package and per-unit Git tree fingerprints."""
    tree = _tree(_commit(sha))
    _require_inputs(tree)
    digests = {key: hashlib.sha256() for key in ("policy", "package", *UNITS)}
    for key, digest in digests.items():
        _fingerprint(digest, str(SCHEMA).encode("ascii"), key.encode("ascii"))
    for path, (mode, kind, oid) in sorted(tree.items()):
        units, package, common, _, known = _rules(os.fsdecode(path))
        if common or not known or not _regular((mode, kind, oid)):
            # An unmodelled input might affect any lane; retain it in the
            # common fingerprint even when unchanged in the next comparison.
            _fingerprint(digests["policy"], path, mode, kind, oid)
            if not common:
                package = True
                units = UNITS
        if package:
            _fingerprint(digests["package"], path, mode, kind, oid)
        for unit in units:
            _fingerprint(digests[unit], path, mode, kind, oid)
    return {key: digest.hexdigest() for key, digest in digests.items()}


def changes(base, sha):
    """Return impacted units, packaging impact, and pure-docs eligibility.

    A bad current tree raises PolicyError; a missing or uncertain baseline
    returns a full plan. Equal trees are not a docs-only change.
    """
    head = _commit(sha)
    after = _tree(head)
    _require_inputs(after)
    full = set(UNITS), True, False
    try:
        if _command("git", "rev-parse", "--is-shallow-repository").strip() != b"false":
            return full
        start = _commit(base)
        _command("git", "merge-base", "--is-ancestor", start, head)
        before = _tree(start)
        _require_inputs(before)
        paths = _command(
            "git", "diff", "--no-renames", "--ignore-submodules=none", "--name-only", "-z", start, head, "--"
        ).split(b"\0")[:-1]
    except PolicyError:
        return full

    impacted = set()
    package_changed = False
    pure_docs = bool(paths)
    for path in paths:
        units, package, common, docs, known = _rules(os.fsdecode(path))
        old, new = before.get(path), after.get(path)
        if common or not known or any(entry is not None and not _regular(entry) for entry in (old, new)):
            return full
        if old is not None and new is not None and old[0] != new[0]:
            return full
        if not docs and (old is None or new is None):
            # Added/removed executable inputs invalidate the previously
            # compared list, not just one known unit's digest.
            return full
        impacted.update(units)
        package_changed |= package
        pure_docs &= docs
    return impacted, package_changed, pure_docs


def check_graph():
    """Check the unsharded SwiftPM target graph against the input policy."""
    env = os.environ.copy()
    env.pop("DOORAY_BOARD_TEST_SHARD", None)
    try:
        manifest = json.loads(_command("swift", "package", "dump-package", env=env))
        actual = {}
        if manifest["dependencies"]:
            raise ValueError("external dependencies")
        for target in manifest["targets"]:
            dependencies = []
            for edge in target["dependencies"]:
                (kind, args), = edge.items()
                if kind not in ("byName", "target") or len(args) != 2 or args[1] is not None:
                    raise ValueError("nonlocal or conditional dependency")
                dependencies.append(args[0])
            name = target["name"]
            if (name in actual or target.get("path") is not None or target.get("sources") is not None
                    or target.get("resources") or target.get("exclude")):
                raise ValueError("unexpected target layout")
            actual[name] = (target["type"], sorted(dependencies))
        expected = {name: (kind, sorted(deps)) for name, (kind, deps) in GRAPH.items()}
        if actual == expected:
            return
    except (KeyError, TypeError, AttributeError, ValueError):
        pass
    raise PolicyError("SwiftPM target graph or input layout changed; update ci/inputs.py and its tests")


PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
IMAGE_EXTENSIONS = {".png", ".jpg", ".jpeg", ".gif", ".svg", ".webp", ".avif", ".ico", ".bmp"}
MARKDOWN_LINK = re.compile(
    r"(?P<image>!)?\[(?:\\.|[^\]\\\n])*\]\([ \t]*"
    r"(?:<(?P<angle>[^>\n]+)>|(?P<plain>(?:\\.|[^\s()\\]|\([^()\s]*\))+))(?=\s|\))"
)
REFERENCE_LINK = re.compile(r"(?m)^ {0,3}\[[^\]\n]+\]:[ \t]*(?:<([^>\n]+)>|([^\s]+))")
HTML_IMAGE = re.compile(r"<img\b[^>]*?\s+src\s*=\s*(?:\"([^\"]+)\"|'([^']+)'|([^\s>]+))", re.I)


def _check_png(file):
    if file.read(8) != PNG_SIGNATURE:
        raise ValueError("invalid PNG signature")
    first = True
    idat = False
    while True:
        header = file.read(8)
        if len(header) != 8:
            raise ValueError("missing PNG chunk or IEND")
        length, kind = struct.unpack(">I4s", header)
        if length > 0x7fffffff or not re.fullmatch(rb"[A-Za-z]{4}", kind):
            raise ValueError("invalid PNG chunk header")
        if (kind == b"IHDR") != first or (first and length != 13):
            raise ValueError("invalid IHDR")
        if kind == b"IEND" and length != 0:
            raise ValueError("invalid IEND")
        crc = zlib.crc32(kind)
        remaining = length
        while remaining:
            data = file.read(min(remaining, 65536))
            if not data:
                raise ValueError("truncated PNG chunk")
            remaining -= len(data)
            crc = zlib.crc32(data, crc)
            if first and not all(struct.unpack_from(">II", data)):
                raise ValueError("PNG dimensions must be positive")
        expected = file.read(4)
        if len(expected) != 4 or struct.unpack(">I", expected)[0] != crc:
            raise ValueError("invalid PNG chunk CRC")
        if kind == b"IEND":
            if not idat or file.read(1):
                raise ValueError("invalid IEND or missing IDAT")
            return
        idat |= kind == b"IDAT"
        first = False


def _check_links(text, path, tree):
    for pattern in (MARKDOWN_LINK, REFERENCE_LINK, HTML_IMAGE):
        for match in pattern.finditer(text):
            image = pattern is HTML_IMAGE
            if pattern is MARKDOWN_LINK:
                raw = match["angle"] or match["plain"]
                image = match["image"] is not None
                raw = re.sub(r"\\([^\w])", r"\1", raw)
            else:
                raw = next(part for part in match.groups() if part is not None)
            try:
                url = urlsplit(html.unescape(raw))
            except ValueError:
                continue  # malformed external URL, not a relative checkout path
            if url.scheme or url.netloc or not url.path or url.path.startswith("/"):
                continue
            link = unquote(url.path)
            if not image and PurePosixPath(link).suffix.lower() not in IMAGE_EXTENSIONS:
                continue
            target = posixpath.normpath(posixpath.join(posixpath.dirname(path), link))
            entry = tree.get(os.fsencode(target))
            if entry is None or not _regular(entry):
                raise PolicyError(f"Missing tracked relative image in {path!r}: {target!r}")


def check_docs():
    """Check committed PNG structure and local images referenced by Markdown."""
    tree = _tree(_commit("HEAD"))
    for raw, entry in tree.items():
        path = os.fsdecode(raw)
        _, _, _, docs, _ = _rules(path)
        image = docs and path.endswith(".png")
        markdown = (docs and path.endswith(".md")) or path in VERSION_DOCS
        if not (image or markdown):
            continue
        if not _regular(entry):
            raise PolicyError(f"Non-regular documentation input: {path!r}")
        try:
            if image:
                with Path(path).open("rb") as file:
                    _check_png(file)
            else:
                _check_links(Path(path).read_text(encoding="utf-8"), path, tree)
        except (OSError, ValueError) as exc:
            raise PolicyError(f"Cannot validate documentation input {path!r}: {exc}") from exc


def replay(history):
    """Estimate policy decisions for 30 pushes without claiming past execution."""
    if not isinstance(history, list):
        raise PolicyError("Replay history must be a list of pushes in newest-first order")
    normalized = []
    for row in history[:31]:
        if not isinstance(row, dict) or not isinstance(row.get("head_sha"), str) or not re.fullmatch(
            r"(?:[0-9a-f]{40}|[0-9a-f]{64})", row["head_sha"]
        ) or "conclusion" not in row or not (row["conclusion"] is None or isinstance(row["conclusion"], str)):
            raise PolicyError("Invalid push in replay history")
        normalized.append(row)
    rows = []
    for index, row in enumerate(normalized[:30]):
        sha = row["head_sha"]
        base = normalized[index + 1] if index + 1 < len(normalized) else None
        baseline = base["head_sha"] if base and base["conclusion"] == "success" else None
        try:
            run, package, docs = changes(baseline, sha)
        except PolicyError:
            run, package, docs = set(UNITS), True, False
        rows.append({
            "sha": sha, "base_sha": baseline, "conclusion": row["conclusion"],
            "run": sorted(run), "reuse_candidates": [] if docs else sorted(set(UNITS) - run),
            "unaffected_candidates": sorted(UNITS) if docs else [],
            "package_changed": package, "pure_docs": docs,
        })
    full_count = sum(len(row["run"]) == len(UNITS) for row in rows)
    return {
        "pushes": rows, "full_count": full_count,
        "full_fraction": full_count / len(rows) if rows else 0,
    }
