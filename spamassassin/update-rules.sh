#!/bin/bash
set -euo pipefail

root=/var/lib/spamassassin
site=/etc/spamassassin
version=$(perl -MMail::SpamAssassin -e 'print $Mail::SpamAssassin::VERSION')
[[ $version =~ ^[0-9]+\.[0-9]+$ ]] || exit 1
active=$root/$version
state=$root/.mail-sentinel-rules/$version
pending=$state/pending
previous=$state/previous
marker=$root/mail-sentinel-rules-updated-at
receipt=/tmp/mail-sentinel-spamd-rules

fail() {
    echo "SpamAssassin rule update: $*" >&2
    exit 1
}

digest() (
    cd -- "$1"
    # The signed channel and packaged rules consist of regular files and directories.
    [[ -z $(find . ! -type f ! -type d -print -quit) ]] || fail "unsupported file in $1"
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum -- | sha256sum | cut -d ' ' -f 1
)

revision() {
    sed -n '1s/^# UPDATE version \([0-9][0-9]*\)[[:space:]]*$/\1/p' "$1/updates_spamassassin_org.cf"
}

exchange() {
    mv -T --exchange --no-copy -- "$1" "$2" || fail 'atomic directory exchange failed'
    sync -f "$root"
}

# Write and rename on the same filesystem, then persist the directory entry.
record() {
    printf '%s\n' "$2" > "$1.tmp"
    sync "$1.tmp"
    mv -T --no-copy -- "$1.tmp" "$1"
    sync -f "$root"
}

retire() {
    rm -rf -- "$state/trash"
    if [[ -d $1 ]]; then
        mv -T --no-copy -- "$1" "$state/trash"
        sync -f "$root"
        rm -rf -- "$state/trash"
    fi
}

save_previous_marker() {
    if [[ -e $marker ]]; then
        cp -- "$marker" "$1/previous-marker"
    fi
}

load_pending() {
    old=$(cat "$pending/old")
    new=$(cat "$pending/new")
    boot=$(cat "$pending/boot")
    expected_site=$(cat "$pending/site")
    phase=$(cat "$pending/phase")
    current=$(digest "$active")
    alternate=$(digest "$pending/rules")
    [[ $old != "$new" ]] || fail 'identical rules in pending transaction'
    if [[ $current == "$old" && $alternate == "$new" ]]; then
        layout=old
    elif [[ $current == "$new" && $alternate == "$old" ]]; then
        layout=new
    else
        fail 'rule directories do not match the pending transaction'
    fi
}

