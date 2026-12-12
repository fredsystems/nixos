#!/usr/bin/env bash
#
# check-alert-metrics.sh -- assert that every metric referenced by a Prometheus
# alerting rule actually has series in Prometheus.
#
# WHY THIS EXISTS
#
# Prometheus reports a rule whose expression matches nothing as health=ok. An
# empty result is not an error. A rule that references a metric which does not
# exist -- because an exporter was reconfigured, a collector flag was never
# passed, or an upstream renamed a metric family -- is therefore
# indistinguishable from a healthy rule that simply has nothing to complain
# about. It will never fire and nothing will ever say so.
#
# Five such rules accumulated in this repository before anyone noticed:
#
#   DockerUnitFlapping       node_systemd_unit_restart_total  (collector flag)
#   SDRServiceFailure        promtail_custom_*                (promtail removed)
#   FeederUpstreamFailure    promtail_custom_*                (promtail removed)
#   UltrafeederNoAircraft    readsb_stats_aircraft_with_pos   (renamed upstream)
#   UltrafeederNotReceiving  readsb_stats_messages            (renamed upstream)
#
# promtool check rules will not catch this: the expressions are all valid
# PromQL. promtool test rules catches it only for rules that have a test. This
# script is the backstop that catches it for all of them.
#
# Usage:
#   scripts/check-alert-metrics.sh [PROMETHEUS_BASE_URL]
#   BASE_REF=<base commit> scripts/check-alert-metrics.sh   (pull requests)
#
# With BASE_REF, a metric that this change newly references AND adds a
# producer for is reported PENDING instead of failing; see PENDING_METRICS.
#
# Exits 0 if all metrics resolve. Exits 1 if any referenced metric has no
# series, or if Prometheus is unreachable: a check that could not run is not a
# pass. It used to exit 0 with a SKIPPED notice there, which put a green tick
# on a PR whose rules had not been checked at all. The workflow runs on a
# self-hosted runner on the monitoring LAN, so unreachable means Prometheus or
# the network is down, which is worth a red run.
set -euo pipefail

PROM_URL="${1:-http://192.168.31.20:9090}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RULES_DIR="${REPO_ROOT}/modules/monitoring/master/alert-rules"

if [[ ! -d ${RULES_DIR} ]]; then
    echo "error: rules directory not found: ${RULES_DIR}" >&2
    exit 1
fi

# Tools first: the probe below is `if ! curl ...`, so a missing curl would
# read as "Prometheus unreachable". That is how this check passed in CI for
# weeks without running -- the self-hosted runner's PATH has no curl or
# python3, and the old SKIPPED path turned "command not found" into a pass.
tools=(curl python3)
[[ -z ${BASE_REF:-} ]] || tools+=(git)
for tool in "${tools[@]}"; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "error: ${tool} is not on PATH; the rules were NOT checked." >&2
        exit 1
    fi
done

# Reachability probe next, so an unreachable Prometheus is reported as that
# rather than as every metric being missing.
if ! curl -sfG --max-time 10 "${PROM_URL}/api/v1/status/buildinfo" >/dev/null 2>&1; then
    echo "error: Prometheus at ${PROM_URL} is unreachable; the rules were NOT checked." >&2
    echo "       This check needs the monitoring LAN (the self-hosted runner)." >&2
    exit 1
fi

echo "Prometheus: ${PROM_URL}"
echo "Rules:      ${RULES_DIR}"
echo

