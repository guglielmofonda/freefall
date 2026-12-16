"""Run with the speech environment, without loading weights or recording audio."""

import plistlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import install
from phonon import Vocabulary, after_wake


class WakeTests(unittest.TestCase):
    def test_only_a_leading_wake_phrase_and_command_count(self):
        for phrase in ("Hey Freefall, ", "Hey, Free Fall! ", "Hayfreefall — "):
            self.assertEqual(after_wake(phrase + "open Notes."), "open Notes.")
        for text in (
            "Hey Freefall.",
            "Hey Freefall!!",
            "I use Freefall.",
            "Freefall, open Notes",
            "Say hey Freefall, open Notes",
            "Hey Freefalling, open Notes",
            "Hey, are you free for a call?",
        ):
            self.assertEqual(after_wake(text), "")

    def test_lookup_requires_a_saved_phrase_and_an_exact_context(self):
        book = Vocabulary((install.HERE / "Vocabulary.example.txt").read_text())
        self.assertEqual(
            book.wake_lookup("Find my chat with Robin and Slack."),
            "Find my chat with Robin in Slack.",
        )
        for text in (
            "Find my chat with Alex and Slack.",
            "Reply to Robin and Slack.",
            "Type find my chat with Robin and Slack.",
            "Message Robin and Slack.",
        ):
            self.assertEqual(book.wake_lookup(text), text)
        self.assertEqual(book.spelling("Open Chat GPT."), "Open ChatGPT.")
        self.assertEqual(book.spelling("Type Open Chat GPT."), "Type Open Chat GPT.")

    @patch("install.subprocess.run")
    def test_install_is_loopback_only_and_keeps_private_vocabulary(self, run):
        run.return_value.returncode = 1
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory)
            install.install(home)
            plist = home / "Library/LaunchAgents/local.freefall.phonon.plist"
            agent = plistlib.loads(plist.read_bytes())
            self.assertEqual(agent["Sockets"]["Speech"]["SockNodeName"], "127.0.0.1")
            book = Path(agent["ProgramArguments"][-1]).with_name("Vocabulary.txt")
            book.write_text("[People]\nMy custom entry\n")
            run.return_value.returncode = 0
            install.install(home)
            self.assertEqual(book.read_text(), "[People]\nMy custom entry\n")
            self.assertEqual(run.call_args.args[0][:3], ["launchctl", "kickstart", "-k"])
            plist.write_bytes(plistlib.dumps({"Label": "other"}))
            run.reset_mock()
            with self.assertRaises(SystemExit):
                install.install(home)
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
