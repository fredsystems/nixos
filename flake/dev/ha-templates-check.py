"""Statically check every Jinja template in a Home Assistant
configuration.yaml, and in the YAML dashboards given after it (their cards'
templates, Mushroom's for one, are rendered by Home Assistant too).

Two defects, both invisible to Home Assistant's own check_config:

1. A syntax error. check_config does not fully parse templates in scripts and
   automations, so one (a template nested in another's braces) only shows
   when the script loads. Every string containing {{ or {% is parsed here.

2. An accumulator assigned inside a {% for %}. Jinja scopes a `set` to the
   loop, so `{% set p = p + [x] %}` inside one is discarded at {% endfor %}
   and the template silently returns a short answer -- no error, no warning.
   This cost corehub's vacation readiness check every open door and window
   for the whole of the first trip: the eleven Alarm.com contacts were
   gathered in a loop and then thrown away, while the lock, garage and alarm
   checks beside them worked, because `if` is not a new scope. The fix is a
   namespace, as presence-simulation.nix and vacation.nix now use.

   The test is self-reference: an assignment inside a loop whose target name
   also appears in its own value. Accumulating into a loop-scoped name is
   always a bug, whereas a loop-local temporary (`{% set t = f(item) %}`,
   used in the same iteration) is both legitimate and common, so this flags
   the first and leaves the second alone.
"""

import sys

import jinja2
from jinja2 import nodes
import yaml


class Loader(yaml.SafeLoader):
    pass


# !secret, !include and the like: their values are not templates.
Loader.add_multi_constructor("!", lambda loader, suffix, node: None)


def names_read(node):
    """Every name loaded anywhere under node."""
    return {
        n.name for n in node.find_all(nodes.Name) if n.ctx == "load"
    }


def lost_accumulators(tree):
    """Names that a {% set %} inside a {% for %} accumulates into, which the
    loop then discards. A namespace assignment is nodes.NSRef, not nodes.Name,
    so it is not reported."""
    lost = set()
    for loop in tree.find_all(nodes.For):
        # Assignments in the loop's own body, not in a nested loop's: a
        # nested one is reported against that loop on its own pass.
        for assign in loop.find_all(nodes.Assign):
            targets = [
                t.name
                for t in assign.target.find_all(nodes.Name)
                if t.ctx == "store"
            ]
            if isinstance(assign.target, nodes.Name):
                targets.append(assign.target.name)
            read = names_read(assign.node)
            lost.update(name for name in targets if name in read)
    return lost


def walk(value, path, errors, env):
    if isinstance(value, dict):
        for key, item in value.items():
            walk(item, f"{path}.{key}", errors, env)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            walk(item, f"{path}[{index}]", errors, env)
    elif isinstance(value, str) and ("{{" in value or "{%" in value):
        try:
            tree = env.parse(value)
        except jinja2.TemplateSyntaxError as err:
            errors.append(f"{path}: {err.message}: {value!r}")
            return
        for name in sorted(lost_accumulators(tree)):
            errors.append(
                f"{path}: `{name}` is accumulated inside a {{% for %}}, so the "
                f"loop discards it; use a namespace: {value!r}"
            )


def main():
    env = jinja2.Environment(extensions=["jinja2.ext.loopcontrols", "jinja2.ext.do"])
    errors = []
    for name in sys.argv[1:]:
        with open(name) as f:
            config = yaml.load(f, Loader=Loader)
        walk(config, name, errors, env)
    for error in errors:
        print(error)
    print(f"{len(errors)} template errors")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
