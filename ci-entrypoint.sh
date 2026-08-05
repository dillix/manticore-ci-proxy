#!/bin/bash
# manticore-ci entrypoint: bootstrap engine-native authentication, then hand
# PID 1 to searchd.
#
# Shape ("Form B"): the bootstrap runs in a background subshell while the stock
# entrypoint is exec'd in the foreground. The stock entrypoint chowns, drops
# privilege with gosu and execs searchd, so searchd inherits PID 1 and the
# container's lifetime is the daemon's lifetime. Bootstrapping *before* starting
# the daemon cannot work — it requires a live daemon.
#
# The bootstrapper is left as a zombie for the container's lifetime, because
# searchd as PID 1 does not reap it. Accepted deliberately: the only fix is a
# reaping init at PID 1, which is the slot this design gives to searchd.
set -Eeuo pipefail

MC_CI_USER="${MC_CI_USER:-drupal}"
MC_CI_PASSWORD="${MC_CI_PASSWORD:-ci-test-password}"

# Not an environment override: the admin credential never leaves this script and
# nothing outside it uses either half, so there is nothing for a caller to tune.
ADMIN_USER=admin

AUTH_JSON=/var/lib/manticore/auth.json
CONF=/etc/manticoresearch/manticore.conf.sh
API=http://127.0.0.1:9308
HDR_FILE=/tmp/ci-bootstrap-headers

# Wall-clock budget for the daemon to reach a usable state.
DAEMON_TIMEOUT=30
# Wall-clock budget for searchd to take over PID 1. See die().
PID1_TIMEOUT=15
# Per-request budget. GNU wget defaults to a 900s read timeout and 20 retries;
# left at the defaults, one hung connection turns DAEMON_TIMEOUT into a quarter
# of an hour and the job dies on its own timeout with no FATAL line printed.
REQ_TIMEOUT=2

# The gate must not depend on Buddy, which starts after the daemon. Measured
# with the buddy module moved out of reach and its processes killed: SHOW STATUS,
# SELECT 1 and SHOW USERS all still answered 200, while Buddy-mediated
# SHOW QUERIES returned 500 — so all three are daemon-native and the control
# proves the test discriminates. SHOW STATUS is chosen over SELECT 1 because it
# additionally requires the `schema` grant, so a 200 proves credential *and*
# grant rather than credential alone.
GATE_QUERY='SHOW STATUS'

HTTP_STATUS=""
HTTP_BODY=""

log() { echo "[ci-bootstrap] $*"; }

# True once PID 1 is searchd. The kernel applies no default action to PID 1: a
# signal lands only if that process installed a handler. Until the stock
# entrypoint reaches `exec searchd`, PID 1 is bash with no trap and any SIGTERM
# is silently discarded — and that window is real, because validate_credentials
# can fail while the stock entrypoint is still chowning the data directory. So
# die() waits for searchd to hold the slot before signalling.
#
# Compare the FIRST NUL-delimited field only, by basename. Substring-matching the
# whole cmdline would be worse than no test at all. Measured, the three argv
# states of PID 1 are:
#   /bin/bash | /usr/local/bin/docker-entrypoint.sh | searchd | -c | ... |
#   gosu | manticore | /usr/local/bin/docker-entrypoint.sh | searchd | -c | ... |
#   searchd | -c | /etc/manticoresearch/manticore.conf.sh | --nodetach |
# The first two contain `searchd` — it comes straight from CMD — so a substring
# test returns instantly and signals a bash that cannot receive the signal.
# `read -d ''` takes NUL as the delimiter and spawns nothing; a literal NUL
# cannot be passed to `cut -d`, since argv strings are NUL-terminated.
searchd_has_pid1() {
    local deadline=$(( SECONDS + PID1_TIMEOUT )) start=$SECONDS argv0 announced=0
    while [ "$SECONDS" -lt "$deadline" ]; do
        argv0=""
        IFS= read -r -d '' argv0 < /proc/1/cmdline 2>/dev/null || true
        if [ "${argv0##*/}" = "searchd" ]; then
            if [ "$announced" = 1 ]; then
                log "searchd took PID 1 after $(( SECONDS - start ))s"
            fi
            return 0
        fi
        # Logged once, so the logs distinguish a wait that waited from a wait
        # that returned instantly — from the outside the two look identical when
        # the container dies either way.
        if [ "$announced" = 0 ]; then
            announced=1
            log "PID 1 is still '${argv0:-unreadable}' — waiting up to ${PID1_TIMEOUT}s for searchd to take it over"
        fi
        sleep 0.1
    done
    return 1
}

