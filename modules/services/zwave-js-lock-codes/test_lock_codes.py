"""Unit tests for lock_codes.py's planning and validation, which decide every
change made to a lock; the zwave-js calls around them are thin.

A wrong answer here is a door that does not open, or one that opens for a code
that was meant to be gone, so the cases are deliberately exhaustive about the
boundaries: an empty slot, a changed code, a disabled slot, pruning.
"""

import unittest

from lock_codes import (
    AVAILABLE,
    ENABLED,
    LockCodeError,
    plan,
    slots_to_read,
    validate,
)


def held(**slots):
    """The lock's side of plan(), written compactly: held(1=('1234', ENABLED))."""
    return {
        int(slot): {"code": code, "status": status}
        for slot, (code, status) in slots.items()
    }


def wanted(**slots):
    return {int(slot): {"name": f"user {slot}", "code": code} for slot, code in slots.items()}


class ValidateTest(unittest.TestCase):
    def test_accepts_a_plain_declaration(self):
        self.assertEqual(
            validate({"1": {"name": "fred", "code": "1234"}}),
            {1: {"name": "fred", "code": "1234"}},
        )

    def test_names_default_to_the_slot(self):
        self.assertEqual(validate({"2": {"code": "5678"}})[2]["name"], "slot 2")

    def test_rejects_a_non_numeric_slot(self):
        with self.assertRaisesRegex(LockCodeError, "not a number"):
            validate({"front": {"code": "1234"}})

    def test_rejects_slot_zero(self):
        with self.assertRaisesRegex(LockCodeError, "slots start at 1"):
            validate({"0": {"code": "1234"}})

    def test_rejects_a_slot_the_lock_does_not_have(self):
        with self.assertRaisesRegex(LockCodeError, "has 30 slots"):
            validate({"31": {"code": "1234"}}, slots=30)

    def test_rejects_a_code_that_is_not_digits(self):
        with self.assertRaisesRegex(LockCodeError, "must be digits"):
            validate({"1": {"code": "12a4"}})

    def test_rejects_a_code_that_is_not_a_string(self):
        # JSON numbers lose leading zeros, so 0123 would reach the lock as 123.
        with self.assertRaisesRegex(LockCodeError, "must be digits"):
            validate({"1": {"code": 1234}})

    def test_rejects_a_short_code(self):
        with self.assertRaisesRegex(LockCodeError, "3 digits"):
            validate({"1": {"code": "123"}})

    def test_rejects_a_long_code(self):
        with self.assertRaisesRegex(LockCodeError, "11 digits"):
            validate({"1": {"code": "12345678901"}})

    def test_honours_the_locks_own_limits(self):
        validate({"1": {"code": "123456"}}, min_length=6, max_length=6)
        with self.assertRaisesRegex(LockCodeError, "takes 6 to 6"):
            validate({"1": {"code": "1234"}}, min_length=6, max_length=6)

    def test_rejects_an_entry_without_a_code(self):
        with self.assertRaisesRegex(LockCodeError, "needs a code"):
            validate({"1": {"name": "fred"}})

    def test_rejects_two_slots_sharing_a_code(self):
        with self.assertRaisesRegex(LockCodeError, r"slots \[1, 3\] share one code"):
            validate({"1": {"code": "1234"}, "3": {"code": "1234"}})

    def test_an_empty_declaration_is_valid(self):
        self.assertEqual(validate({}), {})


