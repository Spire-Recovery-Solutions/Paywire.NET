#!/bin/bash
# Fetch Paywire API documentation and convert HTML sections to Markdown using
# the Antigravity CLI (`agy`), with runtime structure discovery and strict
# completeness self-checks.
#
# Usage:
#   ./scripts/fetch-paywire-docs.sh
#
# Optional environment overrides:
#   PAYWIRE_DOCS_URL              Source HTML URL
#   PAYWIRE_DOCS_OUTPUT           Output Markdown file path (default: docs/paywire-api-reference.md)
#   PAYWIRE_DOCS_MODEL            agy model (default: gemini-4-hydrogen-medium)
#   PAYWIRE_DOCS_CONCURRENCY      Max parallel agy workers (default: 6)
#   PAYWIRE_DOCS_MAX_CHUNK_BYTES  Max HTML byte budget per chunk (default: 20480)
#   PAYWIRE_DOCS_TIMEOUT          Per-chunk agy --print-timeout (default: 240s)
#   PAYWIRE_DOCS_RETRIES          Retries per failed/invalid chunk (default: 2)
#   PAYWIRE_DOCS_KEEP_TMP         Set to 1 to keep temporary work directory

set -euo pipefail

# Ensure ~/.local/bin is searchable if agy is installed there.
if ! command -v agy >/dev/null 2>&1 && [ -x "${HOME}/.local/bin/agy" ]; then
  PATH="${HOME}/.local/bin:${PATH}"
  export PATH
fi

for required_cmd in curl python3 agy; do
  if ! command -v "$required_cmd" >/dev/null 2>&1; then
    echo "Error: required command '$required_cmd' not found in PATH" >&2
    exit 1
  fi
done

PAYWIRE_DOCS_URL="${PAYWIRE_DOCS_URL:-https://project.paywire.com/dbtranz/docs/OSBP/files/Development.html}"
PAYWIRE_DOCS_OUTPUT="${PAYWIRE_DOCS_OUTPUT:-docs/paywire-api-reference.md}"
PAYWIRE_DOCS_MODEL="${PAYWIRE_DOCS_MODEL:-gemini-4-hydrogen-medium}"
PAYWIRE_DOCS_CONCURRENCY="${PAYWIRE_DOCS_CONCURRENCY:-6}"
PAYWIRE_DOCS_MAX_CHUNK_BYTES="${PAYWIRE_DOCS_MAX_CHUNK_BYTES:-20480}"
PAYWIRE_DOCS_TIMEOUT="${PAYWIRE_DOCS_TIMEOUT:-240s}"
PAYWIRE_DOCS_RETRIES="${PAYWIRE_DOCS_RETRIES:-2}"
PAYWIRE_DOCS_KEEP_TMP="${PAYWIRE_DOCS_KEEP_TMP:-0}"

# Change to project root so relative output paths resolve consistently.
cd "$(dirname "$0")/.."

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/paywire-docs-sync.XXXXXX")"
staged_output=""

cleanup() {
  if [ -n "$staged_output" ] && [ -f "$staged_output" ]; then
    rm -f "$staged_output"
  fi
  if [ "$PAYWIRE_DOCS_KEEP_TMP" != "1" ] && [ -n "$work_dir" ] && [ -d "$work_dir" ]; then
    rm -rf "$work_dir"
  fi
}
trap cleanup EXIT

headers_file="${work_dir}/headers.txt"
raw_html_file="${work_dir}/raw.html"
assembled_file="${work_dir}/assembled.md"

echo "Fetching Paywire documentation from: ${PAYWIRE_DOCS_URL}"
http_code="$(curl -sS -L -D "$headers_file" -o "$raw_html_file" -w '%{http_code}' "$PAYWIRE_DOCS_URL")"

if [[ ! "$http_code" =~ ^2[0-9][0-9]$ ]]; then
  echo "Error: HTTP ${http_code} fetching ${PAYWIRE_DOCS_URL}" >&2
  exit 1
fi

if [ ! -s "$raw_html_file" ]; then
  echo "Error: downloaded HTML body is empty" >&2
  exit 1
fi

last_modified="$(
  python3 - "$headers_file" <<'PY'
import sys

lm = ""
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fh:
    for line in fh:
        stripped = line.rstrip("\r\n")
        if stripped.lower().startswith("last-modified:"):
            lm = stripped.split(":", 1)[1].strip()
print(lm)
PY
)"

if [ -z "$last_modified" ]; then
  echo "Error: Last-Modified header missing in HTTP response" >&2
  exit 1
