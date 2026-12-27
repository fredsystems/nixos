"""Apply declared Z-Wave lock user codes through zwave-js-server.

Every declared lock is made to hold exactly the declared codes: a slot whose
code or status differs is written, and -- with prune on -- a slot the lock
holds but the declaration does not name is cleared. Each write is read back
and compared, because a lock that accepts a Set and stores nothing is a lock
that silently will not open.

Usage: zwave-js-lock-codes [--dry-run] DECLARATION CODES.

DECLARATION is a JSON file in the Nix store, so it holds no codes:
  {"url": "ws://127.0.0.1:3000", "timeout": 300,
   "nodes": [102, 109], "prune": false}

CODES is a secret file, read at runtime and never written anywhere:
  {"<slot>": {"name": "<who>", "code": "<digits>"}}

The same codes go on every declared lock. That is the point of declaring them
here rather than at a keypad: one list, one place, and a code removed from it
is gone from every door.

NOTHING HERE EVER LOGS A CODE. Slots are named by number and by `name`, and
the digits exist only in memory and on the wire. zwave-js marks the value
`secret`, so it does not log them either.
"""

import asyncio
import json
import logging
import sys
import time

import websockets

log = logging.getLogger("zwave-js-lock-codes")

USER_CODE_CC = 99

# zwave-js's UserIDStatus. Available is an empty slot; Enabled is a code that
# opens the door. The rest are not states this manages -- a lock put into one
# of them by other means is reported, never silently overwritten.
AVAILABLE = 0
ENABLED = 1
STATUS_NAMES = {
    0: "available",
    1: "enabled",
    2: "disabled",
    3: "messaging",
    4: "passage mode",
    254: "status not available",
}

# The Kwikset 910 reports these in the value metadata of userCode[n]; they are
# asserted against the lock's own metadata at run time rather than trusted.
MIN_LENGTH = 4
MAX_LENGTH = 10

# A sleeping battery lock on a mesh drops the occasional frame, which is not
# the same thing as a lock that cannot be reached at all.
READ_ATTEMPTS = 3
RETRY_DELAY = 2


class LockCodeError(Exception):
    pass


def validate(codes, slots=None, min_length=MIN_LENGTH, max_length=MAX_LENGTH):
    """Reject a declaration a lock would refuse, or that would not open.

    Returns the codes keyed by int slot. `slots` is how many the lock has,
    when known.
    """
    parsed = {}
    for slot, entry in codes.items():
        try:
            number = int(slot)
        except (TypeError, ValueError):
            raise LockCodeError(f"slot {slot!r} is not a number") from None
        if number < 1:
            raise LockCodeError(f"slot {number}: slots start at 1")
        if slots is not None and number > slots:
            raise LockCodeError(f"slot {number}: the lock has {slots} slots")
        if not isinstance(entry, dict) or "code" not in entry:
            raise LockCodeError(f"slot {number}: needs a code")
        code = entry["code"]
        name = entry.get("name") or f"slot {number}"
        # "slot 3 (fred)" when it is named, plain "slot 3" when it is not,
        # rather than "slot 3 (slot 3)".
        label = f"slot {number}" if name == f"slot {number}" else f"slot {number} ({name})"
        # isascii as well as isdigit: str.isdigit() is true of "\u00b2" and of
        # every other Unicode digit, none of which is a key on a keypad. A
        # code is sent to the lock as ASCII, so a declaration holding one of
        # those would pass here and fail at the lock -- after a prune.
        if not isinstance(code, str) or not (code.isascii() and code.isdigit()):
            raise LockCodeError(f"{label}: the code must be ASCII digits")
        if not min_length <= len(code) <= max_length:
            raise LockCodeError(
                f"{label}: the code is {len(code)} digits, "
                f"the lock takes {min_length} to {max_length}"
            )
        # "1" and "01" are the same slot. Taking the last silently drops a
        # code the declaration asks for, and nothing downstream could tell.
        if number in parsed:
            raise LockCodeError(
                f"slot {number} is declared twice (as {slot!r} and another spelling of it)"
            )
        parsed[number] = {"name": name, "code": code}
    duplicates = {}
    for number, entry in parsed.items():
        duplicates.setdefault(entry["code"], []).append(number)
    for shared in duplicates.values():
        if len(shared) > 1:
            raise LockCodeError(
                f"slots {sorted(shared)} share one code; a lock cannot tell them apart"
            )
    return parsed


