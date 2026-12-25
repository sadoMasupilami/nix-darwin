#!/usr/bin/env python3
"""Runs meeting-protokoll against a stand-in for Ollama on a loopback port."""

from __future__ import annotations

import contextlib
import importlib.util
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from collections.abc import Callable
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

SCRIPT = Path(__file__).resolve().parents[1] / "config" / "meeting-protokoll" / "meeting_protokoll.py"
SPEC = importlib.util.spec_from_file_location("meeting_protokoll", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
MODULE = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = MODULE
SPEC.loader.exec_module(MODULE)

Body = dict[str, Any]
Reply = tuple[int, Body]

SPOKEN = (
    "Guten Morgen, wir reden heute kurz über Keycloak. "
    "Wir haben beschlossen, dass wir auf Version 26 gehen. "
    "Anna, kannst du bitte die Firewall-Regel bis Freitag beantragen? "
    "Und wer bezahlt eigentlich die zusätzlichen Lizenzen dafür?"
)


def transcript(text: str, seconds_per_word: float = 1.0) -> Body:
    """The JSON of mlx-qwen3-asr: aligned words come without punctuation."""
    segments = [
        {
            "text": re.sub(r"[^\w-]", "", word),
            "start": index * seconds_per_word,
            "end": (index + 1) * seconds_per_word,
        }
        for index, word in enumerate(text.split())
    ]
    return {"text": text, "language": "German", "segments": segments}


def answer(content: Body, done_reason: str = "stop") -> Reply:
    message = {"role": "assistant", "content": json.dumps(content)}
    return 200, {"message": message, "done": True, "done_reason": done_reason}


def kind(request: Body) -> str:
    return str(next(iter(request["format"]["properties"])))


def line_number(request: Body, phrase: str) -> int:
    prompt = request["messages"][1]["content"]
    match = re.search(rf"^(\d+)\| .*{re.escape(phrase)}", prompt, re.MULTILINE)
    assert match is not None, phrase
    return int(match[1])


def default_chat(request: Body) -> Reply:
    if kind(request) == "themen":
        return answer(
            {
                "themen": [
                    {
                        "titel": "Keycloak",
                        "zusammenfassung": "Es geht um das Upgrade.",
                        "zeile": line_number(request, "Keycloak"),
                    }
                ],
                "entscheidungen": [
                    {"text": "Keycloak geht auf Version 26.", "zeile": line_number(request, "beschlossen")}
                ],
                "aufgaben": [
                    {
                        "text": "Firewall-Regel beantragen.",
                        "person": "Anna",
                        "termin": "bis Freitag",
                        "zeile": line_number(request, "Firewall"),
                    },
                    {"text": "Angebot einholen.", "person": "Bernd", "termin": "", "zeile": 999},
                ],
                "offene_fragen": [
                    {"text": "Wer bezahlt die Lizenzen?", "zeile": line_number(request, "Lizenzen")}
                ],
            }
        )
    if kind(request) == "zusammenfassung":
        return answer({"zusammenfassung": "Das Upgrade von Keycloak ist beschlossen."})
    return answer({kind(request): []})


class FakeOllama:
    def __init__(self) -> None:
        self.show: Reply = (200, {"capabilities": ["completion", "thinking"]})
        self.chat: Callable[[Body], Reply] = default_chat
        self.requests: list[tuple[str, Body]] = []
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self) -> None:
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                fake.requests.append((self.path, body))
                status, reply = fake.show if self.path == "/api/show" else fake.chat(body)
                raw = json.dumps(reply).encode()
                self.send_response(status)
                if status == 307:
                    self.send_header("Location", reply["location"])
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def log_message(self, format: str, *args: Any) -> None:
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.endpoint = f"127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True).start()

    def chats(self, name: str = "themen") -> list[Body]:
        return [body for path, body in self.requests if path == "/api/chat" and kind(body) == name]

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


