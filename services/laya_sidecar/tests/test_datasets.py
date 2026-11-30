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

    def test_round_one_data_stays_reproducible(self):
        rows = dataset.build_rows(seed=0, version=1)
        dataset.check_no_overlap(rows)
        self.assertEqual(len(rows), 2412)

    def test_overlap_check_rejects_hard_validation_messages_and_wording(self):
        hard = json.loads((DATA / "trigger_val_hard.json").read_text(encoding="utf-8"))
        case = hard["cases"][0]
        leaked_message = [{"message": case["message"], "condition": "Conflicto laboral", "label": 0}]
        with self.assertRaises(SystemExit):
            dataset.check_no_overlap(leaked_message)
        wording = hard["conditions"][case["candidates"][0]]["text"]
        leaked_wording = [{"message": "Hoy hice pan casero.", "condition": wording, "label": 0}]
        with self.assertRaises(SystemExit):
            dataset.check_no_overlap(leaked_wording)

    def test_hard_validation_set_is_disjoint_from_eval_and_consistent(self):
        hard = json.loads((DATA / "trigger_val_hard.json").read_text(encoding="utf-8"))
        eval_messages, eval_data = dataset.eval_messages()
        val_only = {k for k, v in hard["conditions"].items() if v["val_only"]}
        self.assertTrue(val_only.isdisjoint(eval_data["conditions"]))
        self.assertTrue(val_only.isdisjoint(set(dataset.TOPICS) | set(dataset.EXTRA_TOPICS)))
        for case in hard["cases"]:
            self.assertNotIn(dataset.normalize(case["message"]), eval_messages, case["id"])
            self.assertTrue(set(case["matches"]) <= set(case["candidates"]), case["id"])
            for key in case["candidates"]:
                self.assertIn(key, hard["conditions"], case["id"])
        self.assertEqual(len({c["id"] for c in hard["cases"]}), len(hard["cases"]))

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


class TriggerConditionTest(unittest.TestCase):
    def test_recovers_the_condition_from_the_served_question(self):
        from services.laya_sidecar.tasks import trigger_condition, trigger_question

        for condition in ("Discusión con la madre", "¿Algo raro? sí: {x}"):
            self.assertEqual(trigger_condition(trigger_question(condition)), condition)
