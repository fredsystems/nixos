"""Unit tests for lock_codes.py's planning and validation, which decide every
change made to a lock; the zwave-js calls around them are thin.

A wrong answer here is a door that does not open, or one that opens for a code
that was meant to be gone, so the cases are deliberately exhaustive about the
boundaries: an empty slot, a changed code, a disabled slot, pruning.
"""

import unittest
import unittest.mock

import lock_codes
from lock_codes import (
    AVAILABLE,
    ENABLED,
    LockCodeError,
    apply,
    apply_node,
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
        with self.assertRaisesRegex(LockCodeError, "must be ASCII digits"):
            validate({"1": {"code": "12a4"}})

    def test_rejects_a_code_that_is_not_a_string(self):
        # JSON numbers lose leading zeros, so 0123 would reach the lock as 123.
        with self.assertRaisesRegex(LockCodeError, "must be ASCII digits"):
            validate({"1": {"code": 1234}})

    def test_rejects_unicode_digits(self):
        # str.isdigit() is true of these, and none of them is a key on a
        # keypad; the code reaches the lock as ASCII.
        for code in ("\u00b2\u00b2\u00b2\u00b2", "\u0661\u0662\u0663\u0664", "\uff11\uff12\uff13\uff14"):
            with self.subTest(code=code):
                with self.assertRaisesRegex(LockCodeError, "must be ASCII digits"):
                    validate({"1": {"code": code}})

    def test_accepts_a_leading_zero(self):
        self.assertEqual(validate({"1": {"code": "0123"}})[1]["code"], "0123")

    def test_rejects_a_slot_declared_twice_under_two_spellings(self):
        # "1" and "01" are the same slot; keeping the last silently drops a
        # code the declaration asks for.
        with self.assertRaisesRegex(LockCodeError, "slot 1 is declared twice"):
            validate({"1": {"code": "1234"}, "01": {"code": "5678"}})

    def test_a_lone_padded_slot_is_fine(self):
        self.assertEqual(sorted(validate({"01": {"code": "1234"}})), [1])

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


class FakeLock:
    """A lock that answers the three User Code calls this module makes.

    `stores` is the interesting knob: a lock that acknowledges a Set and keeps
    nothing is exactly the failure the read-back exists to catch, and it is
    indistinguishable from success without one. `deaf` slots never answer a
    read, which is how a sleeping or flat-battery deadbolt behaves.
    """

    def __init__(self, slots=30, held=None, stores=True, deaf=()):
        self.slots = slots
        self.held = dict(held or {})
        self.stores = stores
        self.deaf = set(deaf)
        self.sets = []
        self.clears = []

    def get(self, slot):
        if slot in self.deaf:
            return None
        entry = self.held.get(slot)
        if entry is None:
            return {"userIdStatus": AVAILABLE, "userCode": ""}
        return {"userIdStatus": entry[1], "userCode": entry[0]}

    def set(self, slot, status, code):
        self.sets.append((slot, code))
        if self.stores:
            self.held[slot] = (code, status)

    def clear(self, slot):
        self.clears.append(slot)
        if self.stores:
            self.held.pop(slot, None)


class FakeServer:
    """Stands in for Server: same two methods apply() reaches through."""

    def __init__(self, locks, min_length=4, max_length=10):
        self.locks = locks
        self.min_length = min_length
        self.max_length = max_length

    async def cc(self, node, method, *args):
        lock = self.locks[node]
        if method == "getUsersCount":
            return lock.slots
        if method == "get":
            return lock.get(*args)
        if method == "set":
            return lock.set(*args)
        if method == "clear":
            return lock.clear(*args)
        raise AssertionError(f"unexpected call {method}")

    async def call(self, command, **fields):
        assert command == "node.get_value_metadata", command
        return {"minLength": self.min_length, "maxLength": self.max_length}


class ApplyTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        # The retry sleep is real time; these tests do not need to wait it out.
        patcher = unittest.mock.patch.object(lock_codes, "RETRY_DELAY", 0)
        patcher.start()
        self.addCleanup(patcher.stop)

    async def test_sets_a_code_on_an_empty_lock(self):
        lock = FakeLock()
        server = FakeServer({109: lock})
        changes = await apply(server, [109], {"1": {"name": "household", "code": "1234"}})
        self.assertEqual(changes, 1)
        self.assertEqual(lock.sets, [(1, "1234")])
        self.assertEqual(lock.held[1], ("1234", ENABLED))

    async def test_changes_nothing_when_the_code_is_already_there(self):
        # The front door on the second run: this is what idempotence means
        # here, and a needless Set wakes the lock for nothing.
        lock = FakeLock(held={1: ("1234", ENABLED)})
        server = FakeServer({109: lock})
        changes = await apply(server, [109], {"1": {"name": "household", "code": "1234"}})
        self.assertEqual((changes, lock.sets, lock.clears), (0, [], []))

    async def test_read_back_catches_a_lock_that_stores_nothing(self):
        # The failure this module exists for: the Set is acknowledged, the
        # door still will not open, and only a read-back can tell.
        lock = FakeLock(stores=False)
        server = FakeServer({109: lock})
        with self.assertRaisesRegex(LockCodeError, "still differ after applying"):
            await apply_node(server, 109, {"1": {"name": "household", "code": "1234"}})
        self.assertEqual(lock.sets, [(1, "1234")])

    async def test_dry_run_sets_and_clears_nothing(self):
        lock = FakeLock(held={2: ("9999", ENABLED)})
        server = FakeServer({109: lock})
        changes = await apply(
            server, [109], {"1": {"code": "1234"}}, prune=True, dry_run=True
        )
        self.assertEqual(changes, 2)  # one to set, one to clear
        self.assertEqual((lock.sets, lock.clears), ([], []))
        self.assertEqual(lock.held, {2: ("9999", ENABLED)})

    async def test_prune_clears_an_undeclared_code(self):
        lock = FakeLock(held={1: ("1234", ENABLED), 7: ("5555", ENABLED)})
        server = FakeServer({109: lock})
        changes = await apply(server, [109], {"1": {"code": "1234"}}, prune=True)
        self.assertEqual((changes, lock.clears, lock.sets), (1, [7], []))

    async def test_an_unreachable_lock_does_not_block_the_others(self):
        # A flat battery on the front door must not leave the laundry room
        # door on its old codes -- with prune on, that would keep a revoked
        # code alive on a reachable lock.
        front = FakeLock(deaf={1})
        laundry = FakeLock()
        server = FakeServer({102: front, 109: laundry})
        with self.assertRaisesRegex(LockCodeError, r"1 of 2 locks did not take"):
            await apply(server, [102, 109], {"1": {"code": "1234"}})
        self.assertEqual(laundry.held[1], ("1234", ENABLED))

    async def test_the_failure_names_the_lock_that_failed(self):
        server = FakeServer({102: FakeLock(deaf={1}), 109: FakeLock()})
        with self.assertRaises(LockCodeError) as caught:
            await apply(server, [102, 109], {"1": {"code": "1234"}})
        self.assertIn("[102]", str(caught.exception))

    async def test_a_dropped_frame_is_retried_rather_than_failing(self):
        class Flaky(FakeLock):
            def get(self, slot):
                self.deaf.discard(slot)  # answers on the second attempt
                return super().get(slot)

        lock = Flaky(deaf={1})
        server = FakeServer({109: lock})
        changes = await apply(server, [109], {"1": {"code": "1234"}})
        self.assertEqual(changes, 1)

    async def test_rejects_a_node_that_is_not_a_lock(self):
        server = FakeServer({55: FakeLock(slots=0)})
        with self.assertRaisesRegex(LockCodeError, "no user code slots"):
            await apply_node(server, 55, {"1": {"code": "1234"}})

    async def test_validates_against_this_locks_own_length(self):
        server = FakeServer({109: FakeLock()}, min_length=6, max_length=6)
        with self.assertRaisesRegex(LockCodeError, "takes 6 to 6"):
            await apply_node(server, 109, {"1": {"code": "1234"}})

    async def test_reads_only_the_declared_slot_without_prune(self):
        # Thirty reads per lock is what made node 109 stop answering.
        reads = []

        class Counting(FakeLock):
            def get(self, slot):
                reads.append(slot)
                return super().get(slot)

        server = FakeServer({109: Counting()})
        await apply(server, [109], {"1": {"code": "1234"}})
        self.assertEqual(reads, [1, 1])  # the plan read, then the read-back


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