# Extract metric names from every expr: field. Done in python3 with only the
# standard library, because pyyaml is not available in this repo's dev shell
# and a regex over the expression text is sufficient for the shapes used here.
#
# Emits "metric<TAB>comma,separated,files" per line.
extract_metrics() {
    python3 - "$1" <<'PYEOF'
import os
import re
import sys

rules_dir = sys.argv[1]

# PromQL functions, aggregation operators, keywords and modifiers. These are
# bare identifiers in an expression but are not metric names.
RESERVED = {
    "abs", "absent", "absent_over_time", "avg", "avg_over_time", "bool",
    "bottomk", "by", "ceil", "changes", "clamp", "clamp_max", "clamp_min",
    "count", "count_over_time", "count_values", "day_of_month", "day_of_week",
    "day_of_year", "days_in_month", "delta", "deriv", "exp", "floor", "group",
    "group_left", "group_right", "histogram_quantile", "hour", "idelta",
    "ignoring", "increase", "irate", "label_join", "label_replace",
    "last_over_time", "ln", "log10", "log2", "max", "max_over_time", "min",
    "min_over_time", "minute", "month", "offset", "on", "or", "predict_linear",
    "present_over_time", "quantile", "quantile_over_time", "rate", "resets",
    "round", "scalar", "sgn", "sort", "sort_desc", "sqrt", "stddev",
    "stddev_over_time", "stdvar", "stdvar_over_time", "sum", "sum_over_time",
    "time", "timestamp", "topk", "unless", "vector", "without", "year",
    "and", "if", "atan2",
}

# Metric names with no underscore. Anything added here must be a real metric,
# not a label or keyword, or it will produce a spurious MISSING.
BARE_METRICS = {"up"}

metrics = {}

for name in sorted(os.listdir(rules_dir)):
    if not name.endswith((".yaml", ".yml")):
        continue
    path = os.path.join(rules_dir, name)
    if not os.path.isfile(path):
        continue

    text = open(path, encoding="utf-8").read()

    # Collect expr: values, including YAML block scalars (expr: | ...).
    exprs = []
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        m = re.match(r"^(\s*)expr:\s*(.*)$", lines[i])
        if not m:
            i += 1
            continue
        indent, rest = m.group(1), m.group(2).strip()
        if rest in ("|", ">", "|-", ">-", "|+", ">+"):
            block = []
            i += 1
            while i < len(lines):
                if lines[i].strip() == "":
                    block.append("")
                    i += 1
                    continue
                cur = len(lines[i]) - len(lines[i].lstrip())
                if cur <= len(indent):
                    break
                block.append(lines[i].strip())
                i += 1
            exprs.append(" ".join(block))
        else:
            # Possibly a multi-line plain scalar continued by deeper indent.
            buf = [rest]
            i += 1
            while i < len(lines):
                if lines[i].strip() == "":
                    break
                cur = len(lines[i]) - len(lines[i].lstrip())
                if cur <= len(indent) or re.match(r"^\s*\w+:", lines[i]):
                    break
                buf.append(lines[i].strip())
                i += 1
            exprs.append(" ".join(buf))

    for expr in exprs:
        # Drop label selectors wholesale: the identifiers inside them are label
        # names, not metrics. Also drop quoted strings and durations.
        cleaned = re.sub(r"\{[^{}]*\}", " ", expr)
        cleaned = re.sub(r'"[^"]*"', " ", cleaned)
        cleaned = re.sub(r"'[^']*'", " ", cleaned)
        cleaned = re.sub(r"\[[^\]]*\]", " ", cleaned)

        # Same reasoning, second syntax. Label names also appear as bare
        # identifiers inside the PARENTHESISED argument of a grouping or
        # vector-matching clause, which the brace strip above cannot see:
        #
        #   * on (host) group_left (running, expected, short_rev, ...)
        #     max by (host, running, expected, short_rev, ...) (nixos_deploy_info)
        #
        # The keywords themselves are in RESERVED, but their argument lists
        # were not removed, so every label named there leaked into the
        # identifier scan. The `"_" not in ident` heuristic below then silently
        # absorbed the ones without underscores (`running`, `expected`) while
        # reporting the ones with them (`short_rev`, `short_expected_rev`) as
        # MISSING metrics -- two permanent false positives that made this
        # script exit 1 on a clean tree.
        #
        # That matters more than the two names suggest: a checker that always
        # fails is one people learn to ignore, which is exactly how the five
        # rotted rules in the header comment accumulated in the first place.
        #
        # Safe against the empty-parens form (`on () group_left () min(...)`,
        # used in system-alerts, capacity-alerts and smart-alerts): the
        # [^()]* body matches the empty string, so only the clause itself is
        # consumed and the following expression is left intact. Verified
        # against all four grouping clauses currently in this directory.
        cleaned = re.sub(
            r"\b(?:by|without|on|ignoring|group_left|group_right)\s*\([^()]*\)",
            " ",
            cleaned,
        )

        for ident in re.findall(r"\b[a-zA-Z_][a-zA-Z0-9_:]*\b", cleaned):
            if ident in RESERVED:
                continue
            # Recording rules use a colon and are produced by this stack, so
            # they may legitimately not exist yet.
            if ":" in ident:
                continue
            # Metric names in this codebase contain an underscore, so requiring
            # one is a cheap way to drop label values and leftover keywords.
            # `up` is the exception that matters: it has no underscore and is
            # referenced by NodeDown, PrometheusTargetDown, LokiDown and
            # AlertmanagerDown, so without this allowlist the script silently
            # skipped the single most load-bearing metric in the rule set.
            if "_" not in ident and ident not in BARE_METRICS:
                continue
            metrics.setdefault(ident, set()).add(name)

for metric in sorted(metrics):
    print(f"{metric}\t{','.join(sorted(metrics[metric]))}")
PYEOF
}

METRIC_LIST="$(extract_metrics "${RULES_DIR}")"