fi

echo "HTTP ${http_code}, Last-Modified: ${last_modified}, Size: $(wc -c < "$raw_html_file" | tr -d ' ') bytes"
echo "Converting with model: ${PAYWIRE_DOCS_MODEL} (concurrency=${PAYWIRE_DOCS_CONCURRENCY}, max_chunk_bytes=${PAYWIRE_DOCS_MAX_CHUNK_BYTES})"

python3 - \
  "$raw_html_file" \
  "$work_dir" \
  "$PAYWIRE_DOCS_URL" \
  "$last_modified" \
  "$PAYWIRE_DOCS_MODEL" \
  "$PAYWIRE_DOCS_CONCURRENCY" \
  "$PAYWIRE_DOCS_MAX_CHUNK_BYTES" \
  "$PAYWIRE_DOCS_TIMEOUT" \
  "$PAYWIRE_DOCS_RETRIES" \
  "$assembled_file" <<'PY'
import concurrent.futures
import html
import json
import os
import re
import subprocess
import sys
import time
from collections import Counter
from html.parser import HTMLParser


(
    raw_html_file,
    work_dir,
    docs_url,
    last_modified,
    model_name,
    concurrency_str,
    max_chunk_bytes_str,
    print_timeout,
    retries_str,
    assembled_file,
) = sys.argv[1:]

concurrency = max(1, int(concurrency_str))
max_chunk_bytes = max(2048, int(max_chunk_bytes_str))
max_retries = max(0, int(retries_str))

PW_DW_PATTERN = re.compile(r"\b(?:PW|DW)[A-Z0-9_]+\b")
GFM_TABLE_SEP_RE = re.compile(
    r"^\s*(?:\|\s*:?-{3,}:?\s*\|(?:\s*:?-{3,}:?\s*\|)*|\s*:?-{3,}:?(?:\s*\|\s*:?-{3,}:?)+\s*)\|?\s*$"
)
FENCE_OPEN_RE = re.compile(r"^\s*(`{3,}|~{3,})\s*([A-Za-z0-9_-]*)\s*$")
HEADING_RE = re.compile(r"^(#{1,4})\s+(.+?)\s*$")


class StackTopLevelSplitter(HTMLParser):
    """Split Slate content HTML into top-level block elements safely.

    The live page contains implicitly closed <p> tags and occasional unclosed
    <span> elements inside <pre><code> blocks. Tracking an explicit tag stack
    with HTML auto-close rules ensures top-level block boundaries stay intact.
    """

    VOID_TAGS = {
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    }
    AUTO_CLOSE_ON = {
        "p": {"p", "h1", "h2", "h3", "h4", "h5", "h6", "table", "pre", "ul", "ol", "blockquote", "aside", "div", "hr"},
        "li": {"li"},
        "tr": {"tr"},
        "td": {"td", "th", "tr"},
        "th": {"td", "th", "tr"},
    }

    def __init__(self, source_text: str) -> None:
        super().__init__(convert_charrefs=False)
        self.source_text = source_text
        self.line_starts = [0]
        for idx, ch in enumerate(source_text):
            if ch == "\n":
                self.line_starts.append(idx + 1)
        self.tag_stack: list[tuple[str, int]] = []
        self.spans: list[tuple[int, int, str]] = []

    def char_offset(self) -> int:
        line_no, col_no = self.getpos()
        return self.line_starts[line_no - 1] + col_no

    def _close_top_level(self, end_offset: int) -> None:
        tag_name, start_offset = self.tag_stack[0]
        self.tag_stack.clear()
        self.spans.append((start_offset, end_offset, tag_name))

    def handle_starttag(self, tag: str, attrs) -> None:
        t = tag.lower()
        st = self.char_offset()
        while self.tag_stack and t in self.AUTO_CLOSE_ON.get(self.tag_stack[-1][0], ()):
            if len(self.tag_stack) == 1:
                self._close_top_level(st)
            else:
                self.tag_stack.pop()
        if t in self.VOID_TAGS:
            if not self.tag_stack:
                end = self.source_text.find(">", st) + 1
                self.spans.append((st, end, t))
            return
        self.tag_stack.append((t, st))

    def handle_startendtag(self, tag: str, attrs) -> None:
        if not self.tag_stack:
            st = self.char_offset()
            end = self.source_text.find(">", st) + 1
            self.spans.append((st, end, tag.lower()))

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        for idx in range(len(self.tag_stack) - 1, -1, -1):
            if self.tag_stack[idx][0] == t:
                pos = self.char_offset()
                end = self.source_text.find(">", pos) + 1
                if idx == 0:
                    self._close_top_level(end)
                else:
                    del self.tag_stack[idx:]
                return

    def finalize(self) -> None:
        if self.tag_stack:
            self._close_top_level(len(self.source_text))


