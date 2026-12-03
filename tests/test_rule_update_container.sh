#!/bin/bash
# Run in an offline SpamAssassin container with disposable rules and Bayes volumes.
set -euo pipefail

updater=/test/update-rules.sh
root=/var/lib/spamassassin
read -r _ version site < <(bash "$updater" identity)
active=$root/$version
state=$root/.mail-sentinel-rules/$version
marker=$root/mail-sentinel-rules-updated-at
channel=updates_spamassassin_org.cf
work=$(mktemp -d)
mkdir "$work/bin"
export PATH="$work/bin:$PATH"
export UPDATE_TEST_MODE=unchanged MV_TEST_MODE=normal LINT_TEST_MODE=normal ACTIVE="$active"

cat > "$work/bin/sa-update" <<'MOCK'
#!/bin/bash
set -eu
[[ $# == 4 && $1 == --updatedir && $2 == /var/lib/spamassassin/.mail-sentinel-rules/*/staging/rules &&
    $3 == --gpghomedir && $4 == /var/lib/spamassassin/sa-update-keys && -d $4 ]]
directory=$2
case $UPDATE_TEST_MODE in
    unchanged) exit 1 ;;
    failed) exit 4 ;;
esac
sed -i '1c # UPDATE version 9000001' "$directory/updates_spamassassin_org.cf"
case $UPDATE_TEST_MODE in
    partial) exit 3 ;;
    killed) kill -KILL "$PPID"; exit 3 ;;
    invalid) printf 'header MS_BROKEN Subject =~ /[/\n' > "$directory/99-test.cf" ;;
    changed)
        cat > "$directory/99-test.cf" <<'RULE'
header MS_OFFLINE_UPDATE Subject =~ /MAILSENTINEL_OFFLINE_PROBE/
score MS_OFFLINE_UPDATE 10.0
RULE
        ;;
esac
MOCK

cat > "$work/bin/mv" <<'MOCK'
#!/bin/bash
set -eu
if [[ ${2:-} == --exchange ]]; then
    [[ $MV_TEST_MODE != unsupported ]] || exit 1
    if [[ ${5:-} == "$ACTIVE" ]]; then
        case $MV_TEST_MODE in
            failed) exit 1 ;;
            before) kill -KILL "$PPID"; exit 1 ;;
            after) /usr/bin/mv "$@"; kill -KILL "$PPID"; exit 0 ;;
        esac
    fi