# Log the reason, then stop the container. A service container that cannot serve
# its purpose must be dead: otherwise it stays Up, answers 401 to everything, and
# the CI job fails a minute later somewhere other than the cause.
# SIGKILL is not an option for the same reason SIGTERM needs the wait above —
# the kernel discards default-action signals sent to PID 1 from inside its own
# namespace — and searchd installs a SIGTERM handler, so SIGTERM is the only
# lever this script has. The repeats cover the narrow window between `exec` and
# searchd installing that handler.
# HDR_FILE is deliberately left in place: it holds the headers of the request
# that failed.
_dying=0
die() {
    local i
    if [ "$_dying" = 1 ]; then exit 1; fi
    _dying=1
    log "FATAL: $*"
    if searchd_has_pid1; then
        log "FATAL: stopping the container (SIGTERM to PID 1, searchd)"
    else
        # Nothing else can end the container from in here: PID 1 is still the
        # stock entrypoint's bash, which has no SIGTERM handler, so the signal
        # below will be discarded. Say so plainly rather than exiting quietly.
        log "FATAL: searchd never took PID 1 within ${PID1_TIMEOUT}s — the daemon did not start at all. Signalling anyway, but the container may stay Up with no way to kill it from inside."
    fi
    for i in 1 2 3; do
        kill -TERM 1 2>/dev/null || true
        sleep 2
    done
    exit 1
}

# Anything unanticipated is fatal and loud. Without this, `set -e` in a
# background subshell terminates the bootstrap silently at the failing line and
# leaves a container that looks healthy.
#
# Note for anyone editing below: this trap fires even under `set +e` — measured,
# not assumed. Only the documented exemptions suppress it (an `if` condition, the
# left operand of `||`/`&&`, a negated command). That is why every command
# allowed to fail here is written `cmd || true` or `cmd || rc=$?`, never wrapped
# in `set +e`.
trap 'die "unexpected failure (exit $?) at line $LINENO: $BASH_COMMAND"' ERR

ready() {
    rm -f "$HDR_FILE"
    log "READY"
}

# Generated fresh at every container start and written nowhere. On a restart the
# admin bootstrap is skipped, so that start's password is never used — which is
# why the readiness gate authenticates as the CI user, not as admin. Alphabet is
# the measured-safe [A-Za-z0-9] subset; 32 characters is well over the engine's
# 8-character minimum. No early-exiting reader in the pipeline, so no SIGPIPE.
gen_password() {
    head -c 48 /dev/urandom | base64 -w0 | tr -dc 'A-Za-z0-9' | cut -c1-32
}

# Statements travel in an application/x-www-form-urlencoded body, so `&`, `=` or
# `+` in a credential would corrupt the request and a quote would corrupt the
# SQL. The alphabet is the measured-safe set.
validate_credentials() {
    local name value
    for name in MC_CI_USER MC_CI_PASSWORD; do
        value="${!name}"
        if [ -z "$value" ]; then
            die "$name is empty"
        fi
        if ! printf '%s' "$value" | grep -qE '^[A-Za-z0-9_.-]+$'; then
            die "$name contains characters outside [A-Za-z0-9_.-], which cannot be carried safely in a request body or a SQL string literal"
        fi
    done
    if [ "${#MC_CI_PASSWORD}" -lt 8 ]; then
        die "MC_CI_PASSWORD is ${#MC_CI_PASSWORD} characters; the engine requires at least 8"
    fi
}

