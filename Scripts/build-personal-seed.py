#!/usr/bin/env python3
"""
Build a local-only, gitignored LocalPersonalSeed.json for JBoard from sent email
dumps (Gmail CLI output, Fastmail/Apple Mail .mbox, .eml, or plain .txt files).

Usage:
  python3 Scripts/build-personal-seed.py <input1> [input2 ...] \
    [--out LocalPersonalSeed.json] [--min-word-msgs 2] [--min-pair-count 2]
"""

import argparse
import email
import hashlib
import html
import json
import mailbox
import os
import re
import sys
import zipfile
from collections import Counter, defaultdict
from datetime import date
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BASE_DICT_PATH = ROOT / "Core" / "Resources" / "english-frequency.txt"

STOP_JUNK = {
    "http", "https", "www", "com", "org", "net", "edu", "gov", "html", "htm",
    "nbsp", "amp", "quot", "mailto", "cid", "utf", "iso", "pdf", "jpg", "jpeg",
    "png", "gif", "heic", "mov", "mp4", "doc", "docx", "xls", "xlsx", "csv",
    "zip", "img", "div", "span", "href", "src", "style", "font", "charset",
    "content", "type", "text", "plain", "multipart", "boundary", "base64",
    "fwd", "fw", "re", "cc", "bcc", "utc", "cdt", "cst", "edt", "est", "gmt",
    "sent", "iphone", "ipad", "icloud", "gmail", "fastmail", "yahoo", "outlook",
    "unsubscribe", "view", "browser", "privacy", "policy",
    "filecite", "turn0search", "turn0file", "agentmessage", "usermessage",
    "syntaxerror", "gunicorn", "phpmyadmin", "cjs", "jsx", "tsx", "json", "yaml",
    "yml", "stdout", "stderr", "localhost", "joelnickerson", "nebudchanezzar",
    "retratrutide", "outstnd", "valueadd",
}

ALLOWED_TWO_LETTER = {
    "vs", "tv", "oz", "mg", "ft", "dr", "tx", "ai", "ui", "nt", "ot", "ph",
    "gm", "ex", "ok", "pm", "am", "id", "io", "ac", "dc", "nh", "bc", "ad",
}

QUOTE_CUTOFF_PATTERNS = [
    re.compile(r"^\s*On .+wrote:\s*$", re.IGNORECASE),
    re.compile(r"^\s*On (Mon|Tue|Wed|Thu|Fri|Sat|Sun),\s+[A-Z][a-z]{2}\s+\d{1,2},\s+\d{4}\b"),
    re.compile(r"^\s*-{2,}\s*(Original Message|Forwarded message)\s*-{2,}", re.IGNORECASE),
    re.compile(r"^\s*Begin forwarded message:\s*$", re.IGNORECASE),
    re.compile(r"^\s*From:\s+.+$"),
    re.compile(r"^\s*Sent from my (iPhone|iPad|Mobile|Android)", re.IGNORECASE),
    re.compile(r"^\s*Get Outlook for ", re.IGNORECASE),
    re.compile(r"^\s*_{5,}\s*$"),
    re.compile(r"^\s*-{5,}\s*$"),
]

URL_RE = re.compile(
    r"https?://\S+|www\.\S+|\S+@\S+\.\S+"
    r"|\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b"
    r"|(?:~|/|\./)[A-Za-z0-9._/~-]+"
    r"|\b[A-Za-z0-9_-]+\.(?:py|js|ts|jsx|tsx|cjs|mjs|json|jsonl|md|txt|swift|html|css|sh|csv|pdf|zip|mbox|eml)\b",
    re.IGNORECASE,
)
CODE_FENCE_RE = re.compile(r"```.*?```", re.DOTALL)
INLINE_CODE_RE = re.compile(r"`[^`\n]+`")
TAG_RE = re.compile(r"<[^>]+>")
SENTENCE_SPLIT_RE = re.compile(r"[.!?\n\r;:()\[\]{}\"]+")
WORD_RE = re.compile(r"[A-Za-z](?:[A-Za-z'’]*[A-Za-z])?")


def load_base_dictionary() -> dict[str, int]:
    words: dict[str, int] = {}
    with open(BASE_DICT_PATH, "r", encoding="utf-8") as fh:
        for line in fh:
            parts = line.split()
            if len(parts) >= 2:
                try:
                    freq = int(parts[1])
                except ValueError:
                    continue
                key = parts[0].lstrip("\ufeff").lower().replace("’", "'")
                words[key] = max(words.get(key, 0), freq)
    return words