if [[ -z ${METRIC_LIST} ]]; then
    echo "error: no metrics extracted -- the parser is probably broken" >&2
    exit 1
fi

# Metrics that legitimately have no series most of the time, because they are
# emitted only while the condition they describe is true. Their absence is the
# healthy state, so it must not be reported as a defect.
#
# Every entry needs a justification. Do not add a metric here to silence a
# genuine defect -- that defeats the entire purpose of this script.
#
#   fwupd_device_update_info
#     modules/monitoring/agent/node_exporter.nix emits one series per device
#     that has a pending firmware release. With no updates outstanding the
#     jq filter produces nothing. fwupd_updates_scrape_success is emitted on
#     every run and fwupd_updates_available on every successful one, and
#     both are checked normally, so a broken exporter is still caught.
#
#   github_flake_input_update_pr_open
#     github-ci-exporter emits one series per open update-<input> PR of a
#     tracked flake repository. With no update PR open -- the normal state
#     between weekly runs -- there is none. FlakeInputOutdated and
#     FlakeInputUpdateStuck use it as a join; the always-present
#     github_flake_input_locked_timestamp_seconds is checked normally.
#
#   github_flake_input_outdated_since_timestamp_seconds
#     Emitted only for tracked flake nodes that are behind upstream. With
#     every node current it is empty; FlakeInputOutdated needs nothing to
#     fire on then. github_flake_input_locked_timestamp_seconds, always
#     present for every tracked node, is checked normally.
#
#   github_flake_input_impact
#     Republished from the flake-input-watch status file, which lists only
#     inputs that are behind upstream. With every input up to date it is
#     empty, and before the watch first succeeds there is no file at all.
#     FlakeWatchStale covers the watch itself going quiet.
#
#   node_systemd_user_unit_failed
#     modules/monitoring/agent/systemd-user-units.sh emits one series per
#     failed systemd user unit. With every user unit healthy -- the normal
#     state across the fleet -- there is none. The collector's health series
#     that the rules use stay checked normally:
#     node_systemd_user_units_collector_ok and
#     node_systemd_user_units_timestamp_seconds are written on every run, and
#     node_systemd_user_manager_up once per listed user, of which every host
#     has at least one (modules/base/user.nix sets linger = true for every
#     user). Like everything here, that is a fleet-wide count(): it proves the
#     series exist somewhere, not on every host, and ignores their values.
#     Per-host coverage and collector health are the runtime rules' job --
#     SystemdUserUnitsMetricsMissing, SystemdUserUnitsMetricsStale,
#     SystemdUserUnitsCollectorFailing and SystemdUserManagerUnreachable.
#
#   github_scheduler_current_due_timestamp_seconds
#     github-ci-exporter's scheduler emits one series per task with an
#     occurrence in progress. Between occurrences -- the normal state for
#     most tasks most of the time, and possibly every task at once in live
#     mode -- there is none. GitHubSchedulerOccurrenceStuck needs nothing to
#     fire on then. The always-present github_scheduler_last_tick_timestamp_seconds
#     and github_scheduler_task_validation are checked normally, so a
#     scheduler that stopped publishing is still caught.
#
#   github_scheduler_phase
#     Same lifetime as github_scheduler_current_due_timestamp_seconds: one
#     series per task with an occurrence in progress, none between them.
#     GitHubSchedulerOccurrenceStuck only uses it to exclude observing
#     occurrences, which with no occurrence in progress have nothing to
#     exclude.
CONDITIONAL_METRICS=(
    fwupd_device_update_info
    github_scheduler_current_due_timestamp_seconds
    github_scheduler_phase
    github_flake_input_update_pr_open
    github_flake_input_outdated_since_timestamp_seconds
    github_flake_input_impact
    node_systemd_user_unit_failed
)

is_conditional() {
    local needle="$1" entry
    for entry in "${CONDITIONAL_METRICS[@]}"; do
        [[ ${entry} == "${needle}" ]] && return 0
    done
    return 1
}

