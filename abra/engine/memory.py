"""Personal correction memory (`~/.abra/memory.db`).

Stores learned `(heard -> corrected)` phrase pairs discovered from:
- `user_edit`: passive edits observed after a paste in Temple (Signal A);
  staged until recurring at least `MIN_USER_EDIT_COUNT` times
- `teacher_approved`: shadow-teacher diffs confirmed via `abra-review` / Review (Signal B)
- `manual`: explicitly edited corrections from History, Review, or manual entry

Unlike regex dictionary rules, memory entries are retrieved dynamically as
context hints for the Repair Pass — so `"cloud" -> "Claude"` can be applied
*in context* without corrupting legitimate uses of `"cloud"`.
"""

from __future__ import annotations

import difflib
import os
import re
import sqlite3
import threading
import time
from dataclasses import asdict, dataclass
from pathlib import Path

from .config import MemoryConfig

SCHEMA = """
CREATE TABLE IF NOT EXISTS corrections (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    heard         TEXT NOT NULL,
    corrected     TEXT NOT NULL,
    context_hint  TEXT NOT NULL DEFAULT '',
    source        TEXT NOT NULL,
    count         INTEGER NOT NULL DEFAULT 1,
    manual_count  INTEGER NOT NULL DEFAULT 0,
    teacher_count INTEGER NOT NULL DEFAULT 0,
    created_at    TEXT NOT NULL,
    last_seen_at  TEXT NOT NULL,
    UNIQUE(heard, corrected, context_hint)
);
CREATE INDEX IF NOT EXISTS idx_corrections_heard ON corrections(lower(heard));
CREATE TABLE IF NOT EXISTS contributions (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    decision_id   TEXT NOT NULL,
    correction_id INTEGER NOT NULL REFERENCES corrections(id) ON DELETE CASCADE,
    source        TEXT NOT NULL DEFAULT ''
);
CREATE INDEX IF NOT EXISTS idx_contributions_decision ON contributions(decision_id);
CREATE INDEX IF NOT EXISTS idx_contributions_correction ON contributions(correction_id);
"""

# Unicode-aware word tokenization so non-ASCII scripts (e.g. Cyrillic in
# TinyASR's en-ru-uk model) are always counted by span and similarity checks.
_WORD_RE = re.compile(r"[\w'-]+", re.UNICODE)
_SENTENCE_END_RE = re.compile(r"[.!?\n]\s*$")
_QUOTE_TRANSLATE = str.maketrans({"\u2019": "'", "\u2018": "'", "\u02bc": "'"})
_FILLERS = {"um", "uh", "uhh", "umm", "like", "you", "know"}
_DIGIT_WORDS = {
    "0": "zero", "1": "one", "2": "two", "3": "three", "4": "four",
    "5": "five", "6": "six", "7": "seven", "8": "eight", "9": "nine",
}
_STOPWORDS = {
    "a", "an", "the", "and", "or", "but", "in", "on", "at", "to", "for", "of",
    "with", "by", "from", "as", "is", "am", "are", "was", "were", "be", "been",
    "being", "it", "its", "this", "that", "these", "those", "them", "they",
    "we", "you", "he", "she", "i", "my", "your", "our", "their", "me", "him",
    "her", "us", "not", "no", "so", "if", "then", "than", "too", "very",
    "just", "all", "any", "some", "more", "most", "can", "could", "will",
    "would", "should", "may", "might", "do", "does", "did", "have", "has",
    "had", "about", "into", "over", "after", "before", "up", "down", "out",
    "off", "here", "there", "when", "where", "why", "how", "what", "which",
    "who", "whom", "whose", "also", "only", "even", "still", "now", "well",
    "really", "actually", "like",
}
_POLARITY_PAIRS = {
    frozenset(pair)
    for pair in (
        ("good", "bad"), ("yes", "no"), ("true", "false"), ("on", "off"),
        ("in", "out"), ("up", "down"), ("more", "less"), ("start", "stop"),
        ("add", "remove"), ("open", "close"), ("left", "right"), ("high", "low"),
        ("enable", "disable"), ("enabled", "disabled"), ("allow", "deny"),
        ("accept", "reject"), ("include", "exclude"), ("increase", "decrease"),
        ("before", "after"), ("first", "last"), ("old", "new"),
        ("same", "different"), ("always", "never"),
        ("can", "cannot"), ("can", "can't"), ("do", "don't"), ("will", "won't"),
        ("should", "shouldn't"), ("would", "wouldn't"), ("could", "couldn't"),
        ("is", "isn't"), ("are", "aren't"), ("was", "wasn't"), ("were", "weren't"),
        ("has", "hasn't"), ("have", "haven't"), ("did", "didn't"),
        ("does", "doesn't"),
    )
}
_NEGATION_WORDS = {"not", "no", "never", "cannot"}
_NEGATION_PREFIXES = ("un", "in", "im", "dis", "non")
_PHONETIC_DIGRAPHS = (
    ("ph", "f"), ("ck", "k"), ("qu", "kw"), ("x", "ks"), ("gh", ""),
    ("sh", "s"), ("ch", "k"), ("th", "t"), ("wh", "w"), ("wr", "r"),
    ("kn", "n"), ("gn", "n"), ("dg", "j"),
)
_PHONETIC_TRANSLATE = str.maketrans("bdcgqvwzjmr", "ptkkkffssnl")