def fail(msg: str) -> None:
    print(f"Error: {msg}", file=sys.stderr)
    sys.exit(1)


def strip_html_tags(fragment: str, spacer: str = " ") -> str:
    return html.unescape(re.sub(r"<[^>]+>", spacer, fragment))


def plain_text_len(fragment: str) -> int:
    collapsed = re.sub(r"\s+", " ", strip_html_tags(fragment, " ")).strip()
    return len(collapsed)


def extract_pre_languages(fragment: str) -> Counter:
    counts: Counter = Counter()
    for match in re.finditer(r"<pre\b([^>]*)>", fragment, re.I):
        attrs = match.group(1)
        cls_m = re.search(r'\bclass\s*=\s*(?:"([^"]*)"|\'([^\']*)\'|([^\s>]+))', attrs, re.I)
        cls_val = ""
        if cls_m:
            cls_val = cls_m.group(1) or cls_m.group(2) or cls_m.group(3) or ""
        lang = ""
        tab_m = re.search(r"\btab-([A-Za-z0-9_-]+)\b", cls_val, re.I)
        if tab_m:
            lang = tab_m.group(1).lower()
        else:
            tokens = [tok.lower() for tok in cls_val.split() if tok.lower() not in ("highlight", "code")]
            if tokens:
                lang = tokens[0]
        counts[lang] += 1
    return counts


def extract_tx_types(fragment: str) -> set[str]:
    tight = strip_html_tags(fragment, "")
    vals = set(re.findall(r"<PWTRANSACTIONTYPE>\s*([A-Z0-9_]+)\s*</PWTRANSACTIONTYPE>", tight, re.I))
    vals.update(re.findall(r'"PWTRANSACTIONTYPE"\s*:\s*"([A-Z0-9_]+)"', tight, re.I))
    for row_m in re.finditer(r"<tr\b[^>]*>(.*?)</tr>", fragment, re.I | re.S):
        cells = re.findall(r"<td\b[^>]*>(.*?)</td>", row_m.group(1), re.I | re.S)
        if cells and strip_html_tags(cells[0], " ").strip().upper() == "PWTRANSACTIONTYPE":
            for cell in cells[1:]:
                for code_m in re.finditer(r"<code\b[^>]*>\s*([A-Z0-9_]+)\s*</code>", cell, re.I):
                    vals.add(code_m.group(1).upper())
    return {v.upper() for v in vals}


def extract_pw_dw_ids(fragment: str) -> set[str]:
    return set(PW_DW_PATTERN.findall(strip_html_tags(fragment, " ")))


def extract_html_metrics(fragment: str) -> dict:
    headings = {lvl: len(re.findall(rf"<h{lvl}\b", fragment, re.I)) for lvl in (1, 2, 3, 4)}
    pre_langs = extract_pre_languages(fragment)
    table_count = len(re.findall(r"<table\b", fragment, re.I))
    pw_dw_ids = sorted(extract_pw_dw_ids(fragment))
    tx_types = sorted(extract_tx_types(fragment))
    return {
        "headings": headings,
        "pre_langs": dict(pre_langs),
        "pre_total": sum(pre_langs.values()),
        "tables": table_count,
        "pw_dw_ids": pw_dw_ids,
        "tx_types": tx_types,
        "text_len": plain_text_len(fragment),
    }


def strip_pre_spans(fragment: str) -> str:
    """Strip Rouge syntax-highlight <span> wrappers inside <pre>...</pre> to cut token overhead."""
    def _repl(match: re.Match) -> str:
        attrs = match.group(1)
        inner = re.sub(r"</?span\b[^>]*>", "", match.group(2), flags=re.I)
        return f"<pre{attrs}>{inner}</pre>"
    return re.sub(r"<pre\b([^>]*)>(.*?)</pre>", _repl, fragment, flags=re.I | re.S)


def split_by_tags(block_list: list[tuple[str, str]], split_tags: set[str]) -> list[list[tuple[str, str]]]:
    groups: list[list[tuple[str, str]]] = []
    cur: list[tuple[str, str]] = []
    for blk in block_list:
        if blk[1] in split_tags and cur:
            groups.append(cur)
            cur = [blk]
        else:
            cur.append(blk)
    if cur:
        groups.append(cur)
    return groups


