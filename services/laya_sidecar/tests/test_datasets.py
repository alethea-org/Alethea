import csv
import json
import unittest
from pathlib import Path

from services.laya_sidecar.training import build_trigger_dataset as dataset

DATA = Path(__file__).resolve().parent.parent / "data"


class DatasetTest(unittest.TestCase):
    def test_committed_training_csv_matches_the_generator(self):
        with open(DATA / "trigger_train.csv", encoding="utf-8") as handle:
            committed = [dict(r, label=int(r["label"])) for r in csv.DictReader(handle)]
        self.assertEqual(committed, dataset.build_rows(seed=0))

    def test_training_never_contains_eval_messages_or_held_out_conditions(self):
        dataset.check_no_overlap(dataset.build_rows(seed=0))

    def test_eval_set_is_consistent(self):
        data = json.loads((DATA / "trigger_eval_extended.json").read_text(encoding="utf-8"))
        cases = data["cases"]
        self.assertGreaterEqual(len(cases), 200)
        self.assertEqual(len({c["id"] for c in cases}), len(cases))
        for case in cases:
            self.assertTrue(set(case["matches"]) <= set(case["candidates"]), case["id"])
            for key in case["candidates"]:
                self.assertIn(key, data["conditions"], case["id"])
            if case["category"] in ("near_miss", "no_match"):
                self.assertEqual(case["matches"], [], case["id"])
            if case["category"] == "clear_match":
                self.assertEqual(len(case["matches"]), 1, case["id"])


if __name__ == "__main__":
    unittest.main()