def is_likely_common_typo(word: str, base_dict: dict[str, int]) -> bool:
    """Reject lowercase words that are 1 edit away from a very common English word."""
    if not word.islower() or len(word) < 3 or len(word) > 16:
        return False
    alphabet = "abcdefghijklmnopqrstuvwxyz'"
    threshold = 15_000_000
    # Deletions, swaps, replacements
    for i in range(len(word)):
        cand = word[:i] + word[i + 1:]
        if base_dict.get(cand, 0) >= threshold:
            return True
        if i + 1 < len(word):
            swapped = word[:i] + word[i + 1] + word[i] + word[i + 2:]
            if base_dict.get(swapped, 0) >= threshold:
                return True
        for ch in alphabet:
            if ch != word[i]:
                rep = word[:i] + ch + word[i + 1:]
                if base_dict.get(rep, 0) >= threshold:
                    return True
    # Insertions
    for i in range(len(word) + 1):
        for ch in alphabet:
            ins = word[:i] + ch + word[i:]
            if base_dict.get(ins, 0) >= threshold:
                return True
    return False


def clean_chat_prompt(text: str) -> str:
    if not isinstance(text, str):
        return ""
    stripped = text.strip()
    if not stripped or len(stripped) > 1200:
        return ""
    # Skip pasted markdown docs, JSON, XML, or system/automation instructions
    if stripped.startswith(("{", "[", "<", "```", "# ", "---")):
        return ""
    stripped = CODE_FENCE_RE.sub(" ", stripped)
    stripped = INLINE_CODE_RE.sub(" ", stripped)
    return strip_quoted_and_signatures(stripped)


def extract_human_messages_from_json(obj) -> list[str]:
    out: list[str] = []

    def walk(node):
        if isinstance(node, list):
            for item in node:
                walk(item)
        elif isinstance(node, dict):
            # Claude export conversation: chat_messages[].sender == "human"
            if "chat_messages" in node and isinstance(node["chat_messages"], list):
                for m in node["chat_messages"]:
                    if isinstance(m, dict) and m.get("sender") == "human":
                        txt = m.get("text")
                        if isinstance(txt, str) and txt.strip():
                            out.append(txt)
                return
            # ChatGPT/Codex turns: messages[].role == "user"
            if "role" in node and node.get("role") == "user" and isinstance(node.get("text"), str):
                out.append(node["text"])
                return
            for v in node.values():
                if isinstance(v, (dict, list)):
                    walk(v)

    walk(obj)
    return [cleaned for raw in out if (cleaned := clean_chat_prompt(raw))]


def strip_quoted_and_signatures(text: str) -> str:
    text = html.unescape(text)
    if "<html" in text.lower() or "<div" in text.lower() or "<p>" in text.lower():
        text = re.sub(r"(?is)<(script|style).*?>.*?</\1>", " ", text)
        text = re.sub(r"(?i)<br\s*/?>", "\n", text)
        text = re.sub(r"(?i)</(p|div|li|tr)>", "\n", text)
        text = TAG_RE.sub(" ", text)

    lines = []
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if any(pat.match(line) for pat in QUOTE_CUTOFF_PATTERNS):
            break
        if line.startswith(">"):
            continue
        if line == "--":
            break
        lines.append(line)
    return "\n".join(lines)


def extract_email_body(msg: email.message.Message) -> str:
    if msg.is_multipart():
        plain_parts = []
        html_parts = []
        for part in msg.walk():
            if part.get_content_disposition() == "attachment":
                continue
            ctype = part.get_content_type()
            payload = part.get_payload(decode=True)
            if not payload:
                continue
            charset = part.get_content_charset() or "utf-8"
            try:
                decoded = payload.decode(charset, errors="replace")
            except LookupError:
                decoded = payload.decode("utf-8", errors="replace")
            if ctype == "text/plain":
                plain_parts.append(decoded)
            elif ctype == "text/html":
                html_parts.append(decoded)
        return "\n".join(plain_parts) if plain_parts else "\n".join(html_parts)
    payload = msg.get_payload(decode=True)
    if not payload:
        return ""
    charset = msg.get_content_charset() or "utf-8"
    try:
        return payload.decode(charset, errors="replace")
    except LookupError:
        return payload.decode("utf-8", errors="replace")