def satisfied(held, entry):
    """Whether the lock already holds exactly this code, and will open for it.

    A slot holding the right digits but not Enabled is not satisfied: the code
    is there and the door does not open, which is the worst of both.
    """
    return held.get("status") == ENABLED and held.get("code") == entry["code"]


def plan(current, wanted, prune=False):
    """Slots to write and to clear on one lock.

    `current` maps int slot -> {"status", "code"} as the lock reports it, and
    `wanted` is validate()'s output. A code the lock reports as empty, or
    different, is written. A slot the lock holds that is not declared is
    cleared only with prune. Returns (write, clear) as sorted slot lists.
    """
    write = [
        slot
        for slot, entry in sorted(wanted.items())
        if not satisfied(current.get(slot, {}), entry)
    ]
    clear = []
    if prune:
        clear = sorted(
            slot
            for slot, held in current.items()
            if slot not in wanted and held.get("status") != AVAILABLE
        )
    return write, clear


class Server:
    def __init__(self, ws):
        self.ws = ws
        self.next_id = 0

    async def call(self, command, **fields):
        self.next_id += 1
        mid = str(self.next_id)
        await self.ws.send(json.dumps({"messageId": mid, "command": command, **fields}))
        while True:
            msg = json.loads(await asyncio.wait_for(self.ws.recv(), 120))
            if msg.get("messageId") == mid:
                if not msg.get("success"):
                    raise LockCodeError(
                        f"{command}: {msg.get('errorCode')} "
                        f"{msg.get('message') or msg.get('zwaveErrorMessage') or ''}".strip()
                    )
                return msg.get("result") or {}

    async def cc(self, node, method, *args):
        return (
            await self.call(
                "endpoint.invoke_cc_api",
                nodeId=node,
                endpoint=0,
                commandClass=USER_CODE_CC,
                methodName=method,
                args=list(args),
            )
        ).get("response")


async def connect(url, timeout):
    """zwave-js-server, once its driver is ready (it accepts connections
    only then)."""
    deadline = time.monotonic() + timeout
    while True:
        try:
            ws = await websockets.connect(url, max_size=None)
            version = json.loads(await asyncio.wait_for(ws.recv(), 30))
            server = Server(ws)
            await server.call("set_api_schema", schemaVersion=version["maxSchemaVersion"])
            return server
        except (OSError, websockets.WebSocketException, asyncio.TimeoutError) as err:
            if time.monotonic() > deadline:
                raise LockCodeError(f"zwave-js-server at {url} never answered: {err}") from None
            await asyncio.sleep(5)


def slots_to_read(slots, wanted, prune=False):
    """Which of the lock's slots have to be asked for.

    Every read is a separate round trip to a battery deadbolt that has to be
    woken for it, and a 910 has thirty slots. Without prune the only slots
    that can produce a change are the declared ones, so those are all that is
    read. With prune on, a slot cannot be found to be undeclared without
    looking at it, so every slot is read.
    """
    if prune:
        return list(range(1, slots + 1))
    return sorted(slot for slot in wanted if slot <= slots)


async def read_slots(server, node, slots):
    """What the lock holds for `slots`, as slot -> {"status", "code"}.

    A slot is retried before it is called a failure: these are sleeping
    battery devices on a mesh, and one lost frame is not a broken lock.
    """
    held = {}
    for slot in slots:
        for attempt in range(1, READ_ATTEMPTS + 1):
            reply = await server.cc(node, "get", slot)
            if reply is not None:
                break
            if attempt < READ_ATTEMPTS:
                log.warning(
                    "node %s slot %s: no answer, retrying (%d/%d)",
                    node,
                    slot,
                    attempt,
                    READ_ATTEMPTS,
                )
                await asyncio.sleep(RETRY_DELAY)
        else:
            raise LockCodeError(
                f"node {node} slot {slot}: the lock did not answer "
                f"{READ_ATTEMPTS} times; is it awake and in range?"
            )
        held[slot] = {"status": reply.get("userIdStatus"), "code": reply.get("userCode")}
    return held