fi
if [[ ${!#} == */mail-sentinel-rules-updated-at && $MV_TEST_MODE == marker ]]; then
    /usr/bin/mv "$@"
    kill -KILL "$PPID"
    exit 0
fi
exec /usr/bin/mv "$@"
MOCK
cat > "$work/bin/spamassassin" <<'MOCK'
#!/bin/bash
if [[ $LINT_TEST_MODE == killed ]]; then
    kill -KILL "$PPID"
    exit 1
fi
exec /usr/bin/spamassassin "$@"
MOCK
chmod +x "$work/bin/sa-update" "$work/bin/mv" "$work/bin/spamassassin"

run() { bash "$updater" "$@"; }
pass() { printf 'PASS %s\n' "$1"; }
refuse() { if run "$@"; then echo "unexpected success: $*" >&2; exit 1; fi; }
check_old() {
    [[ $(head -1 "$active/$channel") == '# UPDATE version 000' ]]
    [[ ! -e $active/99-test.cf && $(cat "$marker") == "$old_marker" ]]
}
ready() {
    for _ in {1..20}; do
        if sa-check_spamd --hostname=127.0.0.1 --port=783 >/dev/null 2>&1; then return; fi
        sleep 0.5
    done
    cat "$work/spamd.log" >&2
    return 1
}
start() {
    bash "$updater" serve --local --listen=127.0.0.1 --port=783 --username=mailsentinel --nouser-config \
        --max-children=2 --pidfile=/tmp/spamd.pid > "$work/spamd.log" 2>&1 &
    spamd=$!
    ready
}
stop() { kill -TERM "$spamd"; wait "$spamd" || true; }
score() {
    local code=0 value
    value=$(spamc -d 127.0.0.1 -t 15 -x -c < "$1") || code=$?
    [[ $code -le 1 && $value =~ ^-?[0-9]+(\.[0-9]+)?/[0-9]+(\.[0-9]+)?$ ]]
    printf '%s %s\n' "$code" "$value"
}

old_marker=2026-01-01T00:00:00Z
printf '%s\n' "$old_marker" > "$marker"
# Simulate the previous bug's misplaced channel without promoting its content.
printf '# UPDATE version 8000001\n' > "$root/$channel"
printf 'Bayes preservation sentinel\n' > /var/lib/mail-sentinel/bayes-test-sentinel
before_site=$(sha256sum /etc/spamassassin/local.cf)
before_bayes=$(sha256sum /var/lib/mail-sentinel/bayes-test-sentinel)
read -r _ old < <(run status)
start
read -r _ _ loaded _ boot < <(run receipt)
[[ $loaded == "$old" ]]
printf 'From: probe@example.invalid\r\nTo: target@example.invalid\r\nSubject: MAILSENTINEL_OFFLINE_PROBE\r\n\r\nProbe.\r\n' > "$work/probe.eml"
for sample in /test/messages/*.eml "$work/probe.eml"; do
    score "$sample" > "$work/$(basename "$sample").old"
done
# Record the state after baseline scoring, then verify it across update and lint.
bayes_files() {
    find /var/lib/mail-sentinel -type f -print0 | sort -z | xargs -0 -r sha256sum
}
before_bayes_files=$(bayes_files)

[[ $(run prepare "$old" "$site" "$boot") == unchanged ]]
check_old
pass 'UT-02 unchanged'
UPDATE_TEST_MODE=failed refuse prepare "$old" "$site" "$boot"
check_old
pass 'UT-03 update failure'
UPDATE_TEST_MODE=partial refuse prepare "$old" "$site" "$boot"
check_old
[[ ! -e $state/staging ]]
pass 'UT-04 partial failure'
UPDATE_TEST_MODE=invalid refuse prepare "$old" "$site" "$boot"
check_old
pass 'UT-05 real lint failure'
UPDATE_TEST_MODE=changed MV_TEST_MODE=failed refuse prepare "$old" "$site" "$boot"
check_old
[[ $(run status) == "prepared $old" ]]
run discard
pass 'UT-07 active exchange failure'
UPDATE_TEST_MODE=changed MV_TEST_MODE=unsupported refuse prepare "$old" "$site" "$boot"
check_old
pass 'UT-08 atomic exchange unavailable'
UPDATE_TEST_MODE=killed refuse prepare "$old" "$site" "$boot"
[[ $(run status) == "idle $old" ]]
[[ ! -e $state/staging ]]
check_old
UPDATE_TEST_MODE=changed LINT_TEST_MODE=killed refuse prepare "$old" "$site" "$boot"
[[ $(run status) == "idle $old" && ! -e $state/staging ]]
check_old
UPDATE_TEST_MODE=changed MV_TEST_MODE=before refuse prepare "$old" "$site" "$boot"
[[ $(run status) == "prepared $old" ]]
run discard
check_old
pass 'interruption during acquisition, during lint and before exchange'

UPDATE_TEST_MODE=changed MV_TEST_MODE=after refuse prepare "$old" "$site" "$boot"
read -r phase new baseline site_record < <(run status)
[[ $phase == published && $new != "$old" && $baseline == "$boot" && $site_record == "$site" ]]
[[ $(head -1 "$active/$channel") == '# UPDATE version 9000001' ]]
[[ $(head -1 "$state/pending/rules/$channel") == '# UPDATE version 000' ]]
[[ $(head -1 "$root/$channel") == '# UPDATE version 8000001' ]]
[[ $(cat "$marker") == "$old_marker" ]]
read -r _ _ loaded _ current_boot < <(run receipt)
[[ $loaded == "$old" && $current_boot == "$boot" ]]
[[ $(score "$work/probe.eml") == "$(cat "$work/probe.eml.old")" ]]
pass 'UT-01 mocked update, UT-06 exchange, UT-12 killed after exchange, UT-20 legacy layout'
[[ $(sha256sum /etc/spamassassin/local.cf) == "$before_site" ]]
[[ $(sha256sum /var/lib/mail-sentinel/bayes-test-sentinel) == "$before_bayes" ]]
[[ $(bayes_files) == "$before_bayes_files" ]]
pass 'UT-16 local.cf, UT-17 isolated Bayes preservation'

run restart-running "$boot" TERM
wait "$spamd" || true
start
read -r _ _ loaded _ current_boot < <(run receipt)
[[ $loaded == "$new" && $current_boot != "$boot" ]]
grep -F "rules=$active channel=9000001" "$work/spamd.log"
[[ $(score "$work/probe.eml") != "$(cat "$work/probe.eml.old")" ]]
pass 'UT-09 running spamd loads candidate rules and scores with them'
for sample in /test/messages/*.eml "$work/probe.eml"; do
    name=$(basename "$sample")
    printf 'SCORE %s %s -> %s\n' "$name" "$(cat "$work/$name.old")" "$(score "$sample")"
done

MV_TEST_MODE=marker refuse commit "$new"
applied=$(cat "$marker")
[[ $applied =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]
[[ $(run status) == "published $new $boot $site" ]]
run commit "$new"
[[ $(cat "$marker") == "$applied" && $(run status) == "idle $new" ]]
pass 'UT-13 marker interruption, UT-18 applied marker stays stable'
run select-previous
[[ $(run rollback) == "rollback $old" ]]
stop
start
read -r _ _ loaded _ _ < <(run receipt)
[[ $loaded == "$old" ]]
run finish-rollback "$old"
check_old
[[ $(score "$work/probe.eml") == "$(cat "$work/probe.eml.old")" ]]
pass 'manual rollback restores old scoring and marker'
stop

flock "$state/lock" bash -c 'touch "$1"; sleep 2' _ "$work/locked" &
locker=$!
while [[ ! -e $work/locked ]]; do sleep 0.1; done
refuse status
wait "$locker"
pass 'UT-15 concurrent volume operation rejected'

flock --exclusive "$work/backup.lock" bash -c 'touch "$1"; sleep 2' _ "$work/backup-locked" &
locker=$!
while [[ ! -e $work/backup-locked ]]; do sleep 0.1; done
if flock --exclusive --nonblock "$work/backup.lock" true; then exit 1; fi
wait "$locker"
flock --exclusive --nonblock "$work/backup.lock" true
pass 'UT-15 shared host backup lock rejects concurrent acquisition'