# Minimum recurrence before passive Signal A (`user_edit`) entries are injected
# as Live Repair hints. Explicit (`manual`) and `teacher_approved` entries activate
# immediately on count >= 1.
MIN_USER_EDIT_COUNT = 2


def _iso_now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime())


def _normalize_quotes(text: str) -> str:
    return text.translate(_QUOTE_TRANSLATE)


def _effective_source(manual_count: int, teacher_count: int) -> str:
    if manual_count > 0:
        return "manual"
    if teacher_count > 0:
        return "teacher_approved"
    return "user_edit"


@dataclass(frozen=True)
class Correction:
    id: int
    heard: str
    corrected: str
    context_hint: str
    source: str
    count: int
    last_seen_at: str

    def to_dict(self) -> dict:
        return asdict(self)


def normalize_words(text: str) -> list[str]:
    return [w.lower() for w in _WORD_RE.findall(_normalize_quotes(text))]


def similarity_ratio(a: str, b: str) -> float:
    wa, wb = normalize_words(a), normalize_words(b)
    if not wa and not wb:
        return 1.0
    if not wa or not wb:
        return 0.0
    return difflib.SequenceMatcher(None, wa, wb).ratio()


def _has_non_ascii_letters(text: str) -> bool:
    return any(ord(ch) > 127 and ch.isalpha() for ch in text)


def _normalize_phonetic_raw(text: str) -> str:
    tokens = _WORD_RE.findall(_normalize_quotes(text).lower())
    expanded = [_DIGIT_WORDS.get(t, t) for t in tokens]
    s = "".join(re.sub(r"[^a-z0-9]", "", t) for t in expanded)
    for src, dst in _PHONETIC_DIGRAPHS:
        s = s.replace(src, dst)
    return s.translate(_PHONETIC_TRANSLATE)


def _phonetic_key(text: str) -> str:
    s = _normalize_phonetic_raw(text)
    s = re.sub(r"[aeiouy]+", "a", s)
    return re.sub(r"(.)\1+", r"\1", s)


def _consonant_skeleton(text: str) -> str:
    s = _normalize_phonetic_raw(text)
    if not s:
        return ""
    head = s[0] if s[0] in "aeiouy" else ""
    body = re.sub(r"[aeiouy]+", "", s)
    return re.sub(r"(.)\1+", r"\1", head + body)


def phonetic_similarity(a: str, b: str) -> float:
    """Estimate acoustic/phonetic similarity in [0, 1] using pure stdlib rules.

    Conservative on non-ASCII scripts: cross-script pairs (e.g. ASCII -> Cyrillic)
    score 0.0, and same-script non-ASCII pairs use direct Unicode character similarity.
    """
    a = _normalize_quotes(a)
    b = _normalize_quotes(b)
    a_non_ascii = _has_non_ascii_letters(a)
    b_non_ascii = _has_non_ascii_letters(b)
    if a_non_ascii or b_non_ascii:
        if a_non_ascii != b_non_ascii:
            return 0.0
        sa = "".join(_WORD_RE.findall(a.lower()))
        sb = "".join(_WORD_RE.findall(b.lower()))
        if not sa or not sb:
            return 0.0
        return difflib.SequenceMatcher(None, sa, sb).ratio()

    pa, pb = _phonetic_key(a), _phonetic_key(b)
    if not pa or not pb:
        return 0.0
    sim_full = difflib.SequenceMatcher(None, pa, pb).ratio()
    ca, cb = _consonant_skeleton(a), _consonant_skeleton(b)
    sim_cons = difflib.SequenceMatcher(None, ca, cb).ratio() if (ca and cb) else 0.0

    la = re.sub(r"[^a-z0-9]", "", a.lower())
    lb = re.sub(r"[^a-z0-9]", "", b.lower())
    shorter, longer = (la, lb) if len(la) <= len(lb) else (lb, la)
    contain = 0.0
    if len(shorter) >= 4 and (longer.endswith(shorter) or longer.startswith(shorter)):
        if len(shorter) / max(1, len(longer)) >= 0.45:
            contain = 0.75
    return max(sim_full, 0.9 * sim_cons, contain)


