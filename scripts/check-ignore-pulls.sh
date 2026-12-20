#!/usr/bin/env bash
#
# check-ignore-pulls.sh -- fail when a pull request in github-ci-exporter's
# `ignorePulls` list is no longer open.
#
# WHY THIS EXISTS
#
# `ignorePulls` (modules/monitoring/master/github-ci-ignore-pulls.json)
# suppresses the per-PR alert series for pull requests that are stuck and not
# ours to unstick. Once such a PR merges or closes it stops producing series
# anyway, so its entry does nothing -- but nothing ever said so, and four of
# eleven entries were dead by the time anyone looked. A dead entry is not
# harmless: it reads as "this PR is still a known problem".
#
# check-ignore-pulls.yaml runs this daily with --prune and opens a pull
# request removing whatever it reports STALE; on a pull request that touches
# the list it runs without --prune, as a plain check.
#
# OUTCOMES, per entry
#
#   open                       OK
#   merged / closed            STALE   -> exit 1 (remove the entry)
#   an issue, not a PR         STALE   -> exit 1 (ignorePulls only matches PRs)
#   repository or PR not found STALE   -> exit 1. Usually a typo: the list
#                                         once held `docker-jareo#6` for
#                                         sdr-enthusiasts/docker-jaero#6, which
#                                         suppressed nothing. A private
#                                         repository counts too -- the
#                                         exporter's token is `public_repo`, so
#                                         it never sees one and the entry is
#                                         dead either way.
#   lookup failed otherwise    ERROR   -> exit 2, after retries. A check that
#                                         could not run is not a pass.
#   malformed entry            ERROR   -> exit 2, before any lookup
#
# Every entry is checked even after a failure, so one run reports all of them.
# Exit 2 wins over exit 1.
#
# --prune rewrites the list without the STALE entries (exit status
# unchanged: 1 still means "there were stale entries", now removed). It never
# writes on exit 2: with a lookup failure the run does not know the whole
# answer, and a pull request built from half of it would be wrong.
#
# Usage:
#   scripts/check-ignore-pulls.sh [--prune] [LIST_JSON]
#
# Needs gh (authenticated: GH_TOKEN in CI) and jq.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRUNE=no
if [[ ${1:-} == --prune ]]; then
    PRUNE=yes
    shift
fi
LIST="${1:-${REPO_ROOT}/modules/monitoring/master/github-ci-ignore-pulls.json}"

for tool in gh jq; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "ERROR: ${tool} is not on PATH; nothing was checked." >&2
        exit 2
    fi
done

# Validate the whole list before any lookup, then extract. Each string is
# matched whole (\A..\z, not ^..$, which would accept "a/b#1\nc/d#2" line by
# line), so an empty string or an embedded newline is rejected here instead of
# being skipped or split into two lookups by the line-based loop below. And
# `jq -e` on the extraction alone would fail an empty list, which prints
# nothing.
if ! jq -e 'type == "array" and all(type == "string")' "${LIST}" >/dev/null 2>&1; then
    echo "ERROR: ${LIST} is not a JSON array of strings; nothing was checked." >&2
    exit 2
fi
malformed="$(jq -r '.[] | select(test("\\A[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+#[0-9]+\\z") | not) | @json' "${LIST}")"
if [[ -n ${malformed} ]]; then
    while IFS= read -r bad; do
        echo "ERROR: ${bad}: not of the form owner/repo#number" >&2
    done <<<"${malformed}"
    echo "ERROR: ${LIST} has malformed entries; nothing was checked." >&2
    exit 2
fi
entries="$(jq -r '.[]' "${LIST}")"

errfile="$(mktemp)"
trap 'rm -f "${errfile}"' EXIT

# lookup <repo> <number>: print open / closed / merged / not-a-pull.
#
# The issues endpoint, not pulls/<n>: pulls/<n> computes diff stats and
# mergeability, and on a pull request with a large diff it intermittently
# answers 503 with a plain-text body (gh then reports "invalid character 'S'
# looking for beginning of value"). The first daily run failed on five of
# seven entries that way. issues/<n> carries the same answer cheaply: every
# pull request is an issue, with `pull_request.merged_at` set once merged.
#
# A failure other than 404 is retried, for the transient 5xx that remain; a
# 404 is an answer, not a failure, so it is returned at once.
ATTEMPTS="${CHECK_IGNORE_PULLS_ATTEMPTS:-3}"
RETRY_DELAY="${CHECK_IGNORE_PULLS_RETRY_DELAY:-5}"
lookup() {
    local attempt
    for ((attempt = 1; ; attempt++)); do
        if gh api "repos/$1/issues/$2" \
            --jq 'if .pull_request == null then "not-a-pull" elif .pull_request.merged_at then "merged" else .state end' \
            2>"${errfile}"; then
            return 0
        fi
        if grep -q 'HTTP 404' "${errfile}" || ((attempt >= ATTEMPTS)); then
            return 1
        fi
        sleep "${RETRY_DELAY}"
    done
}

stale_entries=()
errors=0
while IFS= read -r entry; do
    # Only an empty list yields an empty line; entries were validated above.
    [[ -n ${entry} ]] || continue
    repo="${entry%#*}"
    number="${entry##*#}"

    if ! state="$(lookup "${repo}" "${number}")"; then
        if grep -q 'HTTP 404' "${errfile}"; then
            echo "STALE: ${entry}: not found (typo, renamed, deleted or private)"
            stale_entries+=("${entry}")
        else
            echo "ERROR: ${entry}: lookup failed: $(cat "${errfile}")" >&2
            errors=$((errors + 1))
        fi
        continue
    fi

    case "${state}" in
    open)
        echo "OK:    ${entry}: open"
        ;;
    merged | closed)
        echo "STALE: ${entry}: ${state}"
        stale_entries+=("${entry}")
        ;;
    not-a-pull)
        echo "STALE: ${entry}: an issue, not a pull request"
        stale_entries+=("${entry}")
        ;;
    *)
        echo "ERROR: ${entry}: unexpected state '${state}'" >&2
        errors=$((errors + 1))
        ;;
    esac
done <<<"${entries}"

if ((errors > 0)); then
    echo "${errors} entr$( ((errors == 1)) && echo y || echo ies) could not be checked." >&2
    exit 2
fi
if ((${#stale_entries[@]} > 0)); then
    if [[ ${PRUNE} == yes ]]; then
        # Same directory, so the mv is a rename and never leaves a partial file.
        tmp="$(mktemp "${LIST}.XXXXXX")"
        jq --indent 2 '. - $ARGS.positional' "${LIST}" --args "${stale_entries[@]}" >"${tmp}"
        mv "${tmp}" "${LIST}"
        echo "${#stale_entries[@]} ignored pull request(s) no longer open; removed from ${LIST}." >&2
    else
        echo "${#stale_entries[@]} ignored pull request(s) no longer open; remove them from ${LIST}." >&2
    fi
    exit 1
fi
echo "All ignored pull requests are still open."
