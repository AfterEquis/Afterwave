#!/usr/bin/env python3
"""Tests unitarios de afterwave_lib y del selector (sin audio real)."""
import os
import sys
import unittest

BIN = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin")
sys.path.insert(0, os.path.abspath(BIN))

import afterwave_lib as lib  # noqa: E402
import seleccionar_audio as selector  # noqa: E402


class ConfigTest(unittest.TestCase):
    def test_roundtrip(self):
        text = lib.format_config({"sink_b", "sink_a"}, {"src_a"})
        sinks, sources = lib.parse_config(text)
        self.assertEqual(sinks, ["sink_a", "sink_b"])
        self.assertEqual(sources, ["src_a"])

    def test_legacy_format_parsed_not_executed(self):
        text = (
            'COMBINED_SINKS=(\n  "sink_a"\n  "sink_b"\n)\n\n'
            'COMBINED_SOURCES=(\n  "src_a"\n)\n'
        )
        self.assertEqual(lib.parse_config(text),
                         (["sink_a", "sink_b"], ["src_a"]))

    def test_malicious_config_rejected(self):
        for text in ('sink=$(touch /tmp/pwn)\n',
                     'sink=sink_a; rm -rf /\n',
                     'sink="sink_a"\n',
                     'export FOO=bar\n'):
            with self.assertRaises(ValueError, msg=text):
                lib.parse_config(text)

    def test_invalid_name_rejected_on_write(self):
        with self.assertRaises(ValueError):
            lib.format_config({'sink"; rm -rf /'}, set())


class VerifyModulesTest(unittest.TestCase):
    MODULES = [
        {"index": 100, "name": "module-null-sink",
         "argument": "sink_name=double_headsets_playback sink_properties=x"},
        {"index": 101, "name": "module-loopback",
         "argument": "source=src_a sink=double_headsets_mic_bus latency_msec=1"},
        {"index": 90, "name": "module-loopback",
         "argument": "source=src_webcam sink=sink_hdmi"},
    ]

    def decisions(self, registry):
        entries = lib.parse_registry(registry)
        return [(a, e["id"]) for a, e, _ in lib.verify_modules(entries, self.MODULES)]

    def test_own_modules_unload(self):
        registry = (
            "100\tmodule-null-sink\tsink_name=double_headsets_playback\n"
            "101\tmodule-loopback\tsource=src_a sink=double_headsets_mic_bus latency_msec=1\n"
        )
        self.assertEqual(self.decisions(registry),
                         [("unload", "100"), ("unload", "101")])

    def test_other_session_discarded(self):
        # IDs reasignados tras reiniciar PipeWire: ahora son de otros.
        registry = (
            "90\tmodule-null-sink\tsink_name=double_headsets_playback\n"
            "101\tmodule-loopback\tsource=src_b sink=double_headsets_mic_bus\n"
        )
        self.assertEqual(self.decisions(registry),
                         [("discard", "90"), ("discard", "101")])

    def test_missing_module(self):
        registry = "999\tmodule-loopback\tsource=src_a sink=double_headsets_mic_bus\n"
        self.assertEqual(self.decisions(registry), [("missing", "999")])

    def test_legacy_registry_only_with_own_marker(self):
        # 100 lleva nuestro marcador; 90 es un loopback ajeno.
        self.assertEqual(self.decisions("100 90\n"),
                         [("unload", "100"), ("discard", "90")])


class StreamPlanTest(unittest.TestCase):
    SINKS = {"1": "sink_a", "2": "sink_b", "3": "sink_hdmi",
             "4": "double_headsets_playback"}

    def test_only_origin_streams_move(self):
        streams = [
            {"index": 10, "sink": 1, "properties": {"media.name": "Spotify"}},
            {"index": 11, "sink": 3, "properties": {"media.name": "Video HDMI"}},
            {"index": 12, "sink": 4, "properties": {"media.name": "Ya combinado"}},
        ]
        moves = lib.plan_stream_moves(
            streams, self.SINKS, "sink", {"sink_a"}, "double_headsets_playback")
        self.assertEqual(moves, [10])

    def test_own_loopback_never_moves(self):
        # El loopback propio vive en sink_a (destino físico = default
        # anterior); moverlo al combinado crearía un bucle.
        streams = [
            {"index": 10, "sink": 1, "properties": {"media.name": "Spotify"}},
            {"index": 13, "sink": 1,
             "properties": {"media.name": "Loopback from double_headsets_playback"}},
            {"index": 14, "sink": 1, "properties": {"node.virtual": "true"}},
        ]
        moves = lib.plan_stream_moves(
            streams, self.SINKS, "sink", {"sink_a"}, "double_headsets_playback")
        self.assertEqual(moves, [10])


class SelectorErrorTest(unittest.TestCase):
    def test_missing_pactl_reports_real_cause(self):
        old_path = os.environ.get("PATH", "")
        os.environ["PATH"] = "/nonexistent-afterwave-test"
        try:
            with self.assertRaises(lib.AudioError) as ctx:
                selector.get_audio_devices()
        finally:
            os.environ["PATH"] = old_path
        self.assertIn("pactl", str(ctx.exception))


if __name__ == "__main__":
    unittest.main(verbosity=2)
