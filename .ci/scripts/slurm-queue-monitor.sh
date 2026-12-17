#!/bin/bash
# Report NIXL CI builds whose Slurm allocation has been pending too long.
#
# Prints every pending allocation of the late builds that were not reported
# before, longest wait first:
#   <seconds waited>\t<job>/<number>\t<partition>\t<reason>\t<position>\t<pending in partition>
# and writes, for the caller to mail and then record:
#   queue-alert.tsv    - those lines
#   queue-alert.state  - STATE_FILE content after this run
#
# Usage: slurm-queue-monitor.sh [--dry-run]
#   --dry-run  print only, write no files
#
# Env (set by slurm-queue-monitor-matrix.yaml, QUEUE_ALERT_AFTER by the job):
#   SLURM_HEAD_NODE, SLURM_HEAD_USER - head node login; the user owns the CI jobs
#   SSH_KEY_FILE       - private key for that login
#   QUEUE_ALERT_AFTER  - seconds a job may stay pending before it is reported
#   ALLOCATION_LABELS  - regex of the <label> values used in Slurm job names
#   STATE_FILE         - builds already reported, one "<job>/<number>" per line
set -eo pipefail

: "${SLURM_HEAD_NODE:?}" "${SLURM_HEAD_USER:?}" "${SSH_KEY_FILE:?}" "${QUEUE_ALERT_AFTER:?}"
: "${ALLOCATION_LABELS:?}" "${STATE_FILE:?}"
if ! [[ "${QUEUE_ALERT_AFTER}" =~ ^(0|[1-9][0-9]*)$ ]]; then
    echo "ERROR: QUEUE_ALERT_AFTER must be a number of seconds, got '${QUEUE_ALERT_AFTER}'" >&2
    exit 2
fi

# The head node clock, then every pending job on the cluster in dispatch order
# (priority, then job id): <user>|<partitions>|<submit time>|<reason>|<name>.
# Times are epoch seconds. A CI allocation is a job of the CI user named
# "<Jenkins job>[-<label>]-<build number>-<8 hex digits>" (jobName in the Slurm
# matrices, the suffix is added by swx-jenkins-lib). Its position is its place
# among the pending jobs of its (first) partition.
scan() {
    ssh -i "${SSH_KEY_FILE}" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
        -o BatchMode=yes -o ConnectTimeout=30 -o LogLevel=ERROR \
        "${SLURM_HEAD_USER}@${SLURM_HEAD_NODE}" \
        "date +%s && env SLURM_TIME_FORMAT=%s squeue --noheader --states=PENDING --sort=-p,i --format='%u|%P|%V|%r|%j'" \
        | awk -F'|' -v user="${SLURM_HEAD_USER}" -v labels="${ALLOCATION_LABELS}" \
            -v limit="${QUEUE_ALERT_AFTER}" '
        function fail(message) {
            print "ERROR: " message > "/dev/stderr"
            failed = 1
            exit 1
        }
        FILENAME == ARGV[1] { reported[$0]; next }
        FNR == 1 {
            if ($0 !~ /^[0-9]+$/) {
                fail("unexpected output from the head node: " $0)
            }
            now = $0
            next
        }
        {
            n = split($2, partitions, ",")
            for (k = 1; k <= n; k++) {
                pending[partitions[k]]++
            }
        }
        $1 != user { next }
        NF != 5 || $5 !~ /^[A-Za-z0-9_.-]+-[0-9]+-[0-9a-f]{8}$/ {
            print "Skipping Slurm job \"" $5 "\": not a CI build allocation" > "/dev/stderr"
            next
        }
        # Not epoch seconds means the squeue time format changed: every wait would be wrong.
        $3 !~ /^[1-9][0-9]*$/ { fail("unexpected submit time \"" $3 "\" for Slurm job " $5) }
        {
            name = substr($5, 1, length($5) - 9)
            number = name
            sub(/^.*-/, "", number)
            job = substr(name, 1, length(name) - length(number) - 1)
            sub("-(" labels ")$", "", job)
            build[++rows] = job "/" number
            waited[rows] = now - $3
            partition[rows] = partitions[1]
            reason[rows] = $4
            position[rows] = pending[partitions[1]]
            if (waited[rows] >= limit && !(build[rows] in reported) && !(build[rows] in late)) {
                late[build[rows]]
                builds++
            }
        }
        END {
            if (failed) {
                exit 1
            }
            if (now == "") {
                fail("no output from the head node")
            }
            printf "Pending jobs: %d, CI allocations: %d, new builds pending for %d seconds or more: %d\n",
                FNR - 1, rows, limit, builds > "/dev/stderr"
            for (i = 1; i <= rows; i++) {
                if (build[i] in late) {
                    print waited[i] "\t" build[i] "\t" partition[i] "\t" reason[i] "\t" position[i] \
                        "\t" pending[partition[i]]
                }
            }
        }' "${STATE_FILE}" - \
        | sort -rn
}

if [ "${1:-}" = "--dry-run" ]; then
    [ -f "${STATE_FILE}" ] || STATE_FILE=/dev/null
    scan
    exit
fi
if [ $# -gt 0 ]; then
    echo "Usage: $0 [--dry-run]" >&2
    exit 2
fi

# The caller records the state after the mail went out: fail now if it cannot.
mkdir -p "$(dirname "${STATE_FILE}")"
: >> "${STATE_FILE}"
scan | tee queue-alert.tsv
# The state keeps the last 1000 reported builds.
cut -f2 queue-alert.tsv | sort -u | cat "${STATE_FILE}" - | tail -n 1000 > queue-alert.state