class PlanTest(unittest.TestCase):
    def test_nothing_to_do(self):
        self.assertEqual(
            plan(held(**{"1": ("1234", ENABLED)}), wanted(**{"1": "1234"})),
            ([], []),
        )

    def test_writes_an_empty_slot(self):
        # The laundry room lock as included: every slot Available.
        self.assertEqual(
            plan(held(**{"1": ("", AVAILABLE)}), wanted(**{"1": "1234"})),
            ([1], []),
        )

    def test_writes_a_changed_code(self):
        self.assertEqual(
            plan(held(**{"1": ("9999", ENABLED)}), wanted(**{"1": "1234"})),
            ([1], []),
        )

    def test_writes_a_disabled_slot_holding_the_right_code(self):
        # The code is there but the slot will not open the door, so it is not
        # what was declared.
        self.assertEqual(
            plan(held(**{"1": ("1234", 2)}), wanted(**{"1": "1234"})),
            ([1], []),
        )

    def test_writes_a_slot_the_lock_does_not_report(self):
        self.assertEqual(plan({}, wanted(**{"4": "1234"})), ([4], []))

    def test_leaves_undeclared_slots_alone_without_prune(self):
        # The front door's existing code, before it is adopted into the
        # declaration: not ours, not touched.
        self.assertEqual(
            plan(held(**{"1": ("1234", ENABLED), "2": ("5678", ENABLED)}), wanted(**{"1": "1234"})),
            ([], []),
        )

    def test_prune_clears_an_undeclared_slot(self):
        self.assertEqual(
            plan(
                held(**{"1": ("1234", ENABLED), "2": ("5678", ENABLED)}),
                wanted(**{"1": "1234"}),
                prune=True,
            ),
            ([], [2]),
        )

    def test_prune_leaves_empty_slots_alone(self):
        # Clearing 29 already-empty slots on a battery lock, every boot.
        self.assertEqual(
            plan(
                held(**{"1": ("1234", ENABLED), "2": ("", AVAILABLE)}),
                wanted(**{"1": "1234"}),
                prune=True,
            ),
            ([], []),
        )

    def test_prune_clears_a_disabled_undeclared_slot(self):
        self.assertEqual(
            plan(held(**{"2": ("5678", 2)}), {}, prune=True),
            ([], [2]),
        )

    def test_writes_and_clears_together(self):
        self.assertEqual(
            plan(
                held(**{"1": ("9999", ENABLED), "2": ("5678", ENABLED)}),
                wanted(**{"1": "1234", "3": "4321"}),
                prune=True,
            ),
            ([1, 3], [2]),
        )

    def test_an_empty_declaration_with_prune_clears_everything_held(self):
        self.assertEqual(
            plan(held(**{"1": ("1234", ENABLED)}), {}, prune=True),
            ([], [1]),
        )

    def test_slots_are_planned_in_order(self):
        self.assertEqual(
            plan({}, wanted(**{"3": "3333", "1": "1111", "2": "2222"}))[0],
            [1, 2, 3],
        )


class SlotsToReadTest(unittest.TestCase):
    """Each read wakes a battery deadbolt and costs a round trip, so reading
    all thirty slots when one can change is both slow and unreliable -- it is
    what made node 109 stop answering half way through."""

    def test_reads_only_the_declared_slots(self):
        self.assertEqual(slots_to_read(30, wanted(**{"1": "1234"})), [1])

    def test_reads_declared_slots_in_order(self):
        self.assertEqual(
            slots_to_read(30, wanted(**{"7": "7777", "2": "2222"})), [2, 7]
        )

    def test_reads_nothing_for_an_empty_declaration(self):
        self.assertEqual(slots_to_read(30, {}), [])

    def test_prune_reads_every_slot(self):
        # Nothing can be found undeclared without looking at it.
        self.assertEqual(slots_to_read(4, wanted(**{"1": "1234"}), prune=True), [1, 2, 3, 4])

    def test_prune_reads_every_slot_even_with_no_declaration(self):
        self.assertEqual(slots_to_read(3, {}, prune=True), [1, 2, 3])

    def test_skips_a_slot_beyond_what_the_lock_has(self):
        # validate() rejects this first; belt and braces, since asking a lock
        # for a slot it does not have is how a read hangs.
        self.assertEqual(slots_to_read(10, wanted(**{"1": "1234", "31": "4321"})), [1])


class NoCodeLeaksTest(unittest.TestCase):
    """The errors are read by a human in the journal, so they must name the
    slot and never the digits."""

    def test_length_error_does_not_quote_the_code(self):
        with self.assertRaises(LockCodeError) as caught:
            validate({"1": {"name": "fred", "code": "123"}})
        self.assertNotIn("123", str(caught.exception).replace("slot 1", ""))

    def test_digit_error_does_not_quote_the_code(self):
        with self.assertRaises(LockCodeError) as caught:
            validate({"1": {"name": "fred", "code": "12a4"}})
        self.assertNotIn("12a4", str(caught.exception))

    def test_shared_code_error_names_slots_only(self):
        with self.assertRaises(LockCodeError) as caught:
            validate({"1": {"code": "1234"}, "2": {"code": "1234"}})
        self.assertNotIn("1234", str(caught.exception))


if __name__ == "__main__":
    unittest.main()