basic_hdr() {
    printf 'Authorization: Basic %s' "$(printf '%s:%s' "$1" "$2" | base64 -w0)"
}

# sql <auth-header|""> <statement> -> sets HTTP_STATUS and HTTP_BODY.
# HTTP_STATUS is empty when the daemon did not answer at all.
# --content-on-error is required: Manticore returns SQL errors as HTTP 500 and
# GNU wget discards the body on any non-2xx without it. -S puts the response
# headers on stderr, which is how the status is recovered without depending on
# wget's exit-code mapping. An empty header argument sends no Authorization at
# all, which is what the auth-enforced assertion needs.
sql() {
    local hdr="$1" query="$2"
    local -a args=(-q -S --content-on-error --timeout="$REQ_TIMEOUT" --tries=1 -O -)
    if [ -n "$hdr" ]; then args+=(--header="$hdr"); fi
    args+=(--post-data="$query" "$API/sql?mode=raw")

    HTTP_BODY=""
    HTTP_STATUS=""
    # wget is expected to fail while the daemon is still starting, and on every
    # 4xx/5xx. `|| true` is what makes that survivable; `set +e` would not,
    # because the ERR trap above fires regardless of errexit.
    HTTP_BODY="$(wget "${args[@]}" 2>"$HDR_FILE")" || true
    HTTP_STATUS="$(sed -n \
        's|^[[:space:]]*HTTP/[0-9.]\{1,\}[[:space:]]\{1,\}\([0-9]\{3\}\).*|\1|p' \
        "$HDR_FILE" | tail -n 1)"
}

# The engine reports failures both as a non-200 status and as a non-empty
# "error" field; either counts.
sql_error() {
    printf '%s' "$HTTP_BODY" | tr -d '\n' \
        | sed -n 's/.*"error":"\([^"]*\)".*/\1/p' | head -n 1
}

sql_failed() {
    if [ "$HTTP_STATUS" != "200" ]; then return 0; fi
    if [ -n "$(sql_error)" ]; then return 0; fi
    return 1
}

# A duplicate CREATE USER or GRANT is success, not an error: whichever way a race
# goes, the container converges on the right state. The engine words the two
# cases differently — both measured verbatim, and they do not share a phrase:
#   CREATE USER  ->  user 'drupal' already exists
#   GRANT        ->  user 'drupal' already has 'read' permission on '*'
# Errors that must stay fatal, also measured, and none of which match:
#   user 'x' not found
#   password must be at least 8 characters
#   Access denied for user 'drupal' (using password: YES)
is_already_exists() {
    printf '%s' "$1" | grep -qiE "already exists|already has .* permission"
}

# Every gate request carries a Basic header, so a daemon that never applied
# searchd_auth would answer 200 to all of them and the gate would pass against
# an unauthenticated engine — the false green this image exists to prevent.
# Checked structurally, here, rather than only in the module's .gitlab-ci.yml.
# Costs one deliberate anonymous 401 in the daemon's auth log per start.
assert_auth_enforced() {
    sql "" "$GATE_QUERY"
    case "$HTTP_STATUS" in
        401)
            log "verified: unauthenticated requests are rejected (401)"
            ;;
        200)
            die "authentication is NOT enforced — an unauthenticated $GATE_QUERY returned 200. searchd_auth did not take effect, so every credential check in CI would be a false green."
            ;;
        *)
            die "unexpected response to the unauthenticated auth check (HTTP ${HTTP_STATUS:-none}): $HTTP_BODY"
            ;;
    esac
}