AUTO_MAIL_SUBJECT_PREFIXES = (
    "accepted:", "declined:", "tentative:", "invitation:", "updated invitation:",
    "canceled event:", "cancelled event:",
)

AUTO_MAIL_BODY_MARKERS = (
    "you are receiving this email at the account",
    "has accepted this invitation",
    "has declined this invitation",
    "has tentatively accepted this invitation",
    "this event has been updated",
)


def is_automated_message(subject: str, body: str) -> bool:
    s = subject.strip().lower()
    if s.startswith(AUTO_MAIL_SUBJECT_PREFIXES):
        return True
    b = body.lower()
    return any(marker in b for marker in AUTO_MAIL_BODY_MARKERS)


def read_messages(path: Path) -> list[str]:
    suffix = path.suffix.lower()
    if suffix == ".zip":
        out = []
        try:
            with zipfile.ZipFile(path) as zf:
                for name in zf.namelist():
                    if name.endswith(".json"):
                        data = json.loads(zf.read(name).decode("utf-8", errors="replace"))
                        out.extend(extract_human_messages_from_json(data))
        except Exception:
            return []
        return out
    if suffix == ".json":
        try:
            data = json.loads(path.read_text(encoding="utf-8", errors="replace"))
        except Exception:
            return []
        return extract_human_messages_from_json(data)
    if suffix == ".mbox":
        box = mailbox.mbox(str(path))
        out = []
        for msg in box:
            subj = str(msg.get("Subject", "") or "")
            body = extract_email_body(msg)
            if is_automated_message(subj, body):
                continue
            out.append(strip_quoted_and_signatures(body))
        return out
    if suffix == ".eml":
        with open(path, "rb") as fh:
            msg = email.message_from_binary_file(fh)
        subj = str(msg.get("Subject", "") or "")
        body = extract_email_body(msg)
        if is_automated_message(subj, body):
            return []
        return [strip_quoted_and_signatures(body)]

    raw = path.read_text(encoding="utf-8", errors="replace")
    if "--- Message " in raw:
        chunks = re.split(r"^--- Message \d+ ---\s*$", raw, flags=re.MULTILINE)
        messages = []
        for chunk in chunks[1:]:
            # Gmail CLI dump has header lines, then a "---" separator line, then body
            parts = re.split(r"^---\s*$", chunk, maxsplit=1, flags=re.MULTILINE)
            headers = parts[0] if len(parts) == 2 else ""
            body = parts[1] if len(parts) == 2 else chunk
            subj_match = re.search(r"^Subject:\s*(.*)$", headers, flags=re.MULTILINE)
            subj = subj_match.group(1) if subj_match else ""
            if is_automated_message(subj, body):
                continue
            messages.append(strip_quoted_and_signatures(body))
        return messages

    return [strip_quoted_and_signatures(raw)]


def valid_personal_word(word: str) -> bool:
    norm = word.lower().replace("’", "'")
    if len(norm) < 2 or len(norm) > 28:
        return False
    if len(norm) == 2 and norm not in ALLOWED_TWO_LETTER:
        return False
    if norm in STOP_JUNK:
        return False
    if norm.startswith("'") or norm.endswith("'"):
        return False
    if "''" in norm:
        return False
    if re.search(r"(.)\1{3,}", norm):
        return False
    # Skip camelCase code identifiers (except common terms like pH, iOS, macOS, iPhone, iPad, eBay)
    if word[0].islower() and any(c.isupper() for c in word[1:]) and norm not in {"ph", "ios", "macos", "iphone", "ipad", "ebay"}:
        return False
    # Skip long ALL-CAPS tokens (likely codes/IDs/headers)
    if word.isupper() and len(word) > 6:
        return False
    return True


