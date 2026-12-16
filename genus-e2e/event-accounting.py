#!/usr/bin/env python3
"""Assemble and validate the exact set of events accepted by the collector."""

import argparse
import json
import os
import tempfile
import unittest
from pathlib import Path


def read_events(paths):
    events = []
    seen = set()
    for path in paths:
        with open(path, encoding="utf-8") as source:
            for number, line in enumerate(source, 1):
                if not line.strip():
                    continue
                try:
                    event = json.loads(line)
                except json.JSONDecodeError as error:
                    raise ValueError(f"{path}:{number}: invalid JSON: {error}") from error
                if not isinstance(event, dict) or not isinstance(event.get("id"), str) or not event["id"]:
                    raise ValueError(f"{path}:{number}: event must have a non-empty string ID")
                if event["id"] in seen:
                    raise ValueError(f"duplicate event ID: {event['id']}")
                seen.add(event["id"])
                events.append(event)
    return events, seen


def read_accepted_ids(paths):
    seen = set()
    for path in paths:
        with open(path, encoding="utf-8") as source:
            for number, line in enumerate(source, 1):
                event_id = line.strip()
                if not event_id:
                    continue
                if event_id in seen:
                    raise ValueError(f"duplicate accepted event ID in {path}:{number}: {event_id}")
                seen.add(event_id)
    return seen


def write_atomically(path, content):
    destination = Path(path)
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=destination.parent, delete=False) as output:
            temporary = output.name
            output.write(content)
        os.replace(temporary, destination)
    finally:
        if temporary and os.path.exists(temporary):
            os.unlink(temporary)


def assemble(event_paths, id_paths, expected_count, output_events, output_ids):
    events, event_ids = read_events(event_paths)
    accepted_ids = read_accepted_ids(id_paths)
    if event_ids != accepted_ids:
        missing = sorted(event_ids - accepted_ids)
        unexpected = sorted(accepted_ids - event_ids)
        raise ValueError(f"attempted/accepted event IDs differ; unaccepted={missing}, without-payload={unexpected}")
    if len(events) != expected_count:
        raise ValueError(f"expected exactly {expected_count} unique events, found {len(events)}")
    write_atomically(output_events, "".join(json.dumps(event, separators=(",", ":")) + "\n" for event in events))
    write_atomically(output_ids, "".join(event_id + "\n" for event_id in sorted(accepted_ids)))
    return len(events)


class EventAccountingTests(unittest.TestCase):
    def test_exact_88_event_accounting(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            event_paths, id_paths = [], []
            batches = (("baseline", 5), ("meter-baseline", 2), ("outage", 80), ("meter-outage", 1))
            for label, count in batches:
                events_path, ids_path = root / f"{label}.jsonl", root / f"{label}.ids"
                events = [{"id": f"{label}-{index}"} for index in range(count)]
                events_path.write_text("".join(json.dumps(event) + "\n" for event in events), encoding="utf-8")
                ids_path.write_text("".join(event["id"] + "\n" for event in events), encoding="utf-8")
                event_paths.append(str(events_path))
                id_paths.append(str(ids_path))
            output_events, output_ids = root / "all.jsonl", root / "all.ids"
            self.assertEqual(assemble(event_paths[:2], id_paths[:2], 7, output_events, output_ids), 7)
            self.assertEqual(assemble(event_paths, id_paths, 88, output_events, output_ids), 88)
            self.assertEqual(len(output_events.read_text(encoding="utf-8").splitlines()), 88)
            self.assertEqual(len(output_ids.read_text(encoding="utf-8").splitlines()), 88)
            output_ids_list = output_ids.read_text(encoding="utf-8").splitlines()
            self.assertEqual(output_ids_list, sorted(output_ids_list))

    def test_rejects_duplicate_payload_ids(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            events, ids = root / "events.jsonl", root / "ids.txt"
            events.write_text('{"id":"same"}\n{"id":"same"}\n', encoding="utf-8")
            ids.write_text("same\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "duplicate event ID"):
                assemble([str(events)], [str(ids)], 2, root / "all.jsonl", root / "all.ids")

    def test_rejects_unaccepted_or_missing_ids(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            events, ids = root / "events.jsonl", root / "ids.txt"
            events.write_text('{"id":"attempted"}\n', encoding="utf-8")
            ids.write_text("different\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "attempted/accepted event IDs differ"):
                assemble([str(events)], [str(ids)], 1, root / "all.jsonl", root / "all.ids")

    def test_rejects_duplicate_accepted_ids(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            events, ids = root / "events.jsonl", root / "ids.txt"
            events.write_text('{"id":"same"}\n', encoding="utf-8")
            ids.write_text("same\nsame\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "duplicate accepted event ID"):
                assemble([str(events)], [str(ids)], 1, root / "all.jsonl", root / "all.ids")

    def test_rejects_incorrect_expected_count(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            events, ids = root / "events.jsonl", root / "ids.txt"
            events.write_text('{"id":"one"}\n', encoding="utf-8")
            ids.write_text("one\n", encoding="utf-8")
            with self.assertRaisesRegex(ValueError, "expected exactly 2 unique events"):
                assemble([str(events)], [str(ids)], 2, root / "all.jsonl", root / "all.ids")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--events", action="append", default=[])
    parser.add_argument("--ids", action="append", default=[])
    parser.add_argument("--expected-count", type=int)
    parser.add_argument("--output-events")
    parser.add_argument("--output-ids")
    args = parser.parse_args()
    if args.self_test:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(EventAccountingTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1
    if not args.events or not args.ids or args.expected_count is None or not args.output_events or not args.output_ids:
        parser.error("runtime assembly requires --events, --ids, --expected-count, --output-events and --output-ids")
    try:
        count = assemble(args.events, args.ids, args.expected_count, args.output_events, args.output_ids)
    except (OSError, ValueError) as error:
        parser.exit(1, f"FAIL: {error}\n")
    print(f"PASS: assembled {count} unique events with matching accepted IDs")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
