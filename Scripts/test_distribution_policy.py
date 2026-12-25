import json
from pathlib import Path
import sys
import unittest

SCRIPT_DIR = str(Path(__file__).resolve().parent)
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

import distribution

VALID_ID = "12345678-1234-4123-8123-123456789abc"
OTHER_ID = "12345678-1234-4123-8123-123456789abd"


def _notary_json(**fields):
    return json.dumps(fields)


class DistributionPolicyTests(unittest.TestCase):
    def test_require_accepted_valid_and_unknown_fields(self):
        cases = (
            _notary_json(id=VALID_ID, status="Accepted"),
            _notary_json(id=VALID_ID, status="Accepted", message="ok", extra={"k": 1}),
        )
        for raw in cases:
            with self.subTest(raw=raw):
                self.assertIsNone(distribution.require_accepted(raw, VALID_ID))

    def test_require_accepted_rejects_invalid_status(self):
        bad = ("Invalid", "In Progress", "accepted", "Accepted\n", "", None, 1)
        for status in bad:
            with self.subTest(status=status):
                raw = _notary_json(id=VALID_ID, status=status)
                with self.assertRaises(ValueError):
                    distribution.require_accepted(raw, VALID_ID)
        with self.assertRaises(ValueError):
            distribution.require_accepted(_notary_json(id=VALID_ID), VALID_ID)

    def test_require_accepted_rejects_bad_or_mismatched_id(self):
        cases = (
            (_notary_json(status="Accepted"), VALID_ID),
            (_notary_json(id=None, status="Accepted"), VALID_ID),
            (_notary_json(id=123, status="Accepted"), VALID_ID),
            (_notary_json(id=OTHER_ID, status="Accepted"), VALID_ID),
            (_notary_json(id=VALID_ID.upper(), status="Accepted"), VALID_ID),
            (_notary_json(id=VALID_ID.upper(), status="Accepted"), VALID_ID.upper()),
            (_notary_json(id=VALID_ID.replace("-", ""), status="Accepted"), VALID_ID),
            (_notary_json(id="not-a-uuid", status="Accepted"), "not-a-uuid"),
            (_notary_json(id=f"{VALID_ID}\n", status="Accepted"), VALID_ID),
        )
        for raw, expected_id in cases:
            with self.subTest(expected_id=expected_id, raw=raw):
                with self.assertRaises(ValueError):
                    distribution.require_accepted(raw, expected_id)

    def test_require_accepted_rejects_malformed_and_non_object_json(self):
        for raw in ("", "{", "{bad}", "[]", "null", "123", '"Accepted"', "true"):
            with self.subTest(raw=raw):
                with self.assertRaises(ValueError):
                    distribution.require_accepted(raw, VALID_ID)

    def test_validate_profile_valid_boundaries_and_chars(self):
        max_len = "A" + "b0_.-" * 12 + "xyz"
        self.assertEqual(len(max_len), 64)
        for value in ("a", "0", "Z", "Profile_1.2-beta", max_len):
            with self.subTest(value=value):
                self.assertEqual(distribution.validate_profile(value), value)

    def test_validate_profile_rejects_invalid_values(self):
        bad = (
            "", "a" * 65, "_lead", ".lead", "-lead", "has space", "bad/slash",
            "trailing\n", "mid\nline", "caf\u00e9", "\u03b1lpha", "num\u0661",
            None, 123, b"bytes", ["list"],
        )
        for value in bad:
            with self.subTest(value=value):
                with self.assertRaises(ValueError):
                    distribution.validate_profile(value)


if __name__ == "__main__":
    unittest.main()
