import json
import unittest
from collections import OrderedDict
from pathlib import Path

from services.laya_sidecar.training import distill_trigger, train_trigger

DATA = Path(__file__).resolve().parent.parent / "data"


class TeacherPairsTest(unittest.TestCase):
    GROUPED = OrderedDict([
        ("no duermo", [("insomnio", True), ("consumo", False)]),
        ("me peleé", [("discusión", True)]),
    ])

    def test_adds_extra_unlabeled_conditions_from_other_messages(self):
        pairs = distill_trigger.teacher_pairs(self.GROUPED, extra=1, seed=0)
        message, labeled = pairs[1]
        self.assertEqual(message, "me peleé")
        self.assertEqual(labeled[0], ("discusión", True))
        self.assertEqual(len(labeled), 2)
        self.assertIsNone(labeled[1][1])
        self.assertIn(labeled[1][0], {"insomnio", "consumo"})

    def test_is_deterministic_and_never_repeats_an_own_condition(self):
        a = distill_trigger.teacher_pairs(self.GROUPED, extra=5, seed=3)
        self.assertEqual(a, distill_trigger.teacher_pairs(self.GROUPED, extra=5, seed=3))
        for _, labeled in a:
            conditions = [c for c, _ in labeled]
            self.assertEqual(len(conditions), len(set(conditions)))


class TeacherTargetsTest(unittest.TestCase):
    def test_blends_hand_label_with_jev_and_uses_jev_alone_when_unlabeled(self):
        self.assertAlmostEqual(train_trigger.blended_true(True, 0.6, 0.5), 0.8)
        self.assertAlmostEqual(train_trigger.blended_true(False, 0.6, 0.5), 0.3)
        self.assertAlmostEqual(train_trigger.blended_true(None, 0.6, 0.5), 0.6)
        self.assertAlmostEqual(train_trigger.blended_true(True, 0.2, 0.0), 1.0)

    def test_rows_carry_soft_gold_probabilities(self):
        grouped = OrderedDict([("no duermo", [("insomnio", True, 0.9), ("consumo", None, 0.1)])])
        [row] = train_trigger.to_teacher_rows(grouped, 0.5)
        self.assertEqual(row["state"], "no duermo")
        self.assertEqual(set(row["questions"]), {"c0", "c1"})
        self.assertAlmostEqual(row["gold"]["c0"]["probabilities"]["true"], 0.95)
        self.assertAlmostEqual(row["gold"]["c1"]["probabilities"]["false"], 0.9)
        self.assertNotIn("expected", row)


@unittest.skipUnless((DATA / "trigger_train_jev.json").exists(), "teacher labels not generated")
class CommittedTeacherLabelsTest(unittest.TestCase):
    def test_only_training_messages_were_sent_to_the_teacher(self):
        pairs = json.loads((DATA / "trigger_train_jev.json").read_text(encoding="utf-8"))["pairs"]
        training = set(train_trigger.rows_by_message(DATA / "trigger_train.csv"))
        self.assertEqual({p["message"] for p in pairs}, training)
        for p in pairs:
            self.assertTrue(0.0 <= p["jev"] <= 1.0)
