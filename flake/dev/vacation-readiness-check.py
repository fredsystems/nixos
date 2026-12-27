"""Checks what corehub's vacation readiness report says
(hosts/linux/corehub/home-automation/vacation.nix,
agent-docs/plans/PLAN_15_VACATION_MODE.md 15.8 and 15.10).

Argument: the generated configuration.yaml. The report's problem list is
taken from script.vacation_readiness as deployed, not from a copy, and
rendered with plain Jinja, which Home Assistant's templates are built on; it
uses nothing of Home Assistant's own but states, is_state, state_attr,
now and as_timestamp, all stubbed here.

This exists because the report is the one thing standing between the owner
and leaving the house open for a week, and because a template that returns a
short answer does so silently. The first trip's "Closed, locked and armed"
push could not have reported an open door or window: the contacts were
gathered into a list inside a {% for %}, which Jinja discards at {% endfor %}.
ha-templates-check.py now rejects that shape anywhere; this checks the
report's actual answers, including that every contact reaches the list.

The phase matters: ten minutes before leaving the owner is still inside, so
the front door is open, the garage is about to be, and Away has not armed
yet -- naming any of those then would be noise on every trip. So `prearm`
must report the windows and stay quiet about the lock, the garage and the
alarm, while `entry` must report all of them.
"""

import ast
import datetime
import re
import sys

import jinja2
from jinja2 import nodes
import yaml

NOW = datetime.datetime(2026, 12, 30, 17, 5, 0)
FUTURE = NOW + datetime.timedelta(days=5)
PAST = NOW - datetime.timedelta(days=1)

END = "input_datetime.vacation_end"
GARAGE = "cover.garage_door"
ALARM = "alarm_control_panel.alarm_panel"


class Loader(yaml.SafeLoader):
    pass


Loader.add_multi_constructor("!", lambda loader, suffix, node: None)


class Alerts:
    """What shell_command.vacation_readiness_alerts returns."""

    def __init__(self, returncode=0, stdout=""):
        self.returncode = returncode
        self.stdout = stdout


def locks_named(template):
    """Every lock the template checks, in the order it checks them. Read from
    the template rather than listed here, so adding a deadbolt to
    hosts/linux/corehub/home-automation/devices.nix extends this check
    instead of breaking it, and so a lock dropped from the report is caught.
    The phrase must match the module's, which builds it from the door's own
    name."""
    found = []
    for entity, phrase in re.findall(
        r"is_state\('(lock\.[a-z0-9_]+)', 'locked'\)[^']*'(the [a-z ]+) is ",
        template,
    ):
        found.append((entity, phrase))
    return found


def problems_template(config):
    """The problem-list template, and the contacts its loop walks."""
    sequence = config["script"]["vacation_readiness"]["sequence"]
    text = next(
        step["variables"]["report"]["problems"]
        for step in sequence
        if "variables" in step
    )
    tree = jinja2.Environment().parse(text)
    loops = list(tree.find_all(nodes.For))
    if len(loops) != 1:
        raise SystemExit(
            f"expected exactly one loop in the report, found {len(loops)}"
        )
    return text, loops[0].iter.as_const()


def render(template, phase, states, attrs, alerts):
    env = jinja2.Environment()
    env.globals.update(
        states=lambda e: states.get(e, "off"),
        is_state=lambda e, s: states.get(e, "off") == s,
        state_attr=lambda e, a: attrs.get((e, a)),
        now=lambda: NOW,
        as_timestamp=lambda d: d.timestamp(),
        phase=phase,
        alerts=alerts,
    )
    return ast.literal_eval(env.from_string(template).render().strip())