def _is_polarity_or_negation_flip(h_low: list[str], c_low: list[str]) -> bool:
    # Check antonym and negation-prefix flips across all tokens in the span
    # (catches multi-word replacements like "enable logging" -> "disable logs").
    for a in h_low:
        for b in c_low:
            if a == b:
                continue
            if frozenset((a, b)) in _POLARITY_PAIRS:
                return True
            shorter, longer = (a, b) if len(a) <= len(b) else (b, a)
            if len(shorter) >= 3:
                for pref in _NEGATION_PREFIXES:
                    if longer == pref + shorter:
                        return True
    # Reject negation insertion/deletion in a short span (e.g. "do" <-> "don't",
    # "can" <-> "cannot", "do" <-> "do not").
    h_has_neg = any(t in _NEGATION_WORDS or t.endswith("n't") for t in h_low)
    c_has_neg = any(t in _NEGATION_WORDS or t.endswith("n't") for t in c_low)
    if h_has_neg != c_has_neg:
        return True
    return False


def is_plausible_asr_pair(heard: str, corrected: str, *, max_span_words: int = 3) -> bool:
    """Return True if `(heard -> corrected)` looks like a genuine speech-recognition mishear.

    Filters out human prose rewrites (`suits -> works`, `the audio file -> both`),
    polarity/negation flips (`good -> bad`, `unsafe -> safe`, `don't -> do`,
    `enable logging -> disable logs`, `cannot -> can`), function-word swaps
    (`from -> as`, `them -> that`), bare stopword triggers (`and -> send`,
    `can -> Cancel`), and unrelated edit typos (`hand -> fingure`) while keeping
    real phonetic mishears (`clot -> Claude`, `socks -> docs`, `class -> sightglass`,
    `Tool -> 2`, `US -> ios`, `tempo -> Temple`).
    """
    heard_norm = _normalize_quotes(heard)
    corrected_norm = _normalize_quotes(corrected)
    h_toks = _WORD_RE.findall(heard_norm)
    c_toks = _WORD_RE.findall(corrected_norm)
    if not h_toks or not c_toks:
        return False
    if len(h_toks) > max_span_words or len(c_toks) > max_span_words:
        return False

    h_low = [t.lower() for t in h_toks]
    c_low = [t.lower() for t in c_toks]
    if h_low == c_low:
        return heard_norm.strip() != corrected_norm.strip()
    if all(t in _FILLERS for t in h_low) and all(t in _FILLERS for t in c_low):
        return False
    if all(t in _STOPWORDS for t in h_low) and all(t in _STOPWORDS for t in c_low):
        return False
    if _is_polarity_or_negation_flip(h_low, c_low):
        return False

    # Never let a common lowercase stopword (e.g. "and" -> "send", "can" -> "Cancel",
    # "is" -> "before was") become a global replacement hint unless the heard token
    # was an ALL-CAPS acronym ("US" -> "ios") or the target is an acronym/camelCase/identifier.
    if len(h_low) == 1 and h_low[0] in _STOPWORDS:
        heard_acronym = h_toks[0].isupper() and len(h_toks[0]) >= 2
        target_special = any(
            (t.isupper() and len(t) >= 2)
            or any(ch.isupper() for ch in t[1:])
            or ("_" in t)
            or ("-" in t)
            for t in c_toks
        )
        if not (heard_acronym or target_special):
            return False

    sim = phonetic_similarity(heard_norm, corrected_norm)
    if abs(len(h_toks) - len(c_toks)) > 1:
        return sim >= 0.72
    return sim >= 0.62


def _is_meaningful_casing_change(heard: str, corrected: str, *, at_sentence_start: bool) -> bool:
    if heard == corrected or heard.lower() != corrected.lower():
        return False
    # Ignore ordinary sentence-boundary capitalization in both directions
    # ("hello" -> "Hello" or "Please" -> "please" at index 0 or after . ! ? \n).
    if at_sentence_start and (
        (heard.islower() and corrected.istitle())
        or (heard.istitle() and corrected.islower())
    ):
        return False
    return True


def _tokenize_with_sentence_starts(text: str) -> tuple[list[str], list[bool]]:
    norm = _normalize_quotes(text)
    tokens: list[str] = []
    starts: list[bool] = []
    for idx, m in enumerate(_WORD_RE.finditer(norm)):
        tokens.append(m.group(0))
        if idx == 0:
            starts.append(True)
        else:
            prefix = norm[: m.start()]
            starts.append(bool(_SENTENCE_END_RE.search(prefix)))
    return tokens, starts


