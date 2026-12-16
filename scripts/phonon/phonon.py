"""On-demand local Phonon for Freefall's whisper-local speech endpoint."""

import ctypes as ct
import json
import os
import re
import select
import socket
import unicodedata
from dataclasses import replace
from difflib import SequenceMatcher
from http.server import HTTPServer
from pathlib import Path
from types import SimpleNamespace

# The MLX-Audio batched decoder is incompatible with Fermion 0.2.21's
# default tdt16 loop. Use the standard loop, plus the fast dense encoder.
os.environ["FERMION_P2_FAST"] = "dense16"
os.environ["HF_HUB_OFFLINE"] = "1"
os.environ["HF_HUB_DISABLE_TELEMETRY"] = "1"

from fermion._speech.hotwords import MAX_WORDS
from fermion.server import Handler, SpeechEngine

ADDRESS = ("127.0.0.1", 8178)
IDLE_SECONDS = 600
MODEL = "phonon-2.5-en"
WAKE = re.compile(
    r"^\s*h[ae]y[,\s-]*free[ -]?fall(?=$|[\s,.!?:;…—–-])[\s,.!?:;…—–-]*",
    re.IGNORECASE,
)


def after_wake(transcript):
    # Require the address at the very beginning, before vocabulary correction.
    match = WAKE.match(transcript)
    if not match:
        return ""
    command = transcript[match.end() :].strip()
    return command if any(c.isalnum() for c in command) else ""


BOOK = Path(__file__).with_name("Vocabulary.txt")
WORD = re.compile(r"[^\W_]+(?:[-'][^\W_]+)*")
# Do not correct literal dictation, links, or addresses.
LITERAL = re.compile(
    r"(?:\b(?:type|spell|dictate|verbatim|literally|the word)\b|@|://|[\w.]+\.\w{2,}/)",
    re.IGNORECASE,
)
APP_CUE = re.compile(
    r"\b(?:open|launch|start|switch to|go to|use|in|on|using|via|into|through|apri|su|invia su)\s+$",
    re.IGNORECASE,
)
PERSON_CUE = re.compile(
    r"\b(?:ask|find|from|with|to|message|email|call|for|ping|tell|contact|cerca|con|a|da)\s+$",
    re.IGNORECASE,
)


# Only match the addressee at the start of a request, never inside its message.
INTRO = r"^\s*(?:please[ ,]+)?(?:(?:can|could|would) you (?:please )?)?"
REPLY = re.compile(INTRO + r"(?:respond|reply) to ", re.IGNORECASE)
LOOKUP = re.compile(
    INTRO + r"(?:find|open|show(?: me)?)(?: (?:my |the )?(?:conversation|chat|thread) with)? ",
    re.IGNORECASE,
)
SLACK_TAIL = re.compile(r" (?:in|on) Slack(?:[.!?]?\s*$|[ ,]+(?:saying|that|and)\b)", re.IGNORECASE)
SAYING = re.compile(r",? saying\b", re.IGNORECASE)


SKIP = frozenset(
    [
        "open",
        "show",
        "look",
        "switch",
        "find",
        "ask",
        "search",
        "send",
        "please",
        "stop",
        "cancel",
        "message",
        "call",
        "start",
        "tell",
        "launch",
        "go",
        "type",
        "for",
        "the",
        "next",
        "from",
        "and",
        "with",
        "that",
        "last",
        "this",
    ]
)


def fold(text):
    return "".join(c for c in unicodedata.normalize("NFKD", text.casefold()) if c.isalnum())