def group_bytes(block_list: list[tuple[str, str]]) -> int:
    return sum(len(blk[0].encode("utf-8")) for blk in block_list)


def split_by_budget(block_list: list[tuple[str, str]], budget: int) -> list[list[tuple[str, str]]]:
    groups: list[list[tuple[str, str]]] = []
    cur: list[tuple[str, str]] = []
    cur_sz = 0
    for blk in block_list:
        bsz = len(blk[0].encode("utf-8"))
        if cur and cur_sz + bsz > budget:
            groups.append(cur)
            cur = [blk]
            cur_sz = bsz
        else:
            cur.append(blk)
            cur_sz += bsz
    if cur:
        groups.append(cur)
    return groups


def build_chunks(block_list: list[tuple[str, str]], budget: int) -> list[list[tuple[str, str]]]:
    chunks: list[list[tuple[str, str]]] = []
    for g12 in split_by_tags(block_list, {"h1", "h2"}):
        if group_bytes(g12) <= budget:
            chunks.append(g12)
        else:
            for g3 in split_by_tags(g12, {"h3"}):
                if group_bytes(g3) <= budget:
                    chunks.append(g3)
                else:
                    for g4 in split_by_tags(g3, {"h4"}):
                        if group_bytes(g4) <= budget:
                            chunks.append(g4)
                        else:
                            chunks.extend(split_by_budget(g4, budget))
    return chunks


def unwrap_outer_markdown_fence(text: str) -> str:
    stripped = text.strip()
    lines = stripped.splitlines()
    if len(lines) >= 2 and re.match(r"^`{3,}\s*(?:markdown|md)?\s*$", lines[0], re.I) and re.match(r"^`{3,}\s*$", lines[-1]):
        inner = lines[1:-1]
        in_fence = False
        fence_char = ""
        fence_len = 0
        balanced = True
        for ln in inner:
            if not in_fence:
                m = FENCE_OPEN_RE.match(ln)
                if m:
                    in_fence = True
                    fence_char = m.group(1)[0]
                    fence_len = len(m.group(1))
            else:
                if re.match(rf"^\s*{re.escape(fence_char)}{{{fence_len},}}\s*$", ln):
                    in_fence = False
        if balanced and not in_fence:
            return "\n".join(inner).strip()
    return stripped


def analyze_markdown(md_text: str) -> dict:
    lines = md_text.splitlines()
    headings = {1: 0, 2: 0, 3: 0, 4: 0}
    fence_langs: Counter = Counter()
    tables = 0
    in_fence = False
    fence_char = ""
    fence_len = 0
    unclosed_fences = 0
    prev_non_fence_line = ""

    for ln in lines:
        if not in_fence:
            fm = FENCE_OPEN_RE.match(ln)
            if fm:
                in_fence = True
                fence_char = fm.group(1)[0]
                fence_len = len(fm.group(1))
                fence_langs[fm.group(2).lower()] += 1
                prev_non_fence_line = ""
                continue
            hm = HEADING_RE.match(ln)
            if hm:
                lvl = len(hm.group(1))
                headings[lvl] += 1
            if GFM_TABLE_SEP_RE.match(ln) and prev_non_fence_line.strip():
                tables += 1
            prev_non_fence_line = ln
        else:
            if re.match(rf"^\s*{re.escape(fence_char)}{{{fence_len},}}\s*$", ln):
                in_fence = False
                fence_char = ""
                fence_len = 0

    if in_fence:
        unclosed_fences += 1

    # Strip Markdown syntax for text-length completeness comparison
    stripped_lines = []
    in_fence = False
    for ln in lines:
        if not in_fence:
            fm = FENCE_OPEN_RE.match(ln)
            if fm:
                in_fence = True
                fence_char = fm.group(1)[0]
                fence_len = len(fm.group(1))
                continue
            if GFM_TABLE_SEP_RE.match(ln):
                continue
            s = re.sub(r"^\s{0,3}#{1,6}\s+", "", ln)
            s = re.sub(r"^\s*>\s?", "", s)
            s = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", s)
            s = s.replace("|", " ").replace("`", "")
            stripped_lines.append(s)
        else:
            if re.match(rf"^\s*{re.escape(fence_char)}{{{fence_len},}}\s*$", ln):
                in_fence = False
                continue
            stripped_lines.append(ln)

    plain = re.sub(r"\s+", " ", " ".join(stripped_lines)).strip()
    return {
        "headings": headings,
        "fence_langs": dict(fence_langs),
        "fence_total": sum(fence_langs.values()),
        "unclosed_fences": unclosed_fences,
        "tables": tables,
        "pw_dw_ids": set(PW_DW_PATTERN.findall(md_text)),
        "text_len": len(plain),
    }


