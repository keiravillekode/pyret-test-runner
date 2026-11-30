#!/usr/bin/env bash

# Synopsis:
# Run the test runner on a solution.

# Arguments:
# $1: exercise slug
# $2: path to solution folder
# $3: path to output directory

# Output:
# Writes the test results to a results.json file in the passed-in output
# directory. The test results are formatted according to the specifications at
# https://github.com/exercism/docs/blob/main/building/tooling/test-runners/interface.md

# Example:
# ./bin/run.sh two-fer path/to/solution/folder/ path/to/output/directory/

set -uo pipefail

# The platform reads results.json as an unprivileged user; this script runs
# as root in the container. Nothing here may create root-only files.
umask 022

# Cap on the top-level message field of results.json; the interface allows
# 65535 characters.
: "${MAX_MESSAGE_BYTES:=65535}"

runner_dir=$(dirname "$(realpath "$0")")
scan_tests="${runner_dir}/scan-tests.awk"

usage() {
    echo "usage: $0 exercise-slug path/to/solution/folder/ path/to/output/directory/" >&2
    exit 1
}

[[ -z "${1:-}" || -z "${2:-}" || -z "${3:-}" ]] && usage

slug="$1"
solution_dir=$(realpath "${2%/}")
output_dir=$(realpath "${3%/}")

[[ -d "${solution_dir}" ]] || usage
mkdir -p "${output_dir}"

results_file="${output_dir}/results.json"
test_file="${slug}-test.arr"

# Assigned before use so the trap can always expand it.
work_dir=""
trap 'rm -rf "${work_dir}"' EXIT

# A fault in the runner itself is still reported through results.json when
# possible: an empty output directory tells the platform nothing.
die() {
    echo "$*" >&2
    if [[ -n "${work_dir}" ]]; then
        printf '%s\n' "$*" > "${work_dir}/died"
        finish_with error "${work_dir}/died"
    fi
    exit 1
}

# sanitize <file>: Pyret's diagnostics, made fit for a student, on stdout.
# Paths lose the staging directory, so a location reads "two-fer.arr:3:1";
# the two parser lines that differ between platforms are dropped, as is
# trailing whitespace.
sanitize() {
    local file="$1"
    sed -E \
        -e "s#file://${stage_dir}/##g" \
        -e '/^There were [0-9]+ potential parses\.$/d' \
        -e '/^Parse failed, next token is /d' \
        -e 's/[[:space:]]+$//' \
        "${file}"
}

# finish_with <pass|fail|error> <message-file>: results.json without
# per-test entries, for everything that stops before tests can be reported.
finish_with() {
    local status="$1" message_file="$2"
    if ! grep -q '[^[:space:]]' "${message_file}" 2>/dev/null; then
        printf 'the test run produced no output\n' > "${message_file}"
    fi
    # A message over MAX_MESSAGE_BYTES is cut at a character boundary and
    # ends with a note of the cut, the note counting towards the limit.
    jq -n --arg status "${status}" --rawfile message "${message_file}" \
        --argjson max "${MAX_MESSAGE_BYTES}" \
        '"\n[output truncated]" as $truncated
        | ($max - ($truncated | utf8bytelength)) as $limit
        | {version: 3, status: $status,
           message: ($message | sub("^\n+"; "") | sub("\n+$"; "")
                     | if utf8bytelength <= $max then .
                       else (.[:$limit]
                             | until(utf8bytelength <= $limit;
                                     .[:length - ((utf8bytelength - $limit) / 4 | ceil)]))
                            + $truncated
                       end)}' \
        > "${results_file}"
    echo "${slug}: done"
}