show_state() {
    if [[ ! -d $pending ]]; then
        if [[ -d $state/staging ]]; then
            retire "$state/staging"
        fi
        [[ -d $active && -n $(revision "$active") ]] || fail "missing official channel at $active"
        printf 'idle %s\n' "$(digest "$active")"
        return
    fi
    load_pending
    case $phase/$layout in
        apply/old) printf 'prepared %s\n' "$old" ;;
        apply/new) printf 'published %s %s %s\n' "$new" "$boot" "$expected_site" ;;
        rollback/*) printf 'rollback %s\n' "$old" ;;
        *) fail 'invalid transaction phase' ;;
    esac
}

prepare() {
    [[ ! -d $pending ]] || fail 'recover pending transaction before updating'
    local old_revision candidate_revision result=0
    old_revision=$(revision "$active")
    [[ -n $old_revision ]] || fail "missing official channel at $active"
    local stage=$state/staging
    rm -rf -- "$stage"
    mkdir -- "$stage"
    trap 'rm -rf -- "$state/staging"' EXIT
    # Exercise the actual filesystem with two non-empty directories before fetching.
    mkdir -- "$stage/probe-a" "$stage/probe-b"
    touch -- "$stage/probe-a/a" "$stage/probe-b/b"
    exchange "$stage/probe-a" "$stage/probe-b"
    [[ -f $stage/probe-a/b && -f $stage/probe-b/a ]] || fail 'atomic exchange probe failed'
    rm -rf -- "$stage/probe-a" "$stage/probe-b"

    local old_digest candidate_digest site_digest
    old_digest=$(digest "$active")
    [[ $old_digest == "$1" ]] || fail 'active rules changed before update'
    site_digest=$(digest "$site")
    [[ $site_digest == "$2" ]] || fail 'updater and running site settings differ'
    cp -a -- "$active" "$stage/rules"
    install -d -m 0700 "$root/sa-update-keys"
    sa-update --updatedir "$stage/rules" --gpghomedir "$root/sa-update-keys" >&2 || result=$?
    case $result in
        0) ;;
        1) printf 'unchanged\n'; return ;;
        *) fail "sa-update failed with status $result" ;;
    esac

    candidate_revision=$(revision "$stage/rules")
    [[ -n $candidate_revision && $candidate_revision != "$old_revision" ]] || fail 'missing new official channel revision'
    candidate_digest=$(digest "$stage/rules")
    spamassassin --lint --configpath "$stage/rules" --siteconfigpath "$site" \
        --prefspath /dev/null --cf 'use_bayes 0' >&2
    [[ $(digest "$stage/rules") == "$candidate_digest" && $(digest "$site") == "$site_digest" &&
        $(digest "$active") == "$old_digest" ]] || fail 'rules or site settings changed during validation'

    printf '%s\n' "$old_digest" > "$stage/old"
    printf '%s\n' "$candidate_digest" > "$stage/new"
    printf '%s\n' "$3" > "$stage/boot"
    printf '%s\n' "$site_digest" > "$stage/site"
    printf 'apply\n' > "$stage/phase"
    save_previous_marker "$stage"
    sync -f "$root"
    mv -T --no-copy -- "$stage" "$pending"
    sync -f "$root"
    exchange "$active" "$pending/rules"
    printf 'published %s %s %s\n' "$candidate_digest" "$3" "$site_digest"
    echo "SpamAssassin rule update: published $old_revision -> $candidate_revision at $active" >&2
}

commit() {
    load_pending
    [[ $phase/$layout == apply/new && $current == "$1" ]] || fail 'cannot commit these rules'
    if [[ ! -f $pending/applied-at ]]; then
        record "$pending/applied-at" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    fi
    record "$marker" "$(cat "$pending/applied-at")"
    retire "$previous"
    mv -T --no-copy -- "$pending" "$previous"
    sync -f "$root"
    echo "SpamAssassin rule update: applied version $(revision "$active") at $(cat "$marker")" >&2
}

rollback() {
    load_pending
    if [[ $phase != rollback ]]; then
        record "$pending/phase" rollback
    fi
    if [[ $layout == new ]]; then
        exchange "$active" "$pending/rules"
    fi
    printf 'rollback %s\n' "$old"
}

finish_rollback() {
    load_pending
    [[ $phase/$layout == rollback/old && $current == "$1" ]] || fail 'cannot finish rollback'
    if [[ -f $pending/previous-marker ]]; then
        record "$marker" "$(cat "$pending/previous-marker")"
    else
        rm -f -- "$marker"
        sync -f "$root"
    fi
    retire "$pending"
    echo "SpamAssassin rule update: restored version $(revision "$active")" >&2
}

serve() {
    local rules=$active hash boot channel
    if [[ ! -d $rules ]]; then
        rules=/usr/share/spamassassin
    fi
    hash=$(digest "$rules")
    boot=$(cat /proc/sys/kernel/random/uuid)
    channel=$(revision "$rules" 2>/dev/null || true)
    printf 'running %s %s %s %s\n' "$version" "$hash" "$(digest "$site")" "$boot" > "$receipt.tmp"
    mv -fT -- "$receipt.tmp" "$receipt"
    printf 'SpamAssassin startup: rules=%s channel=%s sha256=%s boot=%s\n' "$rules" "${channel:-packaged}" "$hash" "$boot" >&2
    exec spamd "$@" --configpath="$rules" --siteconfigpath="$site"
}

command=${1:-}
if [[ $# -gt 0 ]]; then shift; fi
case $command in
    serve) serve "$@" ;;
    receipt) exec cat "$receipt" ;;
    restart-running)
        # Signal only a still-running instance of this generation. Docker's
        # unless-stopped policy handles the restart and honors an operator stop.
        read -r _ _ _ _ generation < "$receipt"
        [[ $generation == "$1" ]]
        read -r pid < /tmp/spamd.pid
        [[ $pid =~ ^[0-9]+$ && $pid -gt 1 ]]
        case $2 in TERM|KILL) kill -s "$2" "$pid" ;; *) exit 1 ;; esac
        exit
        ;;
    identity) printf 'image %s %s\n' "$version" "$(digest "$site")"; exit ;;
    status|prepare|discard|commit|select-previous|rollback|finish-rollback) ;;
    *) fail 'use the host mail-sentinel-update-rules wrapper' ;;
esac

umask 077
mkdir -p -- "$state"
exec 9> "$state/lock"
flock -n 9 || fail 'another rule operation is in progress'
# A manual rollback may have been interrupted after recording its intent.
if [[ ! -d $pending && -f $previous/phase && $(cat "$previous/phase") == rollback ]]; then
    mv -T --no-copy -- "$previous" "$pending"
    sync -f "$root"
fi
case $command in
    status) show_state ;;
    prepare) prepare "$@" ;;
    discard)
        load_pending
        [[ $phase/$layout == apply/old ]] || fail 'cannot discard a published transaction'
        retire "$pending"
        ;;
    commit) commit "$@" ;;
    select-previous)
        [[ ! -d $pending && -d $previous ]] || fail 'no previous applied rules available'
        [[ $(digest "$active") == "$(cat "$previous/new")" &&
            $(digest "$previous/rules") == "$(cat "$previous/old")" ]] || fail 'previous rules do not match the active generation'
        record "$previous/phase" rollback
        mv -T --no-copy -- "$previous" "$pending"
        sync -f "$root"
        ;;
    rollback) rollback ;;
    finish-rollback) finish_rollback "$@" ;;
esac