def check_conversion(md_text: str, expected: dict, check_ratio: bool = True) -> list[str]:
    problems: list[str] = []
    if not md_text.strip():
        return ["output is empty"]

    actual = analyze_markdown(md_text)
    if actual["unclosed_fences"] > 0:
        problems.append(f"unclosed code fences: {actual['unclosed_fences']}")

    for lvl in (1, 2, 3, 4):
        exp_h = expected["headings"][lvl]
        act_h = actual["headings"][lvl]
        if act_h != exp_h:
            problems.append(f"h{lvl} heading count mismatch: expected {exp_h}, got {act_h}")

    exp_langs = expected["pre_langs"]
    act_langs = actual["fence_langs"]
    all_langs = sorted(set(exp_langs) | set(act_langs))
    for lang in all_langs:
        e_cnt = exp_langs.get(lang, 0)
        a_cnt = act_langs.get(lang, 0)
        if a_cnt != e_cnt:
            label = lang if lang else "(untagged)"
            problems.append(f"code block count mismatch for {label}: expected {e_cnt}, got {a_cnt}")

    if actual["tables"] != expected["tables"]:
        problems.append(f"table count mismatch: expected {expected['tables']}, got {actual['tables']}")

    missing_ids = sorted(set(expected["pw_dw_ids"]) - actual["pw_dw_ids"])
    if missing_ids:
        problems.append(f"missing PW*/DW* identifiers: {missing_ids}")

    # Check PWTRANSACTIONTYPE values against exact uppercased text occurrences
    md_upper = md_text.upper()
    missing_tx = sorted(v for v in expected["tx_types"] if not re.search(rf"\b{re.escape(v)}\b", md_upper))
    if missing_tx:
        problems.append(f"missing PWTRANSACTIONTYPE values: {missing_tx}")

    if check_ratio and expected["text_len"] >= 40:
        ratio = actual["text_len"] / expected["text_len"]
        if ratio < 0.50:
            problems.append(
                f"output suspiciously short: {actual['text_len']} chars vs {expected['text_len']} HTML text chars ({ratio:.1%})"
            )

    return problems


# --- Stage A: Validate page structure, strip non-content chrome, profile & chunk ---
with open(raw_html_file, "r", encoding="utf-8", errors="replace") as fh:
    raw_html = fh.read()

title_match = re.search(r"<title[^>]*>(.*?)</title>", raw_html, re.I | re.S)
doc_title = html.unescape(re.sub(r"\s+", " ", title_match.group(1)).strip()) if title_match else ""
if not doc_title:
    fail("Could not extract <title> from HTML document")

body_match = re.search(r"<body\b[^>]*>(.*)</body>", raw_html, re.I | re.S)
if not body_match:
    fail("Unrecognizable HTML structure: missing <body>")
body_html = body_match.group(1)

if not re.search(r'class\s*=\s*["\'][^"\']*\btoc-wrapper\b', body_html, re.I):
    fail("Unrecognizable HTML structure: missing Slate navigation sidebar (toc-wrapper)")

content_marker = re.search(r'<div\b[^>]*class\s*=\s*["\'][^"\']*\bcontent\b[^"\']*["\'][^>]*>', body_html, re.I)
if not content_marker:
    fail("Unrecognizable HTML structure: missing <div class=\"content\">")

# Strip <script> and <style> blocks everywhere before slicing content.
cleaned_body = re.sub(r"<script\b[^>]*>.*?</script>", "", body_html, flags=re.I | re.S)
cleaned_body = re.sub(r"<style\b[^>]*>.*?</style>", "", cleaned_body, flags=re.I | re.S)

# Re-locate <div class="content"> after script/style stripping.
content_marker = re.search(r'<div\b[^>]*class\s*=\s*["\'][^"\']*\bcontent\b[^"\']*["\'][^>]*>', cleaned_body, re.I)
if not content_marker:
    fail("Unrecognizable HTML structure: lost <div class=\"content\"> after script/style strip")