def extract_diff_pairs(before: str, after: str, *, max_span_words: int = 3) -> list[tuple[str, str]]:
    """Extract clean, phonetically plausible `(heard, corrected)` pairs from an edited transcript.

    Handles single-word utterances directly (before the whole-sentence similarity
    threshold), inspects aligned equal tokens for meaningful capitalization fixes
    (e.g. `api -> API`, mid-sentence `temple -> Temple`, ignoring sentence-boundary
    casing flips in either direction), and filters compact substitutions through
    `is_plausible_asr_pair()`.
    """
    orig_tokens, orig_starts = _tokenize_with_sentence_starts(before)
    edit_tokens, edit_starts = _tokenize_with_sentence_starts(after)
    if not orig_tokens or not edit_tokens:
        return []

    # Single-word utterances (e.g. "clot" -> "Claude", "Tool" -> "2", "api" -> "API"):
    # word-level SequenceMatcher ratio is 0.0 for valid single-word fixes.
    if len(orig_tokens) == 1 and len(edit_tokens) == 1:
        h, c = orig_tokens[0], edit_tokens[0]
        if h.lower() == c.lower():
            return [(h, c)] if _is_meaningful_casing_change(h, c, at_sentence_start=True) else []
        return [(h, c)] if is_plausible_asr_pair(h, c, max_span_words=max_span_words) else []

    sm = difflib.SequenceMatcher(
        None,
        [t.lower() for t in orig_tokens],
        [t.lower() for t in edit_tokens],
    )
    if sm.ratio() < 0.45:
        return []

    pairs: list[tuple[str, str]] = []
    seen: set[tuple[str, str]] = set()
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag == "equal":
            for offset in range(i2 - i1):
                h = orig_tokens[i1 + offset]
                c = edit_tokens[j1 + offset]
                at_start = orig_starts[i1 + offset] or edit_starts[j1 + offset]
                if _is_meaningful_casing_change(h, c, at_sentence_start=at_start):
                    key = (h.lower(), c)
                    if key not in seen:
                        seen.add(key)
                        pairs.append((h, c))
            continue
        if tag != "replace":
            continue
        if (i2 - i1) > max_span_words or (j2 - j1) > max_span_words:
            continue
        heard = " ".join(orig_tokens[i1:i2]).strip()
        corrected = " ".join(edit_tokens[j1:j2]).strip()
        if not heard or not corrected:
            continue
        if heard.lower() == corrected.lower():
            at_start = orig_starts[i1] or edit_starts[j1]
            if not _is_meaningful_casing_change(heard, corrected, at_sentence_start=at_start):
                continue
        if not is_plausible_asr_pair(heard, corrected, max_span_words=max_span_words):
            continue
        key = (heard.lower(), corrected)
        if key not in seen:
            seen.add(key)
            pairs.append((heard, corrected))
    return pairs


def _contains_token_sequence(haystack: list[str], needle: list[str]) -> bool:
    if not needle or len(needle) > len(haystack):
        return False
    n = len(needle)
    return any(haystack[i : i + n] == needle for i in range(len(haystack) - n + 1))