class Vocabulary:
    """Short priority list and bounded, repeatable groups for a local second pass."""

    def __init__(self, source):
        terms = {name: [] for name in ("Priority", "People", "Apps", "Work")}
        labels, seen = {}, set()
        self.recipients = {}
        section = "Priority"
        for raw in source.splitlines():
            line = " ".join(raw.split())
            if not line or line.startswith("#"):
                continue
            if line.startswith("["):
                section = line[1:-1]
                if not line.endswith("]") or section not in terms:
                    raise ValueError("Check section names")
                continue
            parts = [s.strip() for s in line.split("|")]
            if any(not s or len(s) > 60 or len(s.split()) > 7 for s in parts):
                raise ValueError("Check vocabulary line length")
            name = parts[0]
            if name.casefold() in seen:
                continue
            seen.add(name.casefold())
            terms[section].append(name)
            if section == "Priority":
                for form in parts[1:]:
                    key = form.casefold().replace("’", "'")
                    if key in self.recipients:
                        raise ValueError("Duplicate recipient alias")
                    self.recipients[key] = name
            if section in ("Apps", "Work"):
                for form in parts:
                    key = form.casefold()
                    if key in labels and labels[key][0] != name:
                        raise ValueError("Duplicate spelling")
                    labels[key] = (name, section)
        if self.recipients.keys() & seen:
            raise ValueError("A recipient alias conflicts with a saved name")
        self.counts = {key: len(rows) for key, rows in terms.items()}
        self.primary = terms["Priority"][:MAX_WORDS]
        # Keep the original three Slack phrases on every retry.
        self.shared = self.primary[:3]
        self.pages = []
        self.index = {}
        self.known = {fold(term) for rows in terms.values() for term in rows}
        capacity = MAX_WORDS - len(self.shared)
        for group, rows in terms.items():
            if group == "Priority":
                rows = rows[MAX_WORDS:]
            for pos in range(0, len(rows), capacity):
                page = rows[pos : pos + capacity]
                for term in page:
                    k = fold(term)
                    if len(k) >= 3:
                        self.index.setdefault((k[0], len(term.split()), group), []).append(
                            (k, len(self.pages))
                        )
                self.pages.append(self.shared + page)
        self.labels = labels
        self.pattern = (
            re.compile(
                r"(?<![\w./@-])(?:"
                + "|".join(re.escape(k) for k in sorted(labels, key=len, reverse=True))
                + r")(?![\w/@-]|\.\w)",
                re.IGNORECASE,
            )
            if labels
            else None
        )

    def recipient(self, text):
        reply = REPLY.match(text)
        cue = reply or LOOKUP.match(text)
        if not cue:
            return text
        start = cue.end()
        for alias, name in self.recipients.items():
            stop = start + len(alias)
            if text[start:stop].casefold().replace("’", "'") != alias:
                continue
            tail = text[stop:]
            if SLACK_TAIL.match(tail) or (reply and SAYING.match(tail)):
                return text[:start] + name + tail
        return text

    def spelling(self, text):
        if LITERAL.search(text):
            return text
        text = self.recipient(text)
        if not self.pattern:
            return text

        def display(match):
            raw = match.group()
            item = self.labels.get(raw.casefold())
            if not item:
                return raw
            name, group = item
            if group == "Apps" and not APP_CUE.search(text[: match.start()]):
                return raw
            return name

        return self.pattern.sub(display, text)

    def candidates(self, text):
        """Similarity selects a hint group only. It never supplies replacement text."""
        if len(text) > 400 or LITERAL.search(text):
            return None
        tokens = list(WORD.finditer(text))
        best, choice = 0, None
        for i, token in enumerate(tokens):
            before = text[: token.start()]
            app = bool(APP_CUE.search(before))
            person = bool(PERSON_CUE.search(before))
            if token.group().casefold() in SKIP:
                continue
            if not (app or person or token.group()[0].isupper()):
                continue
            for n in range(1, min(4, len(tokens) - i) + 1):
                stop = tokens[i + n - 1].end()
                phrase = text[token.start() : stop]
                if len(phrase) < 3 or len(phrase) > 45:
                    continue
                key = fold(phrase)
                if not key or key in self.known:
                    continue
                for group in ("People", "Apps", "Work", "Priority"):
                    if (group == "People" and not person) or (group == "Apps" and not app):
                        continue
                    for target, idx in self.index.get((key[0], n, group), ()):
                        if abs(len(target) - len(key)) > max(2, len(key) // 4):
                            continue
                        if min(len(target), len(key)) < 4 and not (person and len(key) >= 4):
                            continue
                        score = SequenceMatcher(None, key, target).ratio()
                        if score >= (0.78 if group == "People" else 0.75) and score > best:
                            best, choice = score, (idx, token.start(), stop, target)
        return choice

    def wake_lookup(self, text):
        # Use a saved "Name in Slack" phrase only for a complete conversation
        # lookup. Never rewrite a reply, quoted message or list of recipients.
        match = re.fullmatch(
            INTRO + r"(?:find|open|show(?: me)?) (?:my |the )?(?:conversation|chat|thread) with "
            r"(?P<name>[\w'-]+) and Slack(?P<end>[.?!]?)",
            text,
            re.IGNORECASE,
        )
        if match:
            target = match["name"].casefold() + " in slack"
            for phrase in self.primary:
                if phrase.casefold() == target:
                    return text[: match.start("name")] + phrase + match["end"]
        return text

    def transcribe(self, audio, speech, wake=False):
        hints = (
            (["Hey Freefall", "Freefall"] + list(self.primary))[:MAX_WORDS]
            if wake
            else self.primary
        )
        first = speech.transcribe_array_detailed(audio, hotwords=hints, hotword_lambda=2.5)
        raw = after_wake(first.text) if wake else first.text
        if not raw:
            return replace(first, text="")
        text = self.spelling(self.wake_lookup(raw) if wake else raw)
        choice = self.candidates(text) if first.audio_seconds <= 20 else None
        if choice:
            idx, start, stop, target = choice
            # Only use a fresh reading of the audio if the proposed term was
            # actually heard and nothing else in the request changed.
            other = speech.transcribe_array_detailed(
                audio, hotwords=self.pages[idx], hotword_lambda=2.5
            )
            alternative = self.spelling(after_wake(other.text) if wake else other.text)
            elapsed = first.decode_seconds + other.decode_seconds
            if (
                len(alternative) > start + len(text[stop:])
                and alternative.startswith(text[:start])
                and alternative.endswith(text[stop:])
                and fold(alternative[start : len(alternative) - len(text[stop:])]) == target
            ):
                first, text = other, alternative
            first = replace(first, decode_seconds=elapsed)
        return replace(first, text=text)


class PersonalSpeech(SpeechEngine):
    def __init__(self, options):
        super().__init__(options)
        self.book = Vocabulary("[Priority]\nSlack\nin Slack\nSearch Slack")
        self.signature = None
        self.reload()

    def reload(self):
        try:
            stat = BOOK.stat()
            stamp = (stat.st_ino, stat.st_size, stat.st_mtime_ns)
            if stamp != self.signature:
                if not 0 < stat.st_size <= 65536:
                    raise ValueError("Invalid vocabulary size")
                self.book = Vocabulary(BOOK.read_text(encoding="utf-8-sig"))
                self.signature = stamp
            self.loaded = True
        except (OSError, ValueError):
            # Leave the last good list in place while a file is being edited.
            self.loaded = False

    def health(self):
        self.reload()
        result = super().health()
        result["decode"].pop("hotwords", None)
        result["wake_word"] = "Hey Freefall"
        result["vocabulary"] = {
            "loaded": self.loaded,
            "entries": self.book.counts,
            "priority": len(self.book.primary),
            "limit_per_pass": MAX_WORDS,
        }
        return result

    def wake_command(self, blob):
        import numpy as np

        # The app sends whole 40 ms frames of signed 24 kHz mono PCM.
        samples = np.frombuffer(blob, dtype="<i2").astype(np.float32) / 32768
        from scipy.signal import resample_poly

        audio = resample_poly(samples, 2, 3).astype(np.float32)
        self.reload()
        result = self._pool.submit(self.book.transcribe, audio, self.speech, True).result()
        return result.text

    def transcribe_bytes(self, blob, filename, *, hotwords=None, hotword_lambda=None):
        if hotwords or hotword_lambda is not None:
            return super().transcribe_bytes(
                blob, filename, hotwords=hotwords, hotword_lambda=hotword_lambda
            )
        from fermion._speech.engine import read_audio_bytes

        self.reload()
        audio = read_audio_bytes(blob, filename)
        result = self._pool.submit(self.book.transcribe, audio, self.speech).result()
        with self.lock:
            self.stats["requests"] += 1
            self.stats["audio_seconds"] += result.audio_seconds
            self.stats["decode_seconds"] += result.decode_seconds
        return result


def activated_socket():
    """Take the IPv4 socket that macOS reserved for this user service."""
    libc = ct.CDLL(None)
    fds = ct.POINTER(ct.c_int)()
    count = ct.c_size_t()
    activate = libc.launch_activate_socket
    activate.argtypes = [ct.c_char_p, ct.POINTER(type(fds)), ct.POINTER(ct.c_size_t)]
    activate.restype = ct.c_int
    code = activate(b"Speech", ct.byref(fds), ct.byref(count))
    if code:
        raise OSError(code, os.strerror(code))
    try:
        if count.value != 1:
            raise RuntimeError("Expected one IPv4 socket")
        listener = socket.socket(fileno=fds[0])
    finally:
        libc.free(fds)
    if listener.getsockname() != ADDRESS:
        raise RuntimeError("Phonon requires the Mac-only Freefall address")
    return listener


class LocalRequest(Handler):
    # Every utterance is one request. Do not retain or log audio or transcripts.
    protocol_version = "HTTP/1.0"
    timeout = 8

    def log_message(self, *args):
        pass

    def do_POST(self):
        if self.path != "/v1/audio/wake":
            return super().do_POST()
        size = int(self.headers["Content-Length"])
        if (
            self.headers.get("Content-Type") != "application/octet-stream"
            or size % 1920
            or size > 24 * 48000
        ):
            self.send_error(400)
            return
        try:
            blob = self.rfile.read(size)
            if len(blob) != size:
                self.send_error(400)
                return
            command = self.server.engine.wake_command(blob)
            response = json.dumps({"command": command}).encode()
        except (OSError, RuntimeError, ValueError, TypeError, ArithmeticError):
            self.send_error(503)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(response)

    def parse_request(self):
        if not super().parse_request():
            return False
        if self.headers.get("Host") != "127.0.0.1:8178" or "Origin" in self.headers:
            self.send_error(403)
            return False
        if (self.command, self.path) not in {
            ("GET", "/v1/models"),
            ("GET", "/health"),
            ("POST", "/v1/audio/transcriptions"),
            ("POST", "/v1/audio/wake"),
        }:
            self.send_error(404)
            return False
        if self.command == "POST":
            try:
                size = int(self.headers.get("Content-Length", "0"))
            except ValueError:
                size = 0
            if not 0 < size <= 32 * 1024 * 1024 or "Transfer-Encoding" in self.headers:
                self.send_error(413)
                return False
        return True


def main():
    listener = activated_socket()
    # Freefall's Mac app sends the fixed model alias whisper-1. The underlying
    # model is identified separately by the repo and hash at /health.
    options = SimpleNamespace(model=MODEL, served_model_name="whisper-1", api_key=None, cors=False)
    engine = PersonalSpeech(options)
    with HTTPServer(ADDRESS, LocalRequest, bind_and_activate=False) as server:
        server.socket.close()
        server.socket = listener
        server.engine = engine
        while select.select([listener], [], [], IDLE_SECONDS)[0]:
            server.handle_request()


if __name__ == "__main__":
    main()