def main(path):
    config = yaml.load(open(path), Loader=Loader)
    template, contacts = problems_template(config)
    if len(contacts) < 2:
        raise SystemExit(f"expected several contacts, found {contacts}")

    locks = locks_named(template)
    if not locks:
        raise SystemExit("the report checks no lock at all")

    shut = {GARAGE: "closed", ALARM: "armed_home"}
    shut.update({entity: "locked" for entity, _ in locks})
    attrs = {(END, "timestamp"): FUTURE.timestamp()}
    for contact in contacts:
        attrs[(contact, "friendly_name")] = contact.split(".")[1].replace(
            "_", " "
        ).title()

    first, second = contacts[0], contacts[1]
    names = [attrs[(first, "friendly_name")], attrs[(second, "friendly_name")]]
    open_house = dict(
        shut,
        **{
            first: "on",
            second: "on",
            GARAGE: "open",
            ALARM: "disarmed",
        },
        **{entity: "unlocked" for entity, _ in locks},
    )

    cases = [
        ("prearm, shut", "prearm", shut, attrs, Alerts(), []),
        ("entry, shut and armed", "entry", shut, attrs, Alerts(), []),
        # The regression test for the discarded accumulator: every open
        # contact must appear, and the phase must gate the rest.
        (
            "prearm, two contacts open",
            "prearm",
            open_house,
            attrs,
            Alerts(),
            [f"{names[0]} open", f"{names[1]} open"],
        ),
        (
            "entry, two contacts open and the house unlocked",
            "entry",
            open_house,
            attrs,
            Alerts(),
            [
                f"{names[0]} open",
                f"{names[1]} open",
                "the garage door is open",
                "the alarm is disarmed",
            ]
            + [f"{phrase} is unlocked" for _, phrase in locks],
        ),
        # A contact that is neither on nor off is reported as it reads,
        # rather than silently passing as shut.
        (
            "entry, a contact unavailable",
            "entry",
            dict(shut, **{first: "unavailable"}),
            attrs,
            Alerts(),
            [f"{names[0]} unavailable"],
        ),
        (
            "entry, return time in the past",
            "entry",
            shut,
            {(END, "timestamp"): PAST.timestamp()},
            Alerts(),
            ["the return time is not in the future"],
        ),
        (
            "entry, return time unset",
            "entry",
            shut,
            {},
            Alerts(),
            ["the return time is not in the future"],
        ),
        (
            "entry, Alertmanager unreachable",
            "entry",
            shut,
            attrs,
            Alerts(returncode=7),
            ["Alertmanager could not be asked for alerts"],
        ),
        (
            "entry, an alert firing",
            "entry",
            shut,
            attrs,
            Alerts(stdout="SmartDriveHot (fredhub)"),
            ["alerts: SmartDriveHot (fredhub)"],
        ),
    ]

    failures = []
    for label, phase, states, case_attrs, alerts, want in cases:
        got = render(template, phase, states, case_attrs, alerts)
        if sorted(got) != sorted(want):
            failures.append(f"{label}:\n  want {sorted(want)}\n  got  {sorted(got)}")
        else:
            print(f"ok  {label}: {got}")

    # Every lock on its own: each must be reported by name when it is not
    # locked, and only on entry -- ten minutes before leaving the owner is
    # still inside and every door is open, so naming one then is noise.
    for entity, phrase in locks:
        unlocked = dict(shut, **{entity: "unlocked"})
        got = render(template, "entry", unlocked, attrs, Alerts())
        want = [f"{phrase} is unlocked"]
        if got != want:
            failures.append(f"lock {entity} on entry:\n  want {want}\n  got  {got}")
        got = render(template, "prearm", unlocked, attrs, Alerts())
        if got != []:
            failures.append(f"lock {entity} on prearm:\n  want []\n  got  {got}")
    print(f"ok  all {len(locks)} locks reported by name on entry, silent on prearm")

    # Every contact must be able to reach the list, not just the two above.
    for contact in contacts:
        got = render(
            template, "prearm", dict(shut, **{contact: "on"}), attrs, Alerts()
        )
        want = [f"{attrs[(contact, 'friendly_name')]} open"]
        if got != want:
            failures.append(f"contact {contact}:\n  want {want}\n  got  {got}")
    print(f"ok  all {len(contacts)} contacts reach the report")

    for failure in failures:
        print(f"FAIL {failure}")
    print(f"{len(failures)} readiness failures")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