def build_seed(inputs: list[Path], min_word_msgs: int, min_pair_count: int, max_words: int, max_pairs: int) -> dict:
    base_dict = load_base_dictionary()
    seen_hashes = set()
    messages: list[str] = []

    for inp in inputs:
        if inp.is_dir():
            for child in sorted(inp.rglob("*")):
                if child.is_file() and child.suffix.lower() in {".mbox", ".eml", ".txt", ".md", ".json", ".zip"}:
                    for body in read_messages(child):
                        clean = body.strip()
                        if not clean:
                            continue
                        h = hashlib.sha256(clean.encode("utf-8")).hexdigest()
                        if h not in seen_hashes:
                            seen_hashes.add(h)
                            messages.append(clean)
        else:
            for body in read_messages(inp):
                clean = body.strip()
                if not clean:
                    continue
                h = hashlib.sha256(clean.encode("utf-8")).hexdigest()
                if h not in seen_hashes:
                    seen_hashes.add(h)
                    messages.append(clean)

    word_total = Counter()
    word_msg_count = Counter()
    word_casings: dict[str, Counter] = defaultdict(Counter)
    pair_counts = Counter()

    for body in messages:
        cleaned = URL_RE.sub(" ", body)
        msg_unknowns = set()
        for segment in SENTENCE_SPLIT_RE.split(cleaned):
            tokens = WORD_RE.findall(segment)
            norm_tokens = []
            for tok in tokens:
                norm = tok.lower().replace("’", "'")
                if len(norm) > 48:
                    continue
                norm_tokens.append((tok, norm))
                if norm not in base_dict and valid_personal_word(tok):
                    word_total[norm] += 1
                    word_casings[norm][tok.replace("’", "'")] += 1
                    msg_unknowns.add(norm)
            for (_, prev_norm), (_, next_norm) in zip(norm_tokens, norm_tokens[1:]):
                if len(prev_norm) >= 1 and len(next_norm) >= 1:
                    pair_counts[(prev_norm, next_norm)] += 1
        for norm in msg_unknowns:
            word_msg_count[norm] += 1

    # Select clean personal words appearing in >= min_word_msgs distinct messages (or >= min_word_msgs + 2 total)
    ranked_words = []
    for norm, total in word_total.items():
        if word_msg_count[norm] >= min_word_msgs or total >= max(4, min_word_msgs + 2):
            preferred = word_casings[norm].most_common(1)[0][0]
            if is_likely_common_typo(preferred, base_dict):
                continue
            ranked_words.append((word_msg_count[norm], total, preferred, norm))
    ranked_words.sort(key=lambda item: (-item[0], -item[1], item[3]))
    selected_words = [item[2] for item in ranked_words[:max_words]]
    accepted_vocab = set(base_dict.keys()) | {item[3] for item in ranked_words[:max_words]}

    # Select top 3 pairs per preceding word where both words are in accepted_vocab
    by_prev: dict[str, list[tuple[int, str]]] = defaultdict(list)
    for (prev, nxt), count in pair_counts.items():
        if count < min_pair_count:
            continue
        if prev not in accepted_vocab or nxt not in accepted_vocab:
            continue
        if prev in STOP_JUNK or nxt in STOP_JUNK:
            continue
        by_prev[prev].append((count, nxt))

    candidate_pairs = []
    for prev, items in by_prev.items():
        items.sort(key=lambda x: (-x[0], x[1]))
        for count, nxt in items[:3]:
            candidate_pairs.append((count, prev, nxt))
    candidate_pairs.sort(key=lambda x: (-x[0], x[1], x[2]))
    selected_pairs = [
        {"previous": prev, "word": nxt, "count": min(count, 100)}
        for count, prev, nxt in candidate_pairs[:max_pairs]
    ]

    digest = hashlib.sha256(
        json.dumps({"words": selected_words, "pairs": selected_pairs}, sort_keys=True).encode("utf-8")
    ).hexdigest()[:8]

    return {
        "stats": {
            "messages": len(messages),
            "personal_words": len(selected_words),
            "word_pairs": len(selected_pairs),
        },
        "seed": {
            "version": f"seed-{date.today().isoformat()}-{digest}",
            "words": selected_words,
            "pairs": selected_pairs,
        },
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Build gitignored LocalPersonalSeed.json for JBoard")
    parser.add_argument("inputs", nargs="+", type=Path, help="Input .mbox, .eml, .txt files or directories")
    parser.add_argument("--out", type=Path, default=ROOT / "LocalPersonalSeed.json")
    parser.add_argument("--min-word-msgs", type=int, default=2)
    parser.add_argument("--min-pair-count", type=int, default=2)
    parser.add_argument("--max-words", type=int, default=300)
    parser.add_argument("--max-pairs", type=int, default=800)
    args = parser.parse_args()

    result = build_seed(args.inputs, args.min_word_msgs, args.min_pair_count, args.max_words, args.max_pairs)
    args.out.write_text(json.dumps(result["seed"], indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    stats = result["stats"]
    print(f"Processed {stats['messages']} unique messages -> {args.out}")
    print(f"Personal words: {stats['personal_words']} | Word pairs: {stats['word_pairs']} | Version: {result['seed']['version']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