bootstrap() {
    local ci_hdr admin_hdr admin_pw err g rc deadline reported="" fresh=0

    validate_credentials
    ci_hdr="$(basic_hdr "$MC_CI_USER" "$MC_CI_PASSWORD")"
    deadline=$(( SECONDS + DAEMON_TIMEOUT ))

    # One gate: an authenticated request as the CI user. Authentication is
    # resolved before the statement executes, so a 200 proves the credential is
    # valid — and it is simultaneously the idempotency gate and the readiness
    # signal, since anonymous responses cannot distinguish "listening" from
    # "ready".
    while [ "$SECONDS" -lt "$deadline" ]; do
        sql "$ci_hdr" "$GATE_QUERY"
        case "$HTTP_STATUS" in
            200)
                log "user '$MC_CI_USER' already authenticates — nothing to bootstrap"
                assert_auth_enforced
                ready
                return 0
                ;;
            401)
                # Decisive only while auth.json is empty. With content in it, a
                # 401 may simply mean the daemon has not finished loading it.
                if [ ! -s "$AUTH_JSON" ]; then fresh=1; break; fi
                ;;
            "")
                : # no answer yet — daemon still starting
                ;;
            *)
                if [ "$reported" != "$HTTP_STATUS" ]; then
                    reported="$HTTP_STATUS"
                    log "gate returned unexpected HTTP $HTTP_STATUS while waiting: $HTTP_BODY"
                fi
                ;;
        esac
        sleep 0.1
    done

    if [ "$fresh" != 1 ]; then
        if [ "$HTTP_STATUS" = "401" ]; then
            die "$AUTH_JSON is not empty, so an earlier start bootstrapped the admin account, but '$MC_CI_USER' cannot authenticate. The admin password is generated per container start and never persisted, so this container holds no credential able to repair the account. Start from a fresh volume."
        fi
        die "daemon did not reach a usable state within ${DAEMON_TIMEOUT}s (last status: ${HTTP_STATUS:-none}, last body: ${HTTP_BODY:-none})"
    fi

    log "$AUTH_JSON is empty — bootstrapping admin '$ADMIN_USER'"
    admin_pw="$(gen_password)"
    if [ "${#admin_pw}" -lt 8 ]; then
        die "generated admin password is too short (${#admin_pw} chars)"
    fi

    # gosu is mandatory. Without the drop, auth.json is written root:root, the
    # daemon cannot read its own credentials, and it fails silently until the
    # next container start.
    rc=0
    printf '%s\n%s\n%s\n' "$ADMIN_USER" "$admin_pw" "$admin_pw" \
        | gosu manticore searchd --config "$CONF" --auth-non-interactive || rc=$?
    if [ "$rc" -ne 0 ]; then
        die "admin bootstrap failed: searchd --auth-non-interactive exited $rc"
    fi
    log "admin bootstrap finished"

    admin_hdr="$(basic_hdr "$ADMIN_USER" "$admin_pw")"

    log "creating user '$MC_CI_USER'"
    sql "$admin_hdr" "CREATE USER '$MC_CI_USER' IDENTIFIED BY '$MC_CI_PASSWORD'"
    if sql_failed; then
        err="$(sql_error)"
        if is_already_exists "$err"; then
            log "user '$MC_CI_USER' already exists — continuing to grants"
        else
            die "CREATE USER '$MC_CI_USER' failed (HTTP ${HTTP_STATUS:-none}): ${err:-$HTTP_BODY}"
        fi
    fi

    for g in read write schema; do
        sql "$admin_hdr" "GRANT $g ON * TO '$MC_CI_USER'"
        if sql_failed; then
            err="$(sql_error)"
            if is_already_exists "$err"; then
                log "grant $g ON * already present for '$MC_CI_USER'"
            else
                die "GRANT $g ON * TO '$MC_CI_USER' failed (HTTP ${HTTP_STATUS:-none}): ${err:-$HTTP_BODY}"
            fi
        else
            log "granted $g ON * to '$MC_CI_USER'"
        fi
    done

    # Nothing above is trusted on its own: the gate is also the proof.
    sql "$ci_hdr" "$GATE_QUERY"
    if [ "$HTTP_STATUS" != "200" ]; then
        die "'$MC_CI_USER' was created but still cannot authenticate (HTTP ${HTTP_STATUS:-none}): $HTTP_BODY"
    fi
    assert_auth_enforced
    ready
}

bootstrap &

exec /usr/local/bin/docker-entrypoint.sh "$@"