# Intentionally drop everything before <div class="content"> (the Slate nav
# sidebar: div.toc-wrapper, nav-button, lang-selector, search input, and TOC)
# and the trailing <div class="dark-box"> language-tab chrome after content.
content_start = content_marker.end()
dark_box_after = re.search(r'<div\b[^>]*class\s*=\s*["\'][^"\']*\bdark-box\b', cleaned_body[content_start:], re.I)
if not dark_box_after:
    fail("Unrecognizable HTML structure: missing trailing <div class=\"dark-box\"> after content")

content_html = cleaned_body[content_start : content_start + dark_box_after.start()]
content_html = re.sub(r"\s*</div>\s*$", "", content_html)

# Intentionally drop HTML comments (<!-- ... -->) before profiling and chunking:
# browsers and Slate do not render them, and the page contains commented-out
# author notes and draft sections that should not appear in published docs.
content_html = re.sub(r"<!--.*?-->", "", content_html, flags=re.S)

if not re.search(r"<h[12]\b", content_html, re.I):
    fail("Unrecognizable HTML structure: no <h1> or <h2> headings found in content")

splitter = StackTopLevelSplitter(content_html)
splitter.feed(content_html)
splitter.finalize()

raw_blocks = [(content_html[s:e], tag) for s, e, tag in splitter.spans]
blocks: list[tuple[str, str]] = []
for frag, tag in raw_blocks:
    # Drop pure layout spacers (e.g., <div style="clear: right;"></div> or bare <br>)
    if tag in ("div", "br") and plain_text_len(frag) == 0 and not re.search(r"<(?:pre|table|img|h[1-4])\b", frag, re.I):
        continue
    blocks.append((frag, tag))

if not blocks:
    fail("No top-level content blocks extracted from HTML")

doc_metrics = extract_html_metrics("\n".join(frag for frag, _ in blocks))
if doc_metrics["headings"][1] + doc_metrics["headings"][2] == 0:
    fail("No top-level <h1> or <h2> blocks found after parsing")

chunk_groups = build_chunks(blocks, max_chunk_bytes)

# Record each chunk's heading hierarchy context and pre-compute per-chunk expectations.
chunks_dir = os.path.join(work_dir, "chunks")
out_dir = os.path.join(work_dir, "md_chunks")
os.makedirs(chunks_dir, exist_ok=True)
os.makedirs(out_dir, exist_ok=True)

cur_heading_path: list[str | None] = [None, None, None, None]
chunk_specs: list[dict] = []

for idx, blk_group in enumerate(chunk_groups):
    chunk_raw_html = "\n".join(frag for frag, _ in blk_group)
    path_before = [h for h in cur_heading_path if h]
    for frag, tag in blk_group:
        if tag in ("h1", "h2", "h3", "h4"):
            lvl_idx = int(tag[1]) - 1
            heading_txt = re.sub(r"\s+", " ", strip_html_tags(frag, " ")).strip()
            cur_heading_path[lvl_idx] = heading_txt
            for clear_idx in range(lvl_idx + 1, 4):
                cur_heading_path[clear_idx] = None

    chunk_clean_html = strip_pre_spans(chunk_raw_html)
    chunk_metrics = extract_html_metrics(chunk_raw_html)
    chunk_file = os.path.join(chunks_dir, f"chunk_{idx:03d}.html")
    with open(chunk_file, "w", encoding="utf-8") as cfh:
        cfh.write(chunk_clean_html)

    chunk_specs.append({
        "index": idx,
        "chunk_file": chunk_file,
        "out_file": os.path.join(out_dir, f"chunk_{idx:03d}.md"),
        "html_bytes": len(chunk_clean_html.encode("utf-8")),
        "raw_html_bytes": len(chunk_raw_html.encode("utf-8")),
        "heading_path": " > ".join(path_before) if path_before else "(document root)",
        "expected": chunk_metrics,
        "clean_html": chunk_clean_html,
    })

print(
    f"Discovered HTML structure: {len(chunk_specs)} chunks (budget {max_chunk_bytes}B), "
    f"headings h1={doc_metrics['headings'][1]} h2={doc_metrics['headings'][2]} "
    f"h3={doc_metrics['headings'][3]} h4={doc_metrics['headings'][4]}, "
    f"<pre>={doc_metrics['pre_langs']}, <table>={doc_metrics['tables']}, "
    f"PW*/DW*={len(doc_metrics['pw_dw_ids'])}, PWTRANSACTIONTYPE={len(doc_metrics['tx_types'])}"
)