class CommandTests(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory(prefix="meeting-protokoll-test.")
        self.addCleanup(temporary.cleanup)
        self.ollama = FakeOllama()
        self.addCleanup(self.ollama.close)
        self.home = Path(temporary.name)
        self.root = self.home / "transcripts"
        self.root.mkdir(mode=0o700)
        self.source = self.add_transcript("2026-12-24_10-00-00_kunde.AbCdEf", transcript(SPOKEN))
        self.target = self.source.with_name("kunde.protokoll.md")
        self.opened = self.home / "opened"
        self.copied = self.home / "copied"
        opener = self.home / "open"
        opener.write_text(f'#!/bin/sh\nprintf "%s\\n" "$@" > "{self.opened}"\n')
        copier = self.home / "copy"
        copier.write_text(f'#!/bin/sh\ncat > "{self.copied}"\n')
        for tool in (opener, copier):
            tool.chmod(0o700)
        self.environment = {
            "HOME": str(self.home),
            "PATH": os.environ["PATH"],
            "QWEN_MEETING_OUTPUT_ROOT": str(self.root),
            "QWEN_MEETING_OPEN_CMD": str(opener),
            "QWEN_MEETING_COPY_CMD": str(copier),
            "MEETING_PROTOKOLL_OLLAMA": self.ollama.endpoint,
        }

    def add_transcript(self, folder: str, data: Body) -> Path:
        directory = self.root / folder
        directory.mkdir(mode=0o700)
        path = directory / "kunde.json"
        path.write_text(json.dumps(data), encoding="utf-8")
        path.chmod(0o600)
        return path

    def run_tool(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        result = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), *arguments],
            env=self.environment,
            capture_output=True,
            text=True,
            check=False,
        )
        # Whatever happens, no transcript and no model text on the terminal.
        output = result.stdout + result.stderr
        for private in ("Keycloak", "Anna", "Firewall", "Lizenzen", "Traceback"):
            self.assertNotIn(private, output)
        return result

    def assert_nothing_sent(self) -> None:
        self.assertEqual([path for path, _ in self.ollama.requests if path == "/api/chat"], [])
        self.assertFalse(self.target.exists())

    def test_protocol_has_times_and_marks_what_was_not_said(self) -> None:
        result = self.run_tool("--copy")
        self.assertEqual(result.returncode, 0, result.stderr)
        text = self.target.read_text(encoding="utf-8")
        self.assertIn("Das Upgrade von Keycloak ist beschlossen.", text)
        self.assertIn("- Keycloak geht auf Version 26. (00:08)", text)
        self.assertIn("- [ ] **Anna**: Firewall-Regel beantragen. Termin: bis Freitag. (00:17)", text)
        self.assertIn("- [ ] **Bernd** (?): Angebot einholen. (ohne Beleg)", text)
        self.assertIn("- Wer bezahlt die Lizenzen? (00:26)", text)
        self.assertEqual(stat.S_IMODE(self.target.stat().st_mode), 0o600)
        self.assertEqual(sorted(p.name for p in self.target.parent.iterdir()), ["kunde.json", "kunde.protokoll.md"])
        self.assertEqual(self.opened.read_text().splitlines(), ["-R", str(self.target)])
        self.assertEqual(self.copied.read_text(encoding="utf-8"), text)

    def test_requests_never_truncate_silently_and_switch_thinking_off(self) -> None:
        self.assertEqual(self.run_tool("--no-open").returncode, 0)
        self.assertFalse(self.opened.exists())
        request = self.ollama.chats()[0]
        self.assertEqual(request["model"], MODULE.DEFAULT_MODEL)
        self.assertIs(request["truncate"], False)
        self.assertIs(request["shift"], False)
        self.assertIs(request["think"], False)
        self.assertEqual(request["options"]["num_ctx"], MODULE.NUM_CTX)

    def test_vocabulary_of_the_transcription_is_passed_on(self) -> None:
        vocabulary = self.home / ".config" / "qwen-meeting" / "context.txt"
        vocabulary.parent.mkdir(parents=True)
        vocabulary.write_text("# Produkte\nHarvester\n\nArgo CD\n")
        self.run_tool("--no-open")
        self.assertIn("Harvester, Argo CD\n", self.ollama.chats()[0]["messages"][1]["content"])

    def test_newest_transcript_is_the_default(self) -> None:
        newest = self.add_transcript("2026-12-25_09-00-00_a.AbCdEf", transcript(SPOKEN))
        (self.root / "2026-12-25_11-00-00_abgebrochen.AbCdEf").mkdir(mode=0o700)
        self.assertEqual(self.run_tool("--no-open").returncode, 0)
        self.assertTrue(newest.with_name("kunde.protokoll.md").exists())
        self.assertFalse(self.target.exists())

    def test_existing_protocol_is_only_replaced_with_force(self) -> None:
        self.target.write_text("von Hand ergänzt")
        self.assertEqual(self.run_tool(str(self.source.parent)).returncode, 2)
        self.assertEqual(self.target.read_text(), "von Hand ergänzt")
        self.assertEqual(self.ollama.requests, [])
        self.assertEqual(self.run_tool("--force", str(self.source)).returncode, 0)
        self.assertIn("# Protokoll", self.target.read_text())

    def test_insecure_directory_is_rejected_not_changed(self) -> None:
        self.source.parent.chmod(0o755)
        for argument in (self.source, self.source.parent):
            result = self.run_tool(str(argument))
            self.assertEqual(result.returncode, 6)
            self.assertIn("chmod 700", result.stderr)
        self.assertEqual(stat.S_IMODE(self.source.parent.stat().st_mode), 0o755)
        self.assert_nothing_sent()

    def test_cloud_models_are_refused_by_name_and_by_description(self) -> None:
        for name in ("kimi:cloud", "qwen4:397b-cloud"):
            self.assertEqual(self.run_tool("--model", name).returncode, 3)
            self.assertEqual(self.ollama.requests, [])
        self.ollama.show = (200, {"remote_host": "https://ollama.com:443", "capabilities": ["completion"]})
        result = self.run_tool("--model", "harmlos")
        self.assertEqual(result.returncode, 3)
        self.assertIn("ollama.com", result.stderr)
        self.assert_nothing_sent()

    def test_only_this_mac_or_a_private_address_receives_the_transcript(self) -> None:
        for address in ("192.168.1.5:11434", "203.0.113.1:11434", "[2001:db8::1]:11434"):
            self.environment["MEETING_PROTOKOLL_OLLAMA"] = address
            self.assertIn("wird nicht gesendet", self.run_tool().stderr)
        self.environment["MEETING_PROTOKOLL_NAS"] = "8.8.8.8:11434"
        self.environment["MEETING_PROTOKOLL_NAS_MODEL"] = "nas-modell"
        self.assertIn("nicht im Heimnetz", self.run_tool("--nas").stderr)
        self.assert_nothing_sent()

    def test_nas_is_explicit_and_keeps_its_loaded_context(self) -> None:
        self.assertEqual(self.run_tool("--nas").returncode, 1)
        self.environment["MEETING_PROTOKOLL_NAS"] = self.ollama.endpoint
        self.environment["MEETING_PROTOKOLL_NAS_MODEL"] = "nas-modell"
        result = self.run_tool("--nas", "--no-open")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("unverschlüsselt", result.stdout)
        request = self.ollama.chats()[0]
        self.assertEqual(request["model"], "nas-modell")
        self.assertNotIn("num_ctx", request["options"])

    def test_proxies_and_redirects_are_not_followed(self) -> None:
        other = FakeOllama()
        self.addCleanup(other.close)
        for name in ("http_proxy", "HTTP_PROXY", "all_proxy"):
            self.environment[name] = f"http://{other.endpoint}"
        self.assertEqual(self.run_tool("--no-open").returncode, 0)
        self.target.unlink()
        self.ollama.chat = lambda request: (307, {"location": f"http://{other.endpoint}/api/chat"})
        self.assertEqual(self.run_tool().returncode, 3)
        self.assertEqual(other.requests, [])

    def test_missing_model_and_missing_ollama_say_what_to_do(self) -> None:
        self.ollama.show = (404, {"error": "model not found"})
        self.assertIn("ollama pull", self.run_tool().stderr)
        self.environment["MEETING_PROTOKOLL_OLLAMA"] = "127.0.0.1:1"
        self.assertIn("ollama serve", self.run_tool().stderr)
        self.assert_nothing_sent()

    def test_long_transcript_is_split_and_a_failing_part_is_reported(self) -> None:
        sentences = [f"Punkt {n} auf der langen Liste ist hiermit ausführlich besprochen." for n in range(900)]
        sentences[450] = "Hier kommt das Wort Stolperstein in einem sonst ganz normalen Satz."
        data = transcript(" ".join(sentences), 0.4)
        self.source.write_text(json.dumps(data), encoding="utf-8")
        covered: set[int] = set()

        def chat(request: Body) -> Reply:
            if kind(request) != "themen":
                return default_chat(request)
            prompt = request["messages"][1]["content"]
            self.assertLess(len(prompt), MODULE.SECTION_CHARS + 2_000)
            section = prompt.split("Auszuwertender Abschnitt:\n")[1]
            if "Stolperstein" in section:
                return answer({}, "length")
            numbers = [int(line.partition("|")[0]) for line in section.splitlines()]
            covered.update(numbers)
            empty: Body = {"entscheidungen": [], "aufgaben": [], "offene_fragen": []}
            topic = {"titel": "Liste", "zusammenfassung": "Weitere Punkte.", "zeile": numbers[0]}
            return answer({"themen": [topic], **empty})

        self.ollama.chat = chat
        result = self.run_tool("--no-open")
        self.assertEqual(result.returncode, 8, result.stderr)
        # Everything but a small part around the failing sentence is covered.
        self.assertGreater(len(covered), 880)
        self.assertNotIn(451, covered)
        text = self.target.read_text(encoding="utf-8")
        self.assertRegex(text, r"Nicht ausgewertet werden konnte: 0:2\d:\d\d–0:30:\d\d\.")

    def test_no_protocol_when_the_model_fails_everywhere(self) -> None:
        self.ollama.chat = lambda request: (400, {"error": "Keycloak"})
        self.assertEqual(self.run_tool().returncode, 3)
        self.assertFalse(self.target.exists())

    def test_unreadable_transcript_shows_none_of_its_content(self) -> None:
        for content in ('{"text": "Keycloak', '{"text": ["Keycloak"]}', '["Keycloak"]', '{"text": " "}'):
            self.source.write_text(content)
            self.assertEqual(self.run_tool().returncode, 2)
        self.assert_nothing_sent()