async def limits(server, node):
    """The lock's own metadata for a code, so the declaration is checked
    against what this lock accepts rather than what the 910 happened to
    report when this was written."""
    meta = await server.call(
        "node.get_value_metadata",
        nodeId=node,
        valueId={
            "commandClass": USER_CODE_CC,
            "endpoint": 0,
            "property": "userCode",
            "propertyKey": 1,
        },
    )
    return (
        meta.get("minLength") or MIN_LENGTH,
        meta.get("maxLength") or MAX_LENGTH,
    )


async def apply_node(server, node, codes, prune=False, dry_run=False):
    """Make one lock hold exactly the declared codes. Returns the changes."""
    changes = 0
    verb = "would " if dry_run else ""
    slots = await server.cc(node, "getUsersCount")
    if not slots:
        raise LockCodeError(f"node {node} reports no user code slots; is it a lock?")
    low, high = await limits(server, node)
    wanted = validate(codes, slots, low, high)
    held = await read_slots(server, node, slots_to_read(slots, wanted, prune))

    # A slot in one of the states this does not set was put there by other
    # means -- a keypad, or an app -- so say so plainly. It is still access,
    # so prune does clear it; the clear line below reports that.
    for slot, entry in sorted(held.items()):
        status = entry.get("status")
        if status not in (AVAILABLE, ENABLED):
            log.warning(
                "node %s slot %s: %s, which is not a state this sets",
                node,
                slot,
                STATUS_NAMES.get(status, status),
            )

    write, clear = plan(held, wanted, prune)
    for slot in clear:
        if not dry_run:
            await server.cc(node, "clear", slot)
        log.info("node %s slot %s: %sclear (undeclared)", node, slot, verb)
        changes += 1
    for slot in write:
        if not dry_run:
            await server.cc(node, "set", slot, ENABLED, wanted[slot]["code"])
        log.info("node %s slot %s (%s): %sset", node, slot, wanted[slot]["name"], verb)
        changes += 1

    if dry_run or not (write or clear):
        return changes
    # Read back the slots that were touched, over what was already read. A
    # lock that acknowledges a Set and stores nothing is the failure this
    # exists to catch, and nothing else reveals it.
    held.update(await read_slots(server, node, sorted(set(write) | set(clear))))
    still_write, still_clear = plan(held, wanted, prune)
    if still_write or still_clear:
        raise LockCodeError(
            f"node {node}: slots still differ after applying "
            f"(to set {still_write}, to clear {still_clear})"
        )
    return changes


async def apply(server, nodes, codes, prune=False, dry_run=False):
    """Make every declared lock hold exactly the declared codes.

    One unreachable lock does not stop the others. A deadbolt with a flat
    battery would otherwise hold every other door at its old codes -- and with
    prune on, that includes keeping a code that was meant to be revoked. Every
    lock is attempted; the run still fails afterwards, so the unit retries and
    the failure is not quietly swallowed.
    """
    changes = 0
    failed = []
    for node in sorted(nodes):
        try:
            changes += await apply_node(server, node, codes, prune, dry_run)
        except LockCodeError as err:
            log.error("node %s: %s", node, err)
            failed.append(node)
    if failed:
        others = "; the rest did" if len(failed) < len(nodes) else ""
        raise LockCodeError(
            f"{len(failed)} of {len(nodes)} locks did not take the declaration: "
            f"{failed}{others} (see the errors above)"
        )
    return changes


async def main_async(declaration, codes, dry_run):
    validate(codes)
    server = await connect(declaration["url"], declaration.get("timeout", 300))
    try:
        changes = await apply(
            server,
            declaration["nodes"],
            codes,
            declaration.get("prune", False),
            dry_run,
        )
    finally:
        await server.ws.close()
    log.info("done: %d changes%s", changes, " (dry run, none made)" if dry_run else "")


def main():
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    args = sys.argv[1:]
    dry_run = "--dry-run" in args
    args = [a for a in args if a != "--dry-run"]
    if len(args) != 2:
        log.error("usage: zwave-js-lock-codes [--dry-run] DECLARATION CODES")
        return 2
    with open(args[0]) as f:
        declaration = json.load(f)
    with open(args[1]) as f:
        codes = json.load(f)
    try:
        asyncio.run(main_async(declaration, codes, dry_run))
    except LockCodeError as err:
        log.error("%s", err)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
