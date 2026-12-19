"""Draws corehub's presence-simulation plan for every weekday many times and
checks the day each describes (agent-docs/plans/PLAN_15_VACATION_MODE.md,
15.7; hosts/linux/corehub/home-automation/presence-simulation.nix).

Argument: a JSON file of {plan, expected, all}, the module's templates and
its lights. The templates are rendered with plain Jinja, which is what Home
Assistant's are built on; they use nothing of Home Assistant's own but
now().
"""

import ast
import datetime
import json
import random
import sys

import jinja2

DRAWS = 400


def hm(text):
    h, m = text.split(":")
    return int(h) * 60 + int(m)


# 2026-12-14 is a Monday: isoweekday 1 to 7 over the week.
MONDAY = datetime.date(2026, 12, 14)

# Weekday -> (wake window, Good Night window), as the plan in 15.7.
WINDOWS = {
    1: (("04:45", "05:30"), ("19:00", "20:45")),
    2: (("04:45", "05:30"), ("19:00", "20:45")),
    3: (("04:45", "05:30"), ("19:00", "20:45")),
    4: (("04:45", "05:30"), ("19:00", "20:45")),
    5: (("04:45", "05:30"), ("19:45", "21:45")),
    6: (("04:40", "06:15"), ("20:30", "22:30")),
    7: (("04:40", "06:15"), ("19:15", "21:00")),
}


def main(path):
    spec = json.load(open(path))
    lights = set(spec["all"])
    env = jinja2.Environment()
    plan = env.from_string(spec["plan"])
    expected = env.from_string(spec["expected"])
    failures = []

    def fail(day, draw, why, events):
        failures.append(f"weekday {day}, draw {draw}: {why}\n  {events}")

    def want(events, m):
        return set(ast.literal_eval(expected.render(events=events, m=m)))

    for day in range(1, 8):
        date = MONDAY + datetime.timedelta(days=day - 1)
        start = datetime.datetime.combine(date, datetime.time(0, 0, 30))
        (wake_a, wake_b), (gn_a, gn_b) = WINDOWS[day]
        wakes, nights = set(), set()
        for draw in range(DRAWS):
            random.seed(day * 100_000 + draw)
            events = ast.literal_eval(plan.render(now=lambda: start))

            ms = [e["m"] for e in events]
            if ms != sorted(ms) or not all(0 <= m < 1440 for m in ms):
                fail(day, draw, "events out of order or outside the day", events)
                continue
            used = {x for e in events for x in e["on"] + e["off"]}
            if not used <= lights:
                fail(day, draw, f"lights outside the set: {used - lights}", events)

            # The expected-state template against a replay of the events,
            # with its rule: what was on, less what goes off, plus what comes
            # on that was not already on.
            on = set()
            for m in sorted(set(ms)):
                for e in events:
                    if e["m"] == m:
                        on = (on - set(e["off"])) | (set(e["on"]) - on)
                if want(events, m) != on:
                    fail(day, draw, f"at minute {m} the template has {want(events, m)}, the replay {on}", events)
                    break

            first_on = next(e["m"] for e in events if e["on"])
            if not hm(wake_a) <= first_on <= hm(wake_b):
                fail(day, draw, f"wakes at {first_on}, outside {wake_a}-{wake_b}", events)
            wakes.add(first_on)

            all_off = [e["m"] for e in events if set(e["off"]) == lights]
            if not all_off or not hm(gn_a) <= all_off[-1] <= hm(gn_b):
                fail(day, draw, f"Good Night at {all_off}, outside {gn_a}-{gn_b}", events)
            else:
                nights.add(all_off[-1])
                # Good Night leaves everything off, but for a trip or a
                # night light drawn into the same minute.
                gn = all_off[-1]
                same_minute = {x for e in events if e["m"] == gn for x in e["on"]}
                after = want(events, gn) - same_minute
                if after:
                    fail(day, draw, f"{after} on just after Good Night", events)

            if want(events, 1439):
                fail(day, draw, f"{want(events, 1439)} still on at midnight", events)
            if not want(events, first_on):
                fail(day, draw, "nothing on at waking", events)
            if day <= 5 and want(events, hm("12:00")):
                fail(day, draw, f"{want(events, hm('12:00'))} on at noon on a workday", events)
            if day >= 6 and not want(events, hm("09:00")):
                fail(day, draw, "nothing on at 09:00 on a weekend", events)

        # Wide windows drawn uniformly: a day that repeats is a broken draw.
        if len(wakes) < 20 or len(nights) < 20:
            failures.append(f"weekday {day}: only {len(wakes)} wake and {len(nights)} Good Night times in {DRAWS} draws")

    if failures:
        print(f"{len(failures)} presence-simulation failures; the first ten:", file=sys.stderr)
        for f in failures[:10]:
            print(f, file=sys.stderr)
        sys.exit(1)
    print(f"presence-simulation OK: {DRAWS} plans for each of 7 weekdays")


main(sys.argv[1])