# --- Stage B: Parallel agy conversion with per-chunk validation and retries ---
def build_prompt(spec: dict, retry_feedback: list[str] | None = None) -> str:
    exp = spec["expected"]
    req_lines = [
        f"- Headings in this HTML fragment: h1={exp['headings'][1]}, h2={exp['headings'][2]}, h3={exp['headings'][3]}, h4={exp['headings'][4]}.",
        f"- Code blocks (<pre>) in this HTML fragment: {exp['pre_langs'] if exp['pre_langs'] else '{}'}.",
        f"- Tables (<table>) in this HTML fragment: {exp['tables']}.",
    ]
    feedback_block = ""
    if retry_feedback:
        feedback_block = (
            "\nPREVIOUS ATTEMPT FAILED VALIDATION. Fix these exact issues:\n"
            + "\n".join(f"- {item}" for item in retry_feedback)
            + "\n"
        )

    return (
        "Convert the HTML documentation fragment below into clean GitHub-Flavored Markdown.\n"
        "Do NOT call any tools, do NOT read or write files, and do NOT add any preamble, commentary, or outer ```markdown fence.\n"
        "Output ONLY the converted Markdown.\n\n"
        "Strict rules:\n"
        "1. VERBATIM TRANSCRIPTION: Do NOT summarize, omit, paraphrase, shorten, or fix typos in field/tag names "
        "(preserve exact spellings such as PWINVOICENUBMER). Keep every sentence, parameter, table row, cell value, validation rule, note, and XML/code example verbatim.\n"
        f"2. HEADINGS: Emit ONLY headings actually present in this HTML fragment (`<h1>` -> `# `, `<h2>` -> `## `, `<h3>` -> `### `, `<h4>` -> `#### `). "
        f"Do NOT invent or repeat parent headings not in the fragment. Current section context: {spec['heading_path']}.\n"
        "3. CODE BLOCKS: Convert every `<pre>` into a fenced code block using its exact language (`xml` -> ```xml, `csharp` -> ```csharp, `shell` -> ```shell). "
        "Unescape HTML entities (&lt; -> <, &gt; -> >, &amp; -> &, &quot; -> \", &#39; -> ') inside code blocks and preserve every line verbatim.\n"
        "4. TABLES: Convert every `<table>` into exactly one valid GFM pipe table (header row, `| --- | ... |` separator row, all body rows). "
        "Never merge or split tables. Keep every row and checkmark (✓). Replace `<br>` inside table cells with a space or `; ` instead of raw newlines. "
        "Render `<div class=\"vertical\">TEXT</div>` inside `<th>` as `TEXT`.\n"
        "5. INLINE & BLOCKS: `<code>` -> backticks, `<strong>`/`<b>` -> `**bold**`, `<em>`/`<i>` -> `*italic*`, `<a href=\"...\">` -> `[text](href)`, "
        "`<blockquote>`/`<aside>` -> `> ` blockquotes, `<ol>`/`<ul>` -> Markdown lists, `<hr>` -> `---`.\n"
        "Expected structural counts for this fragment:\n"
        + "\n".join(req_lines)
        + feedback_block
        + "\n--- BEGIN HTML ---\n"
        + spec["clean_html"]
        + "\n--- END HTML ---"
    )


def convert_chunk(spec: dict) -> dict:
    idx = spec["index"]
    last_errors: list[str] = []
    total_duration = 0.0
    attempts_used = 0
    total_tokens = 0

    for attempt in range(max_retries + 1):
        attempts_used = attempt + 1
        prompt = build_prompt(spec, last_errors if attempt > 0 else None)
        t0 = time.monotonic()
        proc = subprocess.run(
            [
                "agy",
                "--disable-slash-commands",
                "--model",
                model_name,
                "--output-format",
                "json",
                "--print-timeout",
                print_timeout,
                "-p",
                prompt,
            ],
            text=True,
            capture_output=True,
        )
        total_duration += time.monotonic() - t0

        if proc.returncode != 0:
            err_msg = (proc.stderr or proc.stdout or "").strip()[:400]
            last_errors = [f"agy exited {proc.returncode}: {err_msg}"]
            continue

        try:
            payload = json.loads(proc.stdout)
        except json.JSONDecodeError as exc:
            last_errors = [f"invalid JSON from agy: {exc}"]
            continue

        if payload.get("status") != "SUCCESS":
            last_errors = [f"agy status={payload.get('status')!r}"]
            continue

        usage = payload.get("usage") or {}
        total_tokens += int(usage.get("total_tokens") or 0)

        raw_resp = payload.get("response") or ""
        md_chunk = unwrap_outer_markdown_fence(raw_resp)
        errors = check_conversion(md_chunk, spec["expected"], check_ratio=True)
        if not errors:
            with open(spec["out_file"], "w", encoding="utf-8") as ofh:
                ofh.write(md_chunk + "\n")
            return {
                "index": idx,
                "ok": True,
                "attempts": attempts_used,
                "duration": total_duration,
                "tokens": total_tokens,
                "md_text": md_chunk,
                "md_chars": len(md_chunk),
            }
        last_errors = errors

    return {
        "index": idx,
        "ok": False,
        "attempts": attempts_used,
        "duration": total_duration,
        "tokens": total_tokens,
        "errors": last_errors,
        "heading_path": spec["heading_path"],
    }