main() {
    [[ -f "${scan_tests}" ]] || die "missing ${scan_tests}"
    work_dir=$(mktemp -d) || die "cannot create a work directory"

    echo "${slug}: testing..."

    # Work on a copy: pyret writes a .pyret cache directory and the compiled
    # .jarr next to the program, and the student's directory is not ours to
    # build in.
    stage_dir="${work_dir}/solution"
    mkdir "${stage_dir}" || die "cannot create the staging directory"
    cp -r "${solution_dir}/." "${stage_dir}" || die "cannot stage the solution"

    if [[ ! -f "${stage_dir}/${test_file}" ]]; then
        printf 'no test file found (expected %s)\n' "${test_file}" \
            > "${work_dir}/message"
        finish_with error "${work_dir}/message"
        return 0
    fi

    # Make each check block print a marker with its line number before it
    # runs, so that the results can say which block printed what. The marker
    # goes on the header line, so the line numbers Pyret reports do not
    # change.
    local block_marker="<<exercism-check-block-at-line-" with_markers
    with_markers=$(gawk -v marker="${block_marker}" '
        /^check([ \t].*)?:[ \t]*$/ { sub(/[ \t]*$/, ""); $0 = $0 " print(\"" marker NR ">>\")" }
        { print }
    ' "${stage_dir}/${test_file}") || die "cannot add markers to the test file"
    cat > "${stage_dir}/${test_file}" <<< "${with_markers}"

    # --checks main runs only the test file's check blocks, so a student's
    # own where: blocks cannot alter the result. --checks-format json makes
    # Pyret print one JSON object describing every block as the last line
    # of stdout. The streams stay apart: Pyret has been seen to hang more
    # often with stderr redirected into stdout.
    (
        cd "${stage_dir}" || exit
        pyret -q --checks main --checks-format json "${test_file}" \
            > "${work_dir}/stdout" 2> "${work_dir}/stderr"
    )

    # Anything the solution prints lands on stdout ahead of the JSON, on the
    # same line if it did not end with a newline. The JSON opens with the
    # test file's URI, which includes the random name of the work directory,
    # so a solution cannot print a convincing forgery.
    local marker="{\"file://${stage_dir}/${test_file}\":"
    local last_line checks=""
    last_line=$(tail -n 1 "${work_dir}/stdout")
    if [[ "${last_line}" == *"${marker}"* ]]; then
        checks="${marker}${last_line#*"${marker}"}"
        jq -e . <<< "${checks}" > /dev/null 2>&1 || checks=""
    fi
    # Through a file, not an argument: every block carries the report so
    # far, so the JSON grows with the square of the block count and a long
    # test file overflows the argument list.
    printf '%s\n' "${checks}" > "${work_dir}/checks.json"

    if [[ -z "${checks}" ]]; then
        # Nothing ran to completion: a parse or compile error, a solution
        # that raised while loading, or a test file without a single check
        # block. Pyret's explanation is on stderr.
        local reason=""
        if grep -q '[^[:space:]]' "${work_dir}/stderr"; then
            reason=$(sanitize "${work_dir}/stderr")
        elif [[ "${last_line}" == "{}" ]]; then
            reason="no check blocks were run"
        fi
        # What the solution printed comes first. Pyret's empty results,
        # `{}`, are not part of it.
        if [[ "${last_line}" == "{}" ]]; then
            sed '$d' "${work_dir}/stdout"
        else
            cat "${work_dir}/stdout"
        fi | sed "s/${block_marker}[0-9]*>>//g" > "${work_dir}/printed"
        printf '%s\n\n%s\n' "$(sanitize "${work_dir}/printed")" "${reason}" \
            > "${work_dir}/message"
        finish_with error "${work_dir}/message"
        return 0
    fi

    # Each block's source and task id, keyed by the block's first line.
    LC_ALL=C gawk -f "${scan_tests}" "${stage_dir}/${test_file}" \
        > "${work_dir}/blocks.jsonl" || die "cannot scan the test file"

    # Pyret lists blocks, and the results within a block, last first; the
    # interface wants test-file order. The location string gives the line.
    jq -n \
        --slurpfile checks "${work_dir}/checks.json" \
        --arg uri "file://${stage_dir}/${test_file}" \
        --arg prefix "file://${stage_dir}/" \
        --slurpfile blocks "${work_dir}/blocks.jsonl" \
        --rawfile stdout "${work_dir}/stdout" \
        --arg start "${marker}" \
        --arg block_marker "${block_marker}" \
        '
        def start_line:
            .loc | capture(":(?<line>[0-9]+):[0-9]+-[0-9]+:[0-9]+$")
            | .line | tonumber;
        def clean:
            split($prefix) | join("")
            | gsub("[ \t]+\n"; "\n") | gsub("\n{3,}"; "\n\n")
            | sub("^[ \t\n]+"; "") | sub("[ \t\n]+$"; "");
        def outcome:
            if (.errored | type) == "string" then
                {status: "error", message: (.errored | clean)}
            elif .failed > 0 then
                {status: "fail",
                 message: (.results | sort_by(start_line)
                           | map(select(.passed | not) | .message | clean)
                           | join("\n\n"))}
            else
                {status: "pass"}
            end;
        # The interface limits the output of a test to 500 characters.
        def as_output:
            "\nOutput was truncated. Please limit to 500 chars" as $truncated
            | if . == null or (test("\\S") | not) then null
              elif length <= 500 then .
              else .[:500 - ($truncated | length)] + $truncated
              end;
        # What each block printed, by its first line, from the text ahead
        # of the results split at the markers. What was printed while the
        # solution and test file were loading goes with the first block.
        ($stdout | .[:rindex($start)] | split($block_marker)) as $printed
        | ($checks[0][$uri] // [] | map(start_line) | min | tostring)
            as $first
        | ($printed[1:]
           | map({key: .[:index(">>")], value: .[index(">>") + 2:]})
           | from_entries
           | .[$first] = $printed[0] + (.[$first] // ""))
            as $outputs
        | ($blocks | map({key: (.line | tostring), value: .}) | from_entries)
            as $source
        | ($checks[0][$uri] // [] | sort_by(start_line)
           | map(($source[start_line | tostring] // {}) as $src
                 | {name}
                   + outcome
                   + (if $src.test_code != null
                      then {test_code: $src.test_code} else {} end)
                   + (if $src.task_id != null
                      then {task_id: $src.task_id} else {} end)
                   + (($outputs[start_line | tostring] | as_output) as $output
                      | if $output != null then {output: $output} else {} end)))
            as $tests
        | {version: 3,
           status: (if all($tests[]; .status == "pass") then "pass"
                    else "fail" end),
           tests: $tests}
        ' > "${results_file}" || die "cannot encode the test results"
    echo "${slug}: done"
}

main "$@"