# Metrics a pull request introduces together with their producer. A PR that
# adds a collector and the rule that reads it cannot have the series in
# Prometheus before it is deployed, so on a PR (BASE_REF set to the base
# commit) a metric with no series is PENDING rather than MISSING when BOTH:
#
#   * no rule on the base commit references it (new in this PR), and
#   * the PR adds a line naming it outside the alert-rules directory (its
#     producer: a collector, an exporter flag, a scrape job).
#
# Everything else stays strict: a typo in a new rule has no producer in the
# diff, a metric rules on main already used is never pending, and runs
# without BASE_REF (workflow_dispatch) check everything.
PENDING_METRICS=()
if [[ -n ${BASE_REF:-} ]]; then
    git -C "${REPO_ROOT}" rev-parse --verify --quiet "${BASE_REF}^{commit}" >/dev/null || {
        echo "error: BASE_REF ${BASE_REF} is not a commit in this checkout (fetch-depth?)" >&2
        exit 1
    }
    rules_rel="${RULES_DIR#"${REPO_ROOT}"/}"
    base_rules="$(mktemp -d)"
    trap 'rm -rf "${base_rules}"' EXIT
    base_tree="$(git -C "${REPO_ROOT}" ls-tree "${BASE_REF}" -- "${rules_rel}/")" || {
        echo "error: could not list ${rules_rel} at ${BASE_REF}" >&2
        exit 1
    }
    while IFS=$'\t' read -r meta path; do
        [[ ${meta} == *" blob "* ]] || continue
        case "${path}" in *.yaml | *.yml) ;; *) continue ;; esac
        git -C "${REPO_ROOT}" show "${BASE_REF}:${path}" >"${base_rules}/${path##*/}" || {
            echo "error: could not read ${path} at ${BASE_REF}" >&2
            exit 1
        }
    done <<<"${base_tree}"
    base_metrics="$(extract_metrics "${base_rules}" | cut -f1)"
    added_lines="$(git -C "${REPO_ROOT}" diff "${BASE_REF}...HEAD" -- . ":(exclude)${rules_rel}")" || {
        echo "error: could not diff against ${BASE_REF}" >&2
        exit 1
    }
    added_lines="$(grep '^+' <<<"${added_lines}" | grep -v '^+++' || true)"
    while IFS=$'\t' read -r metric _; do
        [[ -n ${metric} ]] || continue
        grep -qxF -- "${metric}" <<<"${base_metrics}" && continue
        grep -qw -- "${metric}" <<<"${added_lines}" && PENDING_METRICS+=("${metric}")
    done <<<"${METRIC_LIST}"
fi

is_pending() {
    local needle="$1" entry
    for entry in "${PENDING_METRICS[@]}"; do
        [[ ${entry} == "${needle}" ]] && return 0
    done
    return 1
}

missing=0
total=0
conditional=0
pending=0

while IFS=$'\t' read -r metric files; do
    [[ -z ${metric} ]] && continue
    total=$((total + 1))

    response="$(curl -sG --max-time 15 "${PROM_URL}/api/v1/query" \
        --data-urlencode "query=count(${metric})" || echo '')"

    if [[ -z ${response} ]]; then
        printf '  %-8s %-52s %s\n' "ERROR" "${metric}" "query failed (${files})"
        missing=$((missing + 1))
        continue
    fi

    # Any unexpected payload shape must yield "query-error" rather than raise:
    # this runs under `set -e`, so an uncaught KeyError or IndexError would
    # abort the whole script and silently skip every remaining metric.
    count="$(printf '%s' "${response}" | python3 -c '
import json
import sys

try:
    payload = json.load(sys.stdin)
    if payload.get("status") != "success":
        raise ValueError("non-success status")
    result = payload.get("data", {}).get("result", [])
    print(result[0]["value"][1] if result else "0")
except Exception:
    print("query-error")
')"

    if [[ ${count} == "query-error" ]]; then
        printf '  %-8s %-52s %s\n' "ERROR" "${metric}" "(${files})"
        missing=$((missing + 1))
    elif [[ ${count} == "0" ]]; then
        if is_conditional "${metric}"; then
            printf '  %-8s %-52s %s\n' "COND" "${metric}" "absent while condition is false (${files})"
            conditional=$((conditional + 1))
        elif is_pending "${metric}"; then
            printf '  %-8s %-52s %s\n' "PENDING" "${metric}" "new in this PR with its producer; exists once deployed (${files})"
            pending=$((pending + 1))
        else
            printf '  %-8s %-52s %s\n' "MISSING" "${metric}" "(${files})"
            missing=$((missing + 1))
        fi
    else
        printf '  %-8s %-52s series=%s\n' "OK" "${metric}" "${count}"
    fi
done <<<"${METRIC_LIST}"

echo
echo "Checked ${total} metric(s); ${missing} unresolved, ${conditional} conditionally absent, ${pending} pending deploy."

if ((missing > 0)); then
    cat <<'EOF'

FAILED: at least one alerting rule references a metric with no series.

Such a rule is reported health=ok by Prometheus and will never fire. Either
fix the metric name, enable the exporter or collector that produces it, or
delete the rule.

If the metric is produced by a scrape job or collector added in this branch
and not yet deployed, that is expected -- re-run after deploying.
EOF
    exit 1
fi

if ((pending > 0)); then
    echo "All referenced metrics resolve, except ${pending} added by this change that exist only once it is deployed."
else
    echo "All referenced metrics resolve."
fi