class CorrectionMemory:
    """SQLite-backed personal correction memory."""

    def __init__(self, db_path: Path):
        self.db_path = db_path
        db_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        # Only tighten directory permissions on Abra's own ~/.abra home, never arbitrary user dirs.
        if db_path.parent.name == ".abra":
            try:
                os.chmod(db_path.parent, 0o700)
            except OSError:
                pass
        if not db_path.exists():
            fd = os.open(db_path, os.O_CREAT | os.O_RDWR, 0o600)
            os.close(fd)
        self._lock = threading.Lock()
        self._db = sqlite3.connect(db_path, check_same_thread=False)
        self._db.execute("PRAGMA foreign_keys=ON")
        self._db.execute("PRAGMA journal_mode=WAL")
        self._db.executescript(SCHEMA)
        self._migrate()
        self._db.commit()
        for suffix in ("", "-wal", "-shm"):
            p = Path(f"{db_path}{suffix}")
            if p.exists():
                try:
                    os.chmod(p, 0o600)
                except OSError:
                    pass

    def _migrate(self) -> None:
        contrib_cols = {r[1] for r in self._db.execute("PRAGMA table_info(contributions)")}
        if "source" not in contrib_cols:
            self._db.execute("ALTER TABLE contributions ADD COLUMN source TEXT NOT NULL DEFAULT ''")
        # Legacy v0.3.x contributions had no source column and came from Review
        # decisions; backfill their source from the parent correction row.
        self._db.execute(
            """
            UPDATE contributions
            SET source = COALESCE(
                (SELECT c.source FROM corrections c WHERE c.id = contributions.correction_id),
                'teacher_approved'
            )
            WHERE source = ''
            """
        )

        corr_cols = {r[1] for r in self._db.execute("PRAGMA table_info(corrections)")}
        if "manual_count" not in corr_cols:
            self._db.execute("ALTER TABLE corrections ADD COLUMN manual_count INTEGER NOT NULL DEFAULT 0")
            # Derive from tracked contributions when present (at least 1, never
            # exceeding total count) so passive observations aren't inflated into manual_count.
            self._db.execute(
                """
                UPDATE corrections
                SET manual_count = MIN(
                    count,
                    MAX(1, (SELECT COUNT(*) FROM contributions WHERE correction_id = corrections.id AND source = 'manual'))
                )
                WHERE source = 'manual'
                """
            )
        if "teacher_count" not in corr_cols:
            self._db.execute("ALTER TABLE corrections ADD COLUMN teacher_count INTEGER NOT NULL DEFAULT 0")
            self._db.execute(
                """
                UPDATE corrections
                SET teacher_count = MIN(
                    count,
                    MAX(1, (SELECT COUNT(*) FROM contributions WHERE correction_id = corrections.id AND source = 'teacher_approved'))
                )
                WHERE source = 'teacher_approved'
                """
            )

    def record(
        self,
        heard: str,
        corrected: str,
        *,
        context_hint: str = "",
        source: str = "user_edit",
        decision_id: str | None = None,
    ) -> None:
        heard = heard.strip()
        corrected = corrected.strip()
        context_hint = context_hint.strip()
        if not heard or not corrected or heard == corrected:
            return
        m_inc = 1 if source == "manual" else 0
        t_inc = 1 if source == "teacher_approved" else 0
        now = _iso_now()
        with self._lock:
            self._db.execute(
                """
                INSERT INTO corrections
                    (heard, corrected, context_hint, source, count, manual_count, teacher_count, created_at, last_seen_at)
                VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?)
                ON CONFLICT(heard, corrected, context_hint) DO UPDATE SET
                    count = count + 1,
                    manual_count = manual_count + excluded.manual_count,
                    teacher_count = teacher_count + excluded.teacher_count,
                    source = CASE
                        WHEN (manual_count + excluded.manual_count) > 0 THEN 'manual'
                        WHEN (teacher_count + excluded.teacher_count) > 0 THEN 'teacher_approved'
                        ELSE 'user_edit'
                    END,
                    last_seen_at = excluded.last_seen_at
                """,
                (heard, corrected, context_hint, source, m_inc, t_inc, now, now),
            )
            if decision_id:
                row = self._db.execute(
                    "SELECT id FROM corrections WHERE heard = ? AND corrected = ? AND context_hint = ?",
                    (heard, corrected, context_hint),
                ).fetchone()
                if row is not None:
                    self._db.execute(
                        "INSERT INTO contributions (decision_id, correction_id, source) VALUES (?, ?, ?)",
                        (decision_id, int(row[0]), source),
                    )
            self._db.commit()

    def promote_to_manual(
        self,
        heard: str,
        corrected: str,
        *,
        context_hint: str = "",
        decision_id: str | None = None,
        prior_decision_id: str | None = None,
    ) -> bool:
        """Promote this clip's contribution (or an unowned pure-legacy row) to `manual`.

        Contribution-aware and transactional:
        - If `decision_id` or `prior_decision_id` already owns a contribution for
          this row, upgrades that contribution in place (adjusting per-source
          counts 1:1) without attaching a duplicate contribution.
        - If neither owns a contribution, only claims a slot when the row is a
          pure unowned legacy `user_edit` (`owned_count < count` and
          `manual_count == 0` and `teacher_count == 0`); never steals
          observations owned by other clips, multi-clip pastes, or Review rows.
        """
        heard = heard.strip()
        corrected = corrected.strip()
        context_hint = context_hint.strip()
        did = (decision_id or "").strip()
        prior_did = (prior_decision_id or "").strip()
        if not heard or not corrected:
            return False
        with self._lock:
            row = self._db.execute(
                "SELECT id, count, manual_count, teacher_count FROM corrections"
                " WHERE heard = ? AND corrected = ? AND context_hint = ?",
                (heard, corrected, context_hint),
            ).fetchone()
            if row is None:
                return False
            cid, cnt, m_cnt, t_cnt = int(row[0]), int(row[1]), int(row[2]), int(row[3])

            candidate_dids = [d for d in (did, prior_did) if d]
            if candidate_dids:
                placeholders = ",".join("?" for _ in candidate_dids)
                existing = self._db.execute(
                    f"SELECT id, source FROM contributions WHERE correction_id = ? AND decision_id IN ({placeholders})",
                    (cid, *candidate_dids),
                ).fetchall()
                if existing:
                    promoted_any = False
                    for contrib_id, c_src in existing:
                        if c_src == "manual":
                            continue
                        if c_src == "teacher_approved":
                            t_cnt = max(0, t_cnt - 1)
                        m_cnt = min(cnt, m_cnt + 1)
                        self._db.execute(
                            "UPDATE contributions SET source = 'manual' WHERE id = ?",
                            (int(contrib_id),),
                        )
                        promoted_any = True
                    if promoted_any:
                        eff = _effective_source(m_cnt, t_cnt)
                        self._db.execute(
                            "UPDATE corrections SET manual_count = ?, teacher_count = ?, source = ? WHERE id = ?",
                            (m_cnt, t_cnt, eff, cid),
                        )
                        self._db.commit()
                    return promoted_any

                # Neither `did` nor `prior_did` owns a contribution: only adopt if
                # this row has an unowned pure-legacy `user_edit` slot.
                owned_row = self._db.execute(
                    "SELECT COUNT(*) FROM contributions WHERE correction_id = ?",
                    (cid,),
                ).fetchone()
                owned = int(owned_row[0]) if owned_row else 0
                if owned >= cnt or m_cnt > 0 or t_cnt > 0:
                    return False
                m_cnt = min(cnt, m_cnt + 1)
                eff = _effective_source(m_cnt, t_cnt)
                self._db.execute(
                    "INSERT INTO contributions (decision_id, correction_id, source) VALUES (?, ?, 'manual')",
                    (did or prior_did, cid),
                )
                self._db.execute(
                    "UPDATE corrections SET manual_count = ?, teacher_count = ?, source = ? WHERE id = ?",
                    (m_cnt, t_cnt, eff, cid),
                )
                self._db.commit()
                return True

            if m_cnt > 0 or t_cnt > 0:
                return False
            m_cnt = 1
            eff = _effective_source(m_cnt, t_cnt)
            self._db.execute(
                "UPDATE corrections SET manual_count = ?, source = ? WHERE id = ?",
                (m_cnt, eff, cid),
            )
            self._db.commit()
            return True

    def unrecord_legacy(
        self,
        heard: str,
        corrected: str,
        *,
        context_hint: str = "",
    ) -> bool:
        """Decrement one unowned pre-v0.4.0 legacy observation without touching owned clips.

        Only acts when `owned_count < count`, ensuring contributions owned by
        other clips, multi-clip pastes, or Review decisions are never touched.
        """
        heard = heard.strip()
        corrected = corrected.strip()
        context_hint = context_hint.strip()
        if not heard or not corrected:
            return False
        with self._lock:
            row = self._db.execute(
                "SELECT id, count, manual_count, teacher_count FROM corrections"
                " WHERE heard = ? AND corrected = ? AND context_hint = ?",
                (heard, corrected, context_hint),
            ).fetchone()
            if row is None:
                return False
            cid, cnt, m_cnt, t_cnt = int(row[0]), int(row[1]), int(row[2]), int(row[3])
            owned_row = self._db.execute(
                "SELECT COUNT(*) FROM contributions WHERE correction_id = ?",
                (cid,),
            ).fetchone()
            owned = int(owned_row[0]) if owned_row else 0
            if owned >= cnt:
                return False
            if cnt <= 1:
                self._db.execute("DELETE FROM corrections WHERE id = ?", (cid,))
            else:
                new_cnt = cnt - 1
                new_m = min(m_cnt, new_cnt)
                new_t = min(t_cnt, new_cnt - new_m)
                eff = _effective_source(new_m, new_t)
                self._db.execute(
                    "UPDATE corrections SET count = ?, manual_count = ?, teacher_count = ?, source = ? WHERE id = ?",
                    (new_cnt, new_m, new_t, eff, cid),
                )
            self._db.commit()
            return True

    def record_diff(
        self,
        before: str,
        after: str,
        *,
        context_hint: str = "",
        source: str = "user_edit",
        decision_id: str | None = None,
    ) -> list[tuple[str, str]]:
        pairs = extract_diff_pairs(before, after)
        for heard, corrected in pairs:
            self.record(
                heard,
                corrected,
                context_hint=context_hint,
                source=source,
                decision_id=decision_id,
            )
        return pairs

    def relevant(
        self,
        raw_text: str,
        *,
        project: str = "",
        limit: int = 12,
        min_user_edit_count: int = MIN_USER_EDIT_COUNT,
    ) -> list[Correction]:
        """Return the most relevant learned corrections for the current dictation.

        Defensive filtering at retrieval time:
        - Passive `user_edit` rows must recur at least `min_user_edit_count`
          times before being injected into Live Repair (`manual` and
          `teacher_approved` activate immediately at count >= 1).
        - Non-`manual` rows must still pass `is_plausible_asr_pair()` so legacy
          noisy rows never poison Live Repair even before pruning.
        - Matches contiguous token sequences (never substring-inside-a-word) and
          enforces case-sensitive matching for short/stopword ALL-CAPS acronyms
          such as `US -> ios`.
        """
        rows = self.list_all()
        if not rows:
            return []

        eligible: list[Correction] = []
        for c in rows:
            if c.source != "manual" and not is_plausible_asr_pair(c.heard, c.corrected):
                continue
            if c.source == "user_edit" and c.count < min_user_edit_count:
                continue
            eligible.append(c)
        if not eligible:
            return []

        raw_orig_tokens = _WORD_RE.findall(_normalize_quotes(raw_text))
        raw_low_tokens = [t.lower() for t in raw_orig_tokens]
        raw_low_set = set(raw_low_tokens)
        proj_low = Path(project).name.lower() if project else ""

        def score(c: Correction) -> tuple[int, int, int, str]:
            heard_orig = _WORD_RE.findall(_normalize_quotes(c.heard))
            heard_low = [t.lower() for t in heard_orig]
            if not heard_orig:
                return (0, 0, c.count, c.last_seen_at)

            # Case-sensitive exact-token match for short or stopword ALL-CAPS acronyms
            # (e.g. "US" -> "ios" must NOT match "us", "business", or "music").
            is_sensitive_acronym = (
                len(heard_orig) == 1
                and heard_orig[0].isupper()
                and (len(heard_orig[0]) <= 2 or heard_low[0] in _STOPWORDS)
            )
            if is_sensitive_acronym:
                exact_hit = 2 if heard_orig[0] in raw_orig_tokens else 0
                tok_hit = 0
            else:
                exact_hit = 2 if _contains_token_sequence(raw_low_tokens, heard_low) else 0
                # Multi-word partial token overlap excludes stopwords so common words
                # never trigger an unrelated phrase hint.
                content_heard = {t for t in heard_low if t not in _STOPWORDS and len(t) > 2}
                tok_hit = 1 if (not exact_hit and len(heard_low) > 1 and bool(content_heard & raw_low_set)) else 0

            proj_hit = 1 if (proj_low and proj_low in c.context_hint.lower()) else 0
            return (exact_hit + tok_hit, proj_hit, c.count, c.last_seen_at)

        # Short or ambiguous single-word triggers (e.g. "US", "2") require an actual
        # text match rather than firing on project name alone.
        def matches(c: Correction) -> bool:
            s = score(c)
            heard_low = normalize_words(c.heard)
            requires_text = len(heard_low) == 1 and (
                len(heard_low[0]) <= 2 or heard_low[0] in _STOPWORDS
            )
            if requires_text:
                return s[0] > 0
            return s[0] > 0 or s[1] > 0

        matched = [c for c in eligible if matches(c)]
        ranked = sorted(matched, key=score, reverse=True)
        return ranked[:limit]

    def prune_noisy(self) -> list[Correction]:
        """Delete non-manual memory entries that fail `is_plausible_asr_pair()`.

        Returns the list of removed `Correction` rows. Explicitly curated
        `manual` entries are never pruned automatically.
        """
        removed: list[Correction] = []
        with self._lock:
            cur = self._db.execute(
                "SELECT id, heard, corrected, context_hint, source, count, last_seen_at"
                " FROM corrections ORDER BY id ASC"
            )
            for row in cur.fetchall():
                c = Correction(*row)
                if c.source == "manual":
                    continue
                if not is_plausible_asr_pair(c.heard, c.corrected):
                    self._db.execute("DELETE FROM contributions WHERE correction_id = ?", (c.id,))
                    self._db.execute("DELETE FROM corrections WHERE id = ?", (c.id,))
                    removed.append(c)
            if removed:
                self._db.commit()
        return removed

    def list_all(self) -> list[Correction]:
        with self._lock:
            cur = self._db.execute(
                "SELECT id, heard, corrected, context_hint, source, count, last_seen_at"
                " FROM corrections ORDER BY count DESC, last_seen_at DESC"
            )
            return [Correction(*r) for r in cur.fetchall()]

    def count(self) -> int:
        with self._lock:
            row = self._db.execute("SELECT COUNT(*) FROM corrections").fetchone()
            return int(row[0]) if row else 0

    def unrecord(
        self,
        heard: str,
        corrected: str,
        *,
        context_hint: str = "",
        source: str | None = None,
    ) -> None:
        """Decrement (or delete when count reaches 0) a prior correction pair."""
        heard = heard.strip()
        corrected = corrected.strip()
        context_hint = context_hint.strip()
        if not heard or not corrected:
            return
        with self._lock:
            row = self._db.execute(
                "SELECT id, count, manual_count, teacher_count FROM corrections"
                " WHERE heard = ? AND corrected = ? AND context_hint = ?",
                (heard, corrected, context_hint),
            ).fetchone()
            if row is None:
                return
            cid, cnt, m_cnt, t_cnt = int(row[0]), int(row[1]), int(row[2]), int(row[3])
            if cnt <= 1:
                self._db.execute("DELETE FROM corrections WHERE id = ?", (cid,))
            else:
                new_m = max(0, m_cnt - (1 if source == "manual" else 0))
                new_t = max(0, t_cnt - (1 if source == "teacher_approved" else 0))
                new_cnt = cnt - 1
                new_m = min(new_m, new_cnt)
                new_t = min(new_t, new_cnt - new_m)
                eff = _effective_source(new_m, new_t)
                self._db.execute(
                    "UPDATE corrections SET count = ?, manual_count = ?, teacher_count = ?, source = ? WHERE id = ?",
                    (new_cnt, new_m, new_t, eff, cid),
                )
            self._db.commit()

    def undo_decision(self, decision_id: str) -> int:
        """Reverse only the memory contributions recorded by `decision_id`.

        Restores per-source counts and recomputes the effective `source` so
        undoing a Review approval or manual edit never leaves a passive
        `user_edit` falsely promoted.
        """
        undone, _ = self.undo_decision_with_pairs(decision_id)
        return undone

    def undo_decision_with_pairs(self, decision_id: str) -> tuple[int, set[tuple[str, str]]]:
        """Like `undo_decision`, also returning the reversed `(heard_lower, corrected)` pairs."""
        did = (decision_id or "").strip()
        if not did:
            return 0, set()
        with self._lock:
            rows = self._db.execute(
                """
                SELECT correction_id, source, COUNT(*)
                FROM contributions
                WHERE decision_id = ?
                GROUP BY correction_id, source
                """,
                (did,),
            ).fetchall()
            if not rows:
                return 0, set()
            self._db.execute("DELETE FROM contributions WHERE decision_id = ?", (did,))
            by_corr: dict[int, tuple[int, int, int]] = {}
            for corr_id, src, delta in rows:
                cid = int(corr_id)
                d = int(delta)
                tot, m_d, t_d = by_corr.get(cid, (0, 0, 0))
                tot += d
                if src == "manual":
                    m_d += d
                elif src == "teacher_approved":
                    t_d += d
                by_corr[cid] = (tot, m_d, t_d)

            undone = 0
            reversed_pairs: set[tuple[str, str]] = set()
            for cid, (tot_d, m_d, t_d) in by_corr.items():
                c_row = self._db.execute(
                    "SELECT heard, corrected, count, manual_count, teacher_count FROM corrections WHERE id = ?",
                    (cid,),
                ).fetchone()
                if c_row is None:
                    continue
                h_txt, c_txt = str(c_row[0]), str(c_row[1])
                cnt, m_cnt, t_cnt = int(c_row[2]), int(c_row[3]), int(c_row[4])
                reversed_pairs.add((h_txt.lower(), c_txt))
                if cnt <= tot_d:
                    self._db.execute("DELETE FROM corrections WHERE id = ?", (cid,))
                else:
                    new_cnt = cnt - tot_d
                    new_m = max(0, min(m_cnt - m_d, new_cnt))
                    new_t = max(0, min(t_cnt - t_d, new_cnt - new_m))
                    eff = _effective_source(new_m, new_t)
                    self._db.execute(
                        "UPDATE corrections SET count = ?, manual_count = ?, teacher_count = ?, source = ?"
                        " WHERE id = ?",
                        (new_cnt, new_m, new_t, eff, cid),
                    )
                undone += tot_d
            self._db.commit()
            return undone, reversed_pairs

    def remove(self, correction_id: int) -> bool:
        with self._lock:
            self._db.execute("DELETE FROM contributions WHERE correction_id = ?", (correction_id,))
            cur = self._db.execute("DELETE FROM corrections WHERE id = ?", (correction_id,))
            self._db.commit()
            return cur.rowcount > 0

    def remove_non_manual(self, correction_id: int) -> bool:
        """Atomically remove a correction ONLY if its source is not `manual`.

        Uses a single conditional DELETE relying on `PRAGMA foreign_keys=ON`
        and `ON DELETE CASCADE` on `contributions` so cross-process concurrent
        promotions to `manual` cannot lose their contribution rows.
        """
        with self._lock:
            cur = self._db.execute(
                "DELETE FROM corrections WHERE id = ? AND source != 'manual'",
                (correction_id,),
            )
            self._db.commit()
            return cur.rowcount > 0

    def close(self) -> None:
        with self._lock:
            self._db.close()


def create_memory(config: MemoryConfig) -> CorrectionMemory | None:
    if not config.enabled:
        return None
    return CorrectionMemory(config.path)