wall_start = time.monotonic()
results: list[dict] = []
with concurrent.futures.ThreadPoolExecutor(max_workers=concurrency) as pool:
    future_map = {pool.submit(convert_chunk, spec): spec["index"] for spec in chunk_specs}
    for fut in concurrent.futures.as_completed(future_map):
        res = fut.result()
        results.append(res)
        if not res["ok"]:
            print(
                f"  [chunk {res['index']:03d}] FAILED after {res['attempts']} attempt(s) "
                f"({res['heading_path']}): {'; '.join(res['errors'])}",
                file=sys.stderr,
            )

wall_elapsed = time.monotonic() - wall_start
results.sort(key=lambda r: r["index"])

failed = [r for r in results if not r["ok"]]
if failed:
    fail(f"{len(failed)}/{len(chunk_specs)} chunk(s) failed conversion; output file left untouched.")

# --- Stage C: Assemble and run full-document self-checks ---
body_md = "\n\n".join(r["md_text"].strip() for r in results)
full_doc = (
    f"Title: {doc_title}\n\n"
    f"URL Source: {docs_url}\n\n"
    f"Published Time: {last_modified}\n\n"
    f"Markdown Content:\n"
    f"{body_md}\n"
)

doc_problems = check_conversion(body_md, doc_metrics, check_ratio=True)
if doc_problems:
    fail("Full-document self-check failed: " + "; ".join(doc_problems))

with open(assembled_file, "w", encoding="utf-8") as afh:
    afh.write(full_doc)

doc_actual = analyze_markdown(body_md)
retried_chunks = sum(1 for r in results if r["attempts"] > 1)
total_tokens = sum(r["tokens"] for r in results)

print(f"Conversion complete in {wall_elapsed:.2f}s (model={model_name}, chunks={len(results)}, retried={retried_chunks}, total_tokens={total_tokens})")
print("Self-checks PASSED:")
print(f"  Headings (HTML vs MD): h1={doc_metrics['headings'][1]}/{doc_actual['headings'][1]}, h2={doc_metrics['headings'][2]}/{doc_actual['headings'][2]}, h3={doc_metrics['headings'][3]}/{doc_actual['headings'][3]}, h4={doc_metrics['headings'][4]}/{doc_actual['headings'][4]}")
print(f"  Code blocks (<pre> vs fenced): {doc_metrics['pre_langs']} vs {doc_actual['fence_langs']} (unclosed={doc_actual['unclosed_fences']})")
print(f"  Tables (<table> vs GFM): {doc_metrics['tables']} vs {doc_actual['tables']}")
print(f"  PW*/DW* identifiers: {len(doc_metrics['pw_dw_ids'])}/{len(doc_metrics['pw_dw_ids'])} present")
print(f"  PWTRANSACTIONTYPE values: {len(doc_metrics['tx_types'])}/{len(doc_metrics['tx_types'])} present")
print(f"  Body text length ratio: {doc_actual['text_len']}/{doc_metrics['text_len']} ({doc_actual['text_len'] / doc_metrics['text_len']:.1%})")
PY

# Atomically move validated output into place only after all self-checks pass.
out_parent="$(dirname "$PAYWIRE_DOCS_OUTPUT")"
out_base="$(basename "$PAYWIRE_DOCS_OUTPUT")"
mkdir -p "$out_parent"
staged_output="${out_parent}/.${out_base}.tmp.$$"
cp "$assembled_file" "$staged_output"
mv -f "$staged_output" "$PAYWIRE_DOCS_OUTPUT"
staged_output=""

echo "Saved to: ${PAYWIRE_DOCS_OUTPUT}"
echo "Size: $(wc -c < "$PAYWIRE_DOCS_OUTPUT" | tr -d ' ') bytes"
echo "Lines: $(wc -l < "$PAYWIRE_DOCS_OUTPUT" | tr -d ' ')"