class UnitTests(unittest.TestCase):
    def test_every_word_survives_a_passage_without_alignment(self) -> None:
        text = "Eins, zwei drei – vier fünf! Sechs sieben acht neun zehn elf."
        data = transcript(text)
        del data["segments"][4:7]
        words = MODULE.time_words(text, data["segments"])
        self.assertEqual([word for word, _ in words], text.split())
        times = dict(words)
        self.assertEqual(times["drei"], 2.0)
        self.assertIsNone(times["fünf!"])
        self.assertEqual(times["elf."], 11.0)

    def test_text_without_any_alignment_still_becomes_lines(self) -> None:
        lines = MODULE.build_lines(MODULE.time_words(SPOKEN, []))
        self.assertEqual(" ".join(line.text for line in lines), SPOKEN)
        self.assertIsNone(lines[0].start)

    def test_sections_cover_every_line_once(self) -> None:
        for count in (1, 2, 7, 500):
            lines = [MODULE.Line(n, float(n), "wort " * (n % 9 + 1)) for n in range(1, count + 1)]
            sections = MODULE.split_sections(lines, 400)
            self.assertEqual([line for section in sections for line in section.lines], lines)
            self.assertTrue(all(section.lines for section in sections))

    def test_merging_keeps_times_and_refuses_unrelated_items(self) -> None:
        items = [
            MODULE.Item("Firewall-Regel beantragen.", [3], person="Anna"),
            MODULE.Item("Backup mit Barman testen.", [5]),
            MODULE.Item("Die Regel in der Firewall beantragen.", [9], due="Freitag"),
            MODULE.Item("Firewall-Regel beantragen.", [12], person="Bernd"),
        ]
        merged = MODULE.merge_groups(items, [{"nummern": [1, 2, 3, 77]}, {"nummern": [3, 4]}, "x"])
        self.assertEqual([item.lines for item in merged], [[5], [3, 9], [12]])
        self.assertEqual((merged[1].person, merged[1].due), ("Anna", "Freitag"))
        self.assertEqual(MODULE.merge_groups(items, [{"nummern": [1, 4]}]), items)
        self.assertEqual(MODULE.merge_groups(items, None), items)

    def test_placeholders_count_as_an_empty_field(self) -> None:
        for value in ("", "-", "Ich", "unbekannt", "nicht genannt", "keiner", "N/A", None):
            self.assertEqual(MODULE.as_value(value), "", value)
        for value in ("Anna", "Frau Offenbach", "nächste Woche", "Wirth"):
            self.assertEqual(MODULE.as_value(value), value)

    def test_model_text_cannot_load_remote_images(self) -> None:
        self.assertNotIn("![", MODULE.escape("![x](http://example.test/?q=Kunde)"))
        self.assertNotIn(" <img", MODULE.escape(" <img src=x>"))


if __name__ == "__main__":
    with contextlib.suppress(KeyboardInterrupt):
        unittest.main()
