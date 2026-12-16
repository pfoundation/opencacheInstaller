#!/bin/sh
# ─────────────────────────────────────────────────────────────────────────────
# OpenCache PoP installer — FreeBSD.
#
#   fetch -qo - https://raw.githubusercontent.com/pfoundation/opencacheInstaller/master/install-freebsd.sh \
#     | sh -s -- --pop-id PAR1 --baas-host <url> --baas-token <token>
#
# Turns a bare FreeBSD server into a serving OpenCache PoP, every component
# running under rc.d:
#
#   nginx            source-built (brotli, cache_purge, headers-more, geoip2,
#                    njs — scripts/build-nginx-freebsd.sh), single instance on
#                    public 80/443
#   config-watcher   node app (bundle native payload): validates staged configs
#                    with the host nginx and reloads it directly
#   prefix-monitor   node app, metrics on 127.0.0.1:9101
#   bird             pkg net/bird2 driven by rc.d/opencache_bird (renders
#                    bird.conf.template from env on every start)
#   birdwatcher      go build of alice-lg/birdwatcher at a pinned commit, only
#                    when the pin changes; the Go it installs for the build is
#                    removed again (best-effort)
#   addresses        rc.d/opencache_addresses: re-adds the content-class
#                    aliases the watcher manages at boot, before nginx/BIRD
#   alloy            official FreeBSD release binary (pinned below)
#   nginx-exporter   official FreeBSD release binary (best-effort)
#   geoip            scripts/geoip-update.sh + daily cron: GeoLite2 from the
#                    OpenCache mirror via the BaaS API (no MaxMind credentials
#                    on the node)
#   access logs      scripts/access-log-cleanup.sh + every-minute cron: deletes
#                    the per-property hourly access logs once Alloy shipped
#                    them, keeps the log disk above 10% free
#
# KNOWN LIMITS:
#   * A single nginx binds 80/443, so an upgrade that changes the nginx binary
#     restarts it — a brief blip. Config changes are reloads and are seamless.
#     --upgrade therefore drains the PoP first (health 503 draining, anycast
#     withdrawn; 300 s by default, --drain-seconds / --no-drain) and undrains
#     it once the restarted services run.
#   * bird2 is upgraded by pkg on every run, but a running BIRD keeps the
#     binary it started from. --upgrade restarts a BIRD that does not run the
#     installed bird2 inside the drain, so its BGP session drops and comes
#     back before the undrain; with --no-drain while nginx serves, or with
#     --skip-bird-restart, it only warns (pfoundation/opencache#330).
#   * QUIC/HTTP3 runs on the OpenSSL compat layer: no 0-RTT early data.
#
# SOURCE OF TRUTH is packaging/install-freebsd.sh in the private
# pfoundation/opencache repo; CI mirrors it to the public installer repo on
# each release tag — do not edit the public copy by hand.
#
# The runtime bundle is a tarball attached to a release on the PUBLIC installer
# repo, fetched anonymously — this repo is private, so its own release assets
# would be unreachable from a PoP. The bundle carries the host files, the
# compiled app payload (native/) and the rc.d services (freebsd/).
#
# Options: run it with --help, or read usage() below.
# ─────────────────────────────────────────────────────────────────────────────
set -eu

# The option list. A heredoc, not a sed range over "$0": piped into sh
# (`fetch … | sh -s -- --help`) there is no script file to read ($0 is "sh"),
# and in a C/POSIX locale a range ending on `─\{10,\}` never matched (`─` is
# three bytes; the interval repeats only the last), so --help printed the
# whole script (pfoundation/opencache#204).
usage() {
    cat << 'EOF'
── Usage ────────────────────────────────────────────────────────────────────
  install-freebsd.sh [options]

  --version <tag>        Bundle version (default: newest published vX.Y[.Z])
  --dir <path>           Install directory (default: /opt/opencache)
  --pop-id <id>          Node identity, e.g. PAR1
  --baas-host <url>      BaaS origin serving BOTH /items/* and /dsb/v1/*
  --baas-token <token>   Bearer token for both surfaces
  --baas-version <ver>   DSB API version segment (default: v1)
  --baas-project-id <id> Project UUID the PoP's KVS records live under
                         (deprecated aliases: --dus-upstream / --kvs-api-base
                          -> --baas-host, --dus-token -> --baas-token,
                          --kvs-project-id -> --baas-project-id)
  --geoip-account-id <id>, --geoip-license-key <key>
                         Retired (GeoIP comes from the OpenCache mirror via
                         the BaaS API) — accepted and ignored with a notice
  --logs-push-url <url>  ClickHouse warehouse ingest endpoint, e.g.
                         https://<warehouse>/loki/v1/push. Alloy ships
                         logs over OTLP to <origin>/v1/logs and metrics to
                         <origin>/ocmetrics/v1/metrics, both derived from it
  --logs-push-user <u>   Basic-auth user for it (default: opencache)
  --logs-push-password <pw>
  --bundle-tarball <p>   Install from a specific opencache-<ver>.tar.gz —
                         local path or http(s) URL (air-gap / local build /
                         mirror). Without it the newest published release
                         asset is used.
  --upgrade              Upgrade an existing install
  --drain-seconds <n>    On --upgrade, drain the PoP for n seconds before
                         restarting services (default 300, max 3600;
                         0 = no drain)
  --no-drain             Same as --drain-seconds 0
  --skip-bird-restart    On --upgrade, leave a BIRD that does not run the
                         installed bird2 running (default: restart it
                         inside the drain); the run warns instead
  --skip-ssh             Do not install SSH keys or touch sshd_config
  --skip-sysctl          Do not apply kernel tuning
  --skip-loader-conf     Do not write boot-time tunables to
                         /boot/loader.conf.local (pf state hash sizing)
  --skip-firewall        Do not enable pf or install the default ruleset
  --skip-ntp             Do not enable or start ntpd (time sync)
  --skip-local-resolver  Do not enable opencache_resolver (local caching DNS
                         for nginx on 127.0.0.1:5353); nginx keeps the
                         public resolvers
  --skip-hostname        Do not set the hostname from nodeConfig.serverName
  --skip-ipmi            Do not load ipmi(4) or add it to kld_list (BMC
                         hardware sensors; bare metal only)
  --skip-ossl            Do not load ossl(4) or add it to kld_list (kTLS
                         crypto driver); for this run only
  --skip-nginx-build     Fail instead of building nginx when it is missing
  --no-deploy            Lay everything down but do not start services
  --force-env            Overwrite .env values that are already populated
  --dry-run              Print what would happen, change nothing
  --yes, -y              Never prompt; take the documented default
  --help, -h

Re-running is safe. Node-local state (.env values, certs/, env/, cache
dirs, nginx/generated/) is never overwritten.
─────────────────────────────────────────────────────────────────────────────
EOF
}

INSTALLER_URL="https://raw.githubusercontent.com/pfoundation/opencacheInstaller/master/install-freebsd.sh"
# The PUBLIC repo whose GitHub releases carry the bundle (opencache-<ver>.tar.gz
# assets). The main repo is private, so its own release assets are useless to a
# PoP — this one is not. Populated by CI's publish-installer job.
INSTALLER_RELEASES_REPO="pfoundation/opencacheInstaller"

# ── Pinned third-party binaries ──────────────────────────────────────────────
# Bumped deliberately, never floating. alloy ships an official FreeBSD build;
# nginx-prometheus-exporter does too (goreleaser naming).
ALLOY_VERSION="v1.18.1"
ALLOY_URL="https://github.com/grafana/alloy/releases/download/${ALLOY_VERSION}/alloy-freebsd-amd64.zip"
NGINX_EXPORTER_VERSION="1.4.2"
NGINX_EXPORTER_URL="https://github.com/nginx/nginx-prometheus-exporter/releases/download/v${NGINX_EXPORTER_VERSION}/nginx-prometheus-exporter_${NGINX_EXPORTER_VERSION}_freebsd_amd64.tar.gz"
# birdwatcher has no release binaries (upstream publishes tags only), so it is
# built on the node from this upstream commit: the full SHA, never a branch or
# a tag (pfoundation/opencache#327). Bump BIRDWATCHER_COMMIT to take newer
# upstream code, BIRDWATCHER_BUILD_REV when installBirdwatcher builds
# differently: both are in the recipe marker, so either one rebuilds every PoP
# once, at its next install or --upgrade. 946564ad62c6 (VERSION 2.2.5) is
# upstream master since 2025-06-30, what every PoP built since then runs; the
# tag 2.2.5 is 20 commits older and has neither the `dualstack` option
# freebsd/birdwatcher.conf sets nor the BIRD 3 parsing.
BIRDWATCHER_REPO="https://github.com/alice-lg/birdwatcher.git"
BIRDWATCHER_COMMIT="946564ad62c657270f15e491a234ec648144cae7"
BIRDWATCHER_BUILD_REV=1

# ── SSH provisioning ─────────────────────────────────────────────────────────
# The ops key below plus everything currently published for the GitHub account
# are installed for root (and the invoking doas/sudo user, when any); password
# authentication is then disabled — but ONLY after at least one key verifiably
# landed in root's authorized_keys (lockout guard).
SSH_OPS_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINQFZdzxoig35GtInrJP91TSrDyPPMG/Hy5Izl8Hc3bW"
SSH_GITHUB_KEYS_URL="https://github.com/judsd.keys"

# ── Network bounds (pfoundation/opencache#363) ───────────────────────────────
# Seconds a network step before the drain may take as a whole. `fetch -T` is
# a per-read timeout, not a bound on the transfer: on oix1 a `fetch -T 15` of
# the ops keys sat for 5+ minutes on an established connection to an
# unreachable GitHub, and the `|| curl -m 15` behind it was never reached. So
# each download runs under timeout(1) (netBounded). OC_* override them for
# tests; anything but a positive integer keeps the default.
#
# A download goes through curl first (netDownload), whose --connect-timeout
# covers the TCP connect AND the TLS handshake. fetch(1)'s -T does not: on
# oix1 (FreeBSD 15.1), where Fastly's TLS answer never arrives, a
# `fetch -T 5` spun at 100% CPU until timeout(1) killed it
# (pfoundation/opencache#390). A bundle download that cannot connect fails in
# about a minute (three tries), naming the host it could not reach.
positiveIntOr() { case "$1" in '' | *[!0-9]* | 0 | 0*) echo "$2" ;; *) echo "$1" ;; esac; }
SSH_KEYS_TIMEOUT="$(positiveIntOr "${OC_SSH_KEYS_TIMEOUT:-}" 20)"
RELEASES_API_TIMEOUT="$(positiveIntOr "${OC_RELEASES_API_TIMEOUT:-}" 60)"
DOWNLOAD_TIMEOUT="$(positiveIntOr "${OC_DOWNLOAD_TIMEOUT:-}" 900)"
SHA256_TIMEOUT="$(positiveIntOr "${OC_SHA256_TIMEOUT:-}" 30)"
NET_CONNECT_TIMEOUT=15
NET_RETRY_DELAY="$(positiveIntOr "${OC_NET_RETRY_DELAY:-}" 5)"
NET_TIMED_OUT=0
NET_HOST=""
NET_REASON=""
NET_HTTP_STATUS=000
NET_RETRIES=""
NL='
'

INSTALL_DIR="/opt/opencache"
VERSION=""
MODE="install"
SKIP_SSH=0
SKIP_SYSCTL=0
SKIP_LOADER_CONF=0
SKIP_FIREWALL=0
SKIP_NTP=0
SKIP_LOCAL_RESOLVER=0
SKIP_HOSTNAME=0
SKIP_IPMI=0
SKIP_OSSL=0
SKIP_BIRD_RESTART=0
SKIP_NGINX_BUILD=0
NO_DEPLOY=0
FORCE_ENV=0
DRY_RUN=0
ASSUME_YES=0
BUNDLE_TARBALL=""
# How the bundle's sha256 was checked, for the summary (fetchBundle).
BUNDLE_CHECK=""
UPGRADE_DRAIN_SECONDS=300

OPT_POP_ID=""
OPT_BAAS_HOST=""
OPT_BAAS_TOKEN=""
OPT_BAAS_VERSION=""
OPT_BAAS_PROJECT_ID=""
OPT_LOGS_PUSH_URL=""
OPT_LOGS_PUSH_USER=""
OPT_LOGS_PUSH_PASSWORD=""

# Node-local state that must survive an upgrade. Deliberately maintained
# SEPARATELY from packaging/bundleManifest.txt: two independent lists means a
# mis-edit of one cannot silently clobber node state.
PROTECTED_PATHS=".env .env.sites certs env cache nginx/generated"

# Set while a bundle is being staged so an interrupted run leaves no debris.
# fetchBundle stages in "$INSTALL_DIR/$STAGE_PREFIX.XXXXXX".
STAGE_DIR=""
STAGE_PREFIX=".oc-bundle"
cleanup() { [ -n "$STAGE_DIR" ] && rm -rf "$STAGE_DIR"; return 0; }
trap cleanup EXIT

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
    C_RESET="$(printf '\033[0m')"; C_BOLD="$(printf '\033[1m')"
    C_RED="$(printf '\033[31m')"; C_GREEN="$(printf '\033[32m')"
    C_YELLOW="$(printf '\033[33m')"; C_BLUE="$(printf '\033[36m')"
else
    C_RESET=""; C_BOLD=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

step()  { echo; echo "${C_BOLD}${C_BLUE}==>${C_RESET} ${C_BOLD}$*${C_RESET}"; }
info()  { echo "    $*"; }
ok()    { echo "    ${C_GREEN}ok${C_RESET}   $*"; }
warn()  { echo "    ${C_YELLOW}warn${C_RESET} $*" >&2; }
err()   { printf '%s\n' "${C_RED}ERROR${C_RESET}: $*" >&2; }
die()   { err "$*"; exit 1; }

# Every mutating action funnels through run() so --dry-run stays honest.
run() {
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} $*" >&2
        return 0
    fi
    "$@"
}

# netBounded SECONDS CMD [ARG...] — runs CMD with stdin from /dev/null under
# timeout(1): TERM after SECONDS, KILL 5 s later (FreeBSD's timeout reaps
# every process CMD started). Returns CMD's status, 124 (or 128+signal) when
# it ran out of time — see netTimedOut.
netBounded() {
    nbSeconds="$1"
    shift
    if command -v timeout > /dev/null 2>&1; then
        timeout -k 5 "$nbSeconds" "$@" < /dev/null
    else
        "$@" < /dev/null
    fi
}

# netTimedOut STATUS [CLIENT] — whether a netBounded status means the bound
# cut it off: 124 (FreeBSD's timeout, also after its KILL), 137 (coreutils'
# after the KILL), or curl's own timeout 28. The other client is then not
# tried: the network that held one holds the other.
netTimedOut() {
    case "$1" in
        124 | 137) return 0 ;;
        28) [ "${2:-}" = curl ] ;;
        *) return 1 ;;
    esac
}

# netDownload FILE URL CLIENT... — netDownloadWithin DOWNLOAD_TIMEOUT.
netDownload() {
    netDownloadWithin "$DOWNLOAD_TIMEOUT" "$@"
}

# netDownloadWithin SECONDS FILE URL CLIENT... — downloads URL to FILE with
# the first CLIENT (curl or fetch) that is installed, within SECONDS.
#
# curl: --connect-timeout NET_CONNECT_TIMEOUT (the TCP connect and the TLS
# handshake), gives up below 1 KiB/s for 60 s or after SECONDS (-m, per
# attempt), and is retried twice, NET_RETRY_DELAY s apart, after a transient
# failure (a timeout, HTTP 408/429/5xx) that ended before SECONDS passed. A
# retry can outlast SECONDS: timeout(1) ends the whole run at SECONDS + 5,
# and its reason is then the bound, on the URL's own host. fetch: -T 60, under timeout(1) after SECONDS. The next client is
# tried only when this one is not installed (126/127): a timeout, an
# unreachable host or an HTTP error the other client meets too, and fetch(1)
# can spin through the whole bound in a stalled TLS handshake. A failed
# client's partial FILE is removed; the clients' output is never shown.
#
# On failure it sets NET_TIMED_OUT (1 for a timeout: netTimedOut), NET_HOST
# (the host it failed on — curl's last URL, so a redirect target is named;
# only the host, as the URL can carry a signature or a user:password@),
# NET_HTTP_STATUS (the HTTP status curl failed on, else 000), NET_REASON
# (one line) and NET_RETRIES (curl's retries, when it reports them);
# netFailureText prints them.
netDownloadWithin() {
    ndLimit="$1"
    ndFile="$2"
    ndUrl="$3"
    shift 3
    NET_TIMED_OUT=0
    NET_HOST="$(urlHost "$ndUrl")"
    NET_HTTP_STATUS=000
    NET_REASON=""
    NET_RETRIES=""
    for ndClient in "$@"; do
        ndStatus=0
        case "$ndClient" in
            curl)
                ndOut="$(netBounded "$((ndLimit + 5))" curl -fsL \
                    --connect-timeout "$NET_CONNECT_TIMEOUT" \
                    --speed-limit 1024 --speed-time 60 -m "$ndLimit" \
                    --retry 2 --retry-delay "$NET_RETRY_DELAY" --retry-max-time "$ndLimit" \
                    -w '%{http_code}\n%{url_effective}\n%{num_retries}\n%{errormsg}\n' \
                    -o "$ndFile" "$ndUrl" 2> /dev/null)" || ndStatus=$?
                ;;
            fetch)
                ndOut="$(netBounded "$ndLimit" fetch -qo "$ndFile" -T 60 "$ndUrl" 2>&1 > /dev/null)" || ndStatus=$?
                ;;
            *) return 1 ;;
        esac
        [ "$ndStatus" -eq 0 ] && return 0
        rm -f "$ndFile"
        netRecordFailure "$ndClient" "$ndStatus" "$ndOut" "$ndLimit"
        case "$ndStatus" in
            126 | 127) ;;
            *) return 1 ;;
        esac
    done
    return 1
}

# netRecordFailure CLIENT STATUS OUTPUT SECONDS — sets the NET_* of a
# failed netDownloadWithin attempt from the client's exit STATUS and OUTPUT
# (curl's -w lines: status, last URL, retries, error message; fetch's
# stderr).
netRecordFailure() {
    NET_HTTP_STATUS=000
    NET_RETRIES=""
    NET_TIMED_OUT=0
    netTimedOut "$2" "$1" && NET_TIMED_OUT=1
    case "$2" in
        124 | 137) NET_REASON="no complete download within $4 s"; return 0 ;;
        126 | 127) NET_REASON="$1 is not installed"; return 0 ;;
    esac
    if [ "$1" = fetch ]; then
        nrfLine="$(printf '%s\n' "$3" | tail -n 1)"
        nrfLine="${nrfLine##*: }"
        case "$nrfLine" in *://*) nrfLine="" ;; esac
        nrfLine="$(printf '%s' "$nrfLine" | tr -d '\000-\037\177' | cut -c1-200)"
        NET_REASON="fetch: ${nrfLine:-exit $2}"
        return 0
    fi
    nrfRest="$3"
    nrfCode="${nrfRest%%"$NL"*}"; nrfRest="${nrfRest#"$nrfCode"}"; nrfRest="${nrfRest#"$NL"}"
    nrfLast="${nrfRest%%"$NL"*}"; nrfRest="${nrfRest#"$nrfLast"}"; nrfRest="${nrfRest#"$NL"}"
    nrfTries="${nrfRest%%"$NL"*}"; nrfRest="${nrfRest#"$nrfTries"}"; nrfRest="${nrfRest#"$NL"}"
    nrfMsg="$(printf '%s' "${nrfRest%%"$NL"*}" | tr -d '\000-\037\177' | cut -c1-200)"
    case "$nrfLast" in
        http://* | https://*) NET_HOST="$(urlHost "$nrfLast")" ;;
    esac
    case "$nrfTries" in
        "" | *[!0-9]*) ;;
        *) NET_RETRIES="$nrfTries" ;;
    esac
    case "$nrfCode" in
        [1-5][0-9][0-9]) [ "$2" -ne 22 ] || NET_HTTP_STATUS="$nrfCode" ;;
    esac
    if [ -n "$nrfMsg" ]; then
        NET_REASON="$nrfMsg"
    elif [ "$NET_HTTP_STATUS" != 000 ]; then
        NET_REASON="HTTP $NET_HTTP_STATUS"
    else
        NET_REASON="curl exit $2"
    fi
}

# The last netDownloadWithin failure for a message: host, reason, retries —
# `release-assets.githubusercontent.com: Connection timed out after 15002
# milliseconds (2 retries)`.
netFailureText() {
    case "$NET_RETRIES" in
        "" | 0) printf '%s: %s' "${NET_HOST:-?}" "${NET_REASON:-failed}" ;;
        1) printf '%s: %s (1 retry)' "${NET_HOST:-?}" "${NET_REASON:-failed}" ;;
        *) printf '%s: %s (%s retries)' "${NET_HOST:-?}" "${NET_REASON:-failed}" "$NET_RETRIES" ;;
    esac
}

# The host of the http(s) URL $1: all a message names of a URL, which can
# carry a signature (a release asset's redirect) or a user:password@.
urlHost() {
    uhAuth="$(redactUserinfo "$1")"
    uhAuth="${uhAuth#*://}"
    uhAuth="${uhAuth%%[/?#]*}"
    uhAuth="${uhAuth##*@}"
    case "$uhAuth" in
        \[*) uhAuth="${uhAuth%%\]*}" ;;
        *) uhAuth="${uhAuth%%:*}" ;;
    esac
    printf '%s' "$uhAuth" | tr -cd 'A-Za-z0-9._~%:-'
}

# curl|sh consumes stdin; prompt from the controlling terminal, and probe it
# by actually opening it (the node can exist while the open fails — see the
# Linux installer for the war story).
hasTty() {
    [ -e /dev/tty ] || return 1
    (exec < /dev/tty) > /dev/null 2>&1
}

promptYesNo() {
    question="$1"; default="${2:-n}"; reply=""
    if [ "$ASSUME_YES" -eq 1 ] || ! hasTty; then
        [ "$default" = "y" ]
        return
    fi
    hint="[y/N]"; [ "$default" = "y" ] && hint="[Y/n]"
    printf '    %s %s ' "$question" "$hint" > /dev/tty
    read -r reply < /dev/tty || reply=""
    reply="${reply:-$default}"
    case "$reply" in [yY]*) return 0 ;; *) return 1 ;; esac
}

# promptValue QUESTION [secret] — the value typed at the terminal, on stdout
# (callers read it with `$(…)`). `secret` turns the terminal's echo off while
# it is typed (pfoundation/opencache#236): `stty -echo` before the prompt and
# the saved mode back after the read, on exit, and on INT/TERM/HUP/QUIT (dash
# runs no EXIT trap when a signal kills it, so the signal exits instead) — in
# a subshell, so its traps never replace the installer's. stdin is the
# terminal: no `stty -f`/`-F` (BSD vs GNU), no `read -s` (not POSIX). When
# stty cannot save the mode, the value is read with echo on.
#
# Ctrl-Z, then `fg`: while the job was stopped, the job-control shell (bash,
# zsh) put its own terminal mode back, echo on. SIGCONT turns echo off again.
# A trapped signal ends a `read` early in dash and FreeBSD's sh (bash reads
# on), so the read is retried while SIGCONT was what ended it; what was typed
# before the Ctrl-Z is gone either way (the terminal flushes its input on
# SUSP). Not covered: a SIGTERM sent to the installer's process alone (not to
# its process group, as Ctrl-C and a closed terminal do) leaves this subshell
# reading with echo off until Enter; `stty echo` repairs the terminal.
promptValue() {
    question="$1"; reply=""
    if [ "$ASSUME_YES" -eq 1 ] || ! hasTty; then
        return 1
    fi
    if [ "${2:-}" = secret ]; then
        reply="$(
            pvMode="$(stty -g < /dev/tty 2> /dev/null)" || pvMode=""
            pvCont=0
            if [ -n "$pvMode" ]; then
                trap 'stty "$pvMode" < /dev/tty 2> /dev/null' EXIT
                trap 'exit 130' INT TERM HUP QUIT
                trap 'pvCont=1; stty -echo < /dev/tty 2> /dev/null' CONT
                stty -echo < /dev/tty 2> /dev/null || :
            fi
            printf '    %s: ' "$question" > /dev/tty
            pvReply=""
            while :; do
                pvCont=0; pvPart=""
                if read -r pvPart < /dev/tty; then
                    pvReply="$pvReply$pvPart"
                    break
                fi
                # End of input, unless SIGCONT ended the read: the line typed
                # after `fg` is still to come.
                if [ "$pvCont" -eq 0 ]; then
                    pvReply=""
                    break
                fi
                pvReply="$pvReply$pvPart"
            done
            if [ -n "$pvMode" ]; then
                trap - CONT
                stty "$pvMode" < /dev/tty 2> /dev/null || :
                # The typed newline was not echoed.
                printf '\n' > /dev/tty
            fi
            printf '%s' "$pvReply"
        )" || reply=""
    else
        printf '    %s: ' "$question" > /dev/tty
        read -r reply < /dev/tty || reply=""
    fi
    [ -n "$reply" ] || return 1
    printf '%s' "$reply"
}

# ── .env helpers ─────────────────────────────────────────────────────────────
# Rewrite-through-a-loop rather than sed -i: tokens routinely contain /, &, |
# — all special on a sed replacement side — and BSD sed -i needs a suffix arg
# anyway.
envValue() {
    file="$1"; key="$2"
    [ -f "$file" ] || return 0
    grep -E "^${key}=" "$file" 2> /dev/null | head -1 | cut -d'=' -f2- || true
}

# ── Effective env values ─────────────────────────────────────────────────────
# The value a consumer will actually use for KEY, resolved exactly as the
# launchers and the config watcher (readLocalEnv) resolve it:
#
#   1. the root .env, SOURCED by a clean /bin/sh (only a fixed PATH), so
#      quotes, `export` and an empty `KEY=""` behave as on the node — used
#      when NON-EMPTY;
#   2. else, unless another key of KEY's credential group is set in .env,
#      the fleet / per-PoP env default the config watcher wrote to
#      env/.env.defaults (`OC_DEFAULT__<KEY>=<value>`, shell-quoted);
#   3. else nothing.
#
# Credential groups (eevCredentialGroup; ENV_CREDENTIAL_GROUPS in
# config-generator/src/envDefaults.ts, test-guarded) are all-or-nothing at
# the .env boundary, as in the watcher and freebsd/env-defaults.sh: a local
# OC_LOGS_PUSH_PASSWORD never pairs with a fleet push URL.
#
# Each file is sourced in a subshell (stdin from /dev/null: under
# `fetch | sh` stdin is this script), so nothing it sets leaks into the
# installer, and the eval expands only the (validated) NAME — a value is
# never re-parsed. A defaults file that is group- or world-writable, or that
# does not parse, is ignored with a warning naming the file (never a value).
#
# loadEffectiveEnvValue KEY sets EEV_VALUE in the CURRENT shell, which is what
# lets each warning print once per run; effectiveEnvValue KEY prints it.
# Both return 1, resolving nothing, for an invalid KEY.
EEV_VALUE=""
EEV_WARNED=""

eevWarnOnce() {
    case " $EEV_WARNED " in *" $1 "*) return 0 ;; esac
    EEV_WARNED="$EEV_WARNED $1"
    warn "$2"
}

# The keys of KEY's credential group, space-separated; nothing for a key in
# no group (the ALLOY_* tuning keys are per-key).
eevCredentialGroup() {
    case "${1:-}" in
        OC_LOGS_PUSH_URL | OC_LOGS_PUSH_USER | OC_LOGS_PUSH_PASSWORD | \
        OC_METRICS_PUSH_URL | OC_METRICS_PUSH_USER | OC_METRICS_PUSH_PASSWORD)
            echo "OC_LOGS_PUSH_URL OC_LOGS_PUSH_USER OC_LOGS_PUSH_PASSWORD OC_METRICS_PUSH_URL OC_METRICS_PUSH_USER OC_METRICS_PUSH_PASSWORD" ;;
    esac
}

loadEffectiveEnvValue() {
    EEV_VALUE=""
    case "${1:-}" in
        "" | [!ABCDEFGHIJKLMNOPQRSTUVWXYZ]* | *[!ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*)
            return 1 ;;
    esac

    # `.` searches PATH for a name without a slash.
    eevEnv="$ENV_FILE"
    case "$eevEnv" in /* | ./* | ../*) ;; *) eevEnv="./$eevEnv" ;; esac
    if [ -f "$eevEnv" ]; then
        # Prints `=<value>` when KEY is set, `!` when another key of its
        # credential group is (KEY then takes nothing from the defaults).
        # shellcheck disable=SC2016,SC2046
        if eevOut="$(env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin /bin/sh -c '
                . "$1" > /dev/null 2>&1
                eval "_v=\${$2:-}"
                if [ -n "$_v" ]; then printf "=%s" "$_v"; exit 0; fi
                shift 2
                for _k in "$@"; do
                    eval "[ -z \"\${$_k:-}\" ]" || { printf "!"; exit 0; }
                done
                exit 0' sh "$eevEnv" "$1" $(eevCredentialGroup "$1") < /dev/null 2> /dev/null)"; then
            case "$eevOut" in
                =*) EEV_VALUE="${eevOut#=}"; eevOut=""; return 0 ;;
                "!") eevOut=""; return 0 ;;
            esac
        else
            eevWarnOnce env "$ENV_FILE could not be evaluated — its values are ignored here"
        fi
        eevOut=""
    fi

    eevFile="$INSTALL_DIR/env/.env.defaults"
    case "$eevFile" in /* | ./* | ../*) ;; *) eevFile="./$eevFile" ;; esac
    [ -f "$eevFile" ] || return 0
    if [ -n "$(find -L "$eevFile" -prune \( -perm -0020 -o -perm -0002 \) -print 2> /dev/null || echo bad)" ]; then
        eevWarnOnce defaults-mode "$eevFile is group- or world-writable (or could not be checked) — fleet/per-PoP env defaults ignored"
        return 0
    fi
    # unset first: an OC_DEFAULT__* inherited from the installer's own
    # environment must never stand in for the file.
    if ! EEV_VALUE="$(exec 2> /dev/null < /dev/null
        unset "OC_DEFAULT__$1"
        . "$eevFile" > /dev/null
        eval "printf '%s' \"\${OC_DEFAULT__$1:-}\"")"; then
        EEV_VALUE=""
        eevWarnOnce defaults-parse "$eevFile could not be evaluated — fleet/per-PoP env defaults ignored"
    fi
    return 0
}

effectiveEnvValue() {
    loadEffectiveEnvValue "${1:-}" || return 1
    printf '%s' "$EEV_VALUE"
}

# True when $1 holds a control character (U+0000–U+001F, U+007F) — e.g. the
# trailing CR a CRLF-edited .env leaves behind.
hasControlChar() {
    [ "$(printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177')" != "$1" ]
}

setEnvKv() {
    file="$1"; key="$2"; val="$3"
    tmp="$(mktemp)"; found=0
    if [ -f "$file" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            if [ "$found" -eq 0 ] && [ "${line%%=*}" = "$key" ] && [ "${line#*=}" != "$line" ]; then
                printf '%s=%s\n' "$key" "$val" >> "$tmp"
                found=1
            else
                printf '%s\n' "$line" >> "$tmp"
            fi
        done < "$file"
    fi
    [ "$found" -eq 1 ] || printf '%s=%s\n' "$key" "$val" >> "$tmp"
    # cat-over rather than mv: preserves the original inode and 0600 mode.
    # umask 077: a file that is not there yet is created 0600, never readable
    # by anyone else before its first secret lands.
    (umask 077; cat "$tmp" > "$file")
    rm -f "$tmp"
}

# Applies a value from an explicit CLI flag ("" = flag absent = no-op). Same
# asymmetric conflict rule as the Linux installer: template defaults lose to
# flags, operator-set values win unless --force-env.
setEnvFromFlag() {
    file="$1"; key="$2"; val="$3"
    [ -n "$val" ] || return 0
    cur="$(envValue "$file" "$key")"
    if [ -n "$cur" ] && [ "$cur" != "$val" ] \
        && [ "$ENV_WAS_CREATED" -eq 0 ] && [ "$FORCE_ENV" -eq 0 ]; then
        warn "$key differs from the value already in .env — keeping the existing one (--force-env to replace)"
        return 0
    fi
    [ "$cur" = "$val" ] && return 0
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} set $key in $file"
        return 0
    fi
    setEnvKv "$file" "$key" "$val"
}

# Collect BAAS_HOST from whichever flag supplied it — two different values is
# a contradiction the operator must resolve (one origin serves both surfaces).
# Same rule (and same war story) as the Linux installer. Trimmed, and checked
# by the runtime's rule (baasHostProblem): a value the config watcher and
# prefix-monitor refuse at startup is refused here, without printing it.
setBaasHost() {
    val="$(trimSpace "$1")"; flag="$2"
    sbhProblem="$(baasHostProblem "$val")"
    if [ -n "$sbhProblem" ]; then
        die "$flag $sbhProblem (its value is not shown)"
    fi
    if [ -n "$OPT_BAAS_HOST" ] && [ "$OPT_BAAS_HOST" != "$val" ]; then
        die "conflicting values for the BaaS origin: '$(redactUserinfo "$OPT_BAAS_HOST")' vs $flag '$(redactUserinfo "$val")'. BAAS_HOST is ONE origin serving both /items/* and /dsb/v1/* — pass a single --baas-host."
    fi
    OPT_BAAS_HOST="$val"
}

# ── Re-run hint ──────────────────────────────────────────────────────────────
# rerunCommand prints the command that runs this installer again exactly as
# it was invoked, for hints printed when a run stops half-way. Never "$0":
# piped into sh (`fetch … | sh -s -- --upgrade`, the documented upgrade) $0
# is "sh", and `$0 --upgrade` read `sh --upgrade` (pfoundation/opencache#220).
# Every option of this run is kept, since a re-run without --skip-firewall,
# --bundle-tarball or --dir does something else. The parser records each
# option as it consumes it (recordRunArg), so a value is exactly what the
# parser took as one.

# The flags whose value is a secret: never printed back.
isSecretFlag() {
    case "$1" in
        --baas-token | --dus-token | --logs-push-password | --geoip-license-key | --gcloud-api-key)
            return 0 ;;
    esac
    return 1
}

# The retired flags: accepted and ignored, so left out of the re-run command
# — a hint asking for a value nothing reads would be refused when pasted
# with its '<redacted>' (pfoundation/opencache#236).
isRetiredFlag() {
    case "$1" in
        --geoip-account-id | --geoip-license-key | --gcloud-metrics-id | --gcloud-logs-id | --gcloud-api-key)
            return 0 ;;
    esac
    return 1
}

# The flags whose parser arm takes the next word as their value (--geoip-*
# only when it does not start with --). Test-guarded against the parser.
takesValue() {
    case "$1" in
        --version | --dir | --pop-id | --baas-host | --baas-token | \
        --dus-upstream | --kvs-api-base | --dus-token | --kvs-project-id | \
        --baas-version | --baas-project-id | --geoip-account-id | \
        --geoip-license-key | --gcloud-metrics-id | --gcloud-logs-id | \
        --gcloud-api-key | --logs-push-url | --logs-push-user | \
        --logs-push-password | --bundle-tarball | --drain-seconds)
            return 0 ;;
    esac
    return 1
}

# $1 as one shell word: as-is when it is plain, else single-quoted.
shellWord() {
    case "$1" in
        "" | *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./:=@%+,-]*)
            printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
        *) printf '%s' "$1" ;;
    esac
}

# True when $1 is a URL host with an optional port: a name of letters,
# digits and . _ ~ % - (or an [IP literal]), then nothing or :<digits>.
isHostPort() {
    case "$1" in
        \[*\]*)
            # Up to the first ], which holds no other [.
            ihpPort="${1#*\]}"; ihpHost="${1%"$ihpPort"}"
            case "$ihpHost" in \[\] | \[*\[*) return 1 ;; esac
            ;;
        *)
            case "$1" in
                *:*) ihpHost="${1%%:*}"; ihpPort=":${1#*:}" ;;
                *) ihpHost="$1"; ihpPort="" ;;
            esac
            case "$ihpHost" in
                "" | *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._~%-]*) return 1 ;;
            esac
            ;;
    esac
    case "$ihpPort" in
        "" | :) return 0 ;;
        :*[!0123456789]*) return 1 ;;
        :*) return 0 ;;
    esac
    return 1
}

# $1 with the user[:password]@ of a scheme://user:password@host/… URL
# replaced by <redacted>@; anything else unchanged. The userinfo ends at the
# last @ of the authority (up to the first / ? or #) when the rest of the
# authority is a valid host[:port], so an @ in the path, query or fragment of
# a valid URL stays (pfoundation/opencache#220). A password with an unencoded
# / ? or # mostly leaves no valid authority (user:pa/ss@host reads as host
# "user", port "pa"); the userinfo then runs to the last @ a valid host[:port]
# follows — or to the last @ — so none of the password is printed
# (pfoundation/opencache#236).
#
# Not caught, because the text before the first / ? or # IS a valid
# authority, so the URL reads as one for another host with that @ in its path
# (as curl and fetch(1) read it too) — percent-encode / ? # @ (%2F %3F %23
# %40) in a user name or password:
#   * a password that starts with / ? or # — user:/pw@host: host "user",
#     empty port;
#   * a password whose / ? or # follows only digits — user:123/x@host: port 123;
#   * a password whose / ? or # follows an unencoded @ — user:p@ss/x@host:
#     host "ss";
#   * a user-only token holding / ? or # — https://to/ken@host: host "to".
# Redacting those would also redact the @ in the path of a valid URL.
redactUserinfo() {
    case "$1" in
        *://*@*) ;;
        *) printf '%s' "$1"; return 0 ;;
    esac
    ruScheme="${1%%://*}://"
    ruRest="${1#*://}"
    ruAuthority="${ruRest%%[/?#]*}"
    if isHostPort "${ruAuthority##*@}"; then
        case "$ruAuthority" in
            *@*) printf '%s<redacted>@%s' "$ruScheme" "${ruRest#"${ruAuthority%@*}@"}" ;;
            *) printf '%s' "$1" ;;
        esac
        return 0
    fi
    ruUser=""; ruTail="$ruRest"; ruBest=""
    while :; do
        case "$ruTail" in *@*) ;; *) break ;; esac
        ruUser="$ruUser${ruTail%%@*}@"
        ruTail="${ruTail#*@}"
        if isHostPort "${ruTail%%[/?#]*}"; then ruBest="$ruUser"; fi
    done
    [ -n "$ruBest" ] || ruBest="$ruUser"
    printf '%s<redacted>@%s' "$ruScheme" "${ruRest#"$ruBest"}"
}

# $1 without its leading and trailing whitespace, as the runtime reads
# BAAS_HOST (prefix-monitor trims it; config-generator's URL parser does).
trimSpace() {
    tsValue="$1"
    while :; do
        case "$tsValue" in [[:space:]]*) tsValue="${tsValue#?}" ;; *) break ;; esac
    done
    while :; do
        case "$tsValue" in *[[:space:]]) tsValue="${tsValue%?}" ;; *) break ;; esac
    done
    printf '%s' "$tsValue"
    tsValue=""
}

# Why $1 (trimmed — trimSpace) cannot be BAAS_HOST, on stdout; nothing when it
# can. The runtime's rule (baasHostProblem in config-generator/src/baasHost.ts
# and prefix-monitor/src/baasHost.ts, pfoundation/opencache#241), in sh:
# BAAS_HOST is an origin the request paths are appended to, so it is refused
#   * with any "@" — credentials, or a password whose unencoded / ? or # moved
#     its "@" out of the authority (https://user:12/x@host);
#   * with a query string or fragment ("?" or "#");
#   * when it is not a URL, or not an http:// or https:// one.
# The reason never includes the value. "Not a URL" is the URL parser's
# verdict, approximated: the host[:port] after the // is a name (no
# whitespace, % < > [ ] \ ^ |; a name ending in a number must be a dotted
# IPv4 address, each part 0-255) or an [IPv6 literal] of hex digits, ":" and
# ".", the port 0-65535. It agrees with the runtime on every case in
# config-generator/test/fixtures/baasHostCases.json, and is stricter than the
# parser on a few it would accept (no // after the scheme, a %-encoded or
# empty host, a backslash, whitespace in the path — which .env could not hold
# unquoted anyway). Known looser — accepted here, refused by the parser, so the
# config watcher and prefix-monitor exit at startup with "is not a valid URL"
# (none can hold an @, ? or #, so nothing leaks): an [IPv6 literal] of the
# right characters in a wrong shape ([1:2], [:], [1::2::3]); a non-ASCII name
# the parser's IDNA step rejects (U+FFFD, a zero-width non-joiner, a leading
# combining mark, Hebrew next to Latin); full-width digits or dots that make
# the name end in a number (a.１２３, a。1). The fixture's installerLooser list
# pins them. Invalid punycode (xn--a, a.xn--) is accepted here too, and refused
# by some Node releases' parser only (20.20, 24.16; 24.22 accepts it), so the
# fixture lists it nowhere.
baasHostProblem() {
    case "$1" in
        *@*)
            echo 'must not contain credentials (user:password@, or any "@") — the BaaS authenticates with BAAS_TOKEN alone, and no request can be made to a URL that carries credentials'
            return 0 ;;
        *[?#]*)
            echo 'must not contain a query string or fragment ("?" or "#") — the request paths are appended to it'
            return 0 ;;
    esac
    bhpNotUrl="is not a valid URL — expected an origin such as https://baas.example.com"
    case "$1" in
        *[[:space:][:cntrl:]]*) echo "$bhpNotUrl"; return 0 ;;
        [Hh][Tt][Tt][Pp]://* | [Hh][Tt][Tt][Pp][Ss]://*) ;;
        [Hh][Tt][Tt][Pp]:* | [Hh][Tt][Tt][Pp][Ss]:*) echo "$bhpNotUrl"; return 0 ;;
        [ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz]*:*)
            # Any other scheme (a valid URL of another kind; "host:port" reads
            # as one too).
            case "${1%%:*}" in
                *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+.-]*) echo "$bhpNotUrl" ;;
                *) echo "must be an http:// or https:// URL" ;;
            esac
            return 0 ;;
        *) echo "$bhpNotUrl"; return 0 ;;
    esac
    bhpAuthority="${1#*://}"; bhpAuthority="${bhpAuthority%%/*}"
    case "$bhpAuthority" in
        \[*\]*)
            bhpPort="${bhpAuthority#*\]}"; bhpHost="${bhpAuthority%"$bhpPort"}"
            bhpHost="${bhpHost#\[}"; bhpHost="${bhpHost%\]}"
            case "$bhpHost" in
                *:*) ;;
                *) echo "$bhpNotUrl"; return 0 ;;
            esac
            case "$bhpHost" in
                *[!0123456789abcdefABCDEF:.]*) echo "$bhpNotUrl"; return 0 ;;
            esac
            ;;
        *)
            case "$bhpAuthority" in
                *:*) bhpHost="${bhpAuthority%%:*}"; bhpPort=":${bhpAuthority#*:}" ;;
                *) bhpHost="$bhpAuthority"; bhpPort="" ;;
            esac
            case "$bhpHost" in
                "" | *%* | *\<* | *\>* | *\[* | *\]* | *\\* | *^* | *"|"*)
                    echo "$bhpNotUrl"; return 0 ;;
            esac
            if ! baasHostIpv4Ok "$bhpHost"; then
                echo "$bhpNotUrl"; return 0
            fi
            ;;
    esac
    case "$bhpPort" in
        "" | :) ;;
        :*[!0123456789]*) echo "$bhpNotUrl"; return 0 ;;
        :*)
            bhpPort="${bhpPort#:}"
            while :; do
                case "$bhpPort" in 0?*) bhpPort="${bhpPort#0}" ;; *) break ;; esac
            done
            if [ "${#bhpPort}" -gt 5 ] || [ "$bhpPort" -gt 65535 ]; then
                echo "$bhpNotUrl"; return 0
            fi
            ;;
        *) echo "$bhpNotUrl"; return 0 ;;
    esac
    return 0
}

# False when the host name $1 ends in a number (its last label, one trailing
# dot aside, is digits or 0x…) but is not a dotted IPv4 address of four parts
# 0-255 without leading zeros: the URL parser reads such a name as an IPv4
# address (https://10.0.0.256, https://baas.123 are no URLs). Stricter than
# the parser on its shorthands (127.1, octal 010.0.0.1).
baasHostIpv4Ok() {
    bhiHost="${1%.}"
    case "${bhiHost##*.}" in
        "" | *[!0123456789]*)
            case "${bhiHost##*.}" in 0[xX]*) ;; *) return 0 ;; esac ;;
    esac
    bhiParts=0
    bhiRest="$bhiHost."
    while [ -n "$bhiRest" ]; do
        bhiPart="${bhiRest%%.*}"; bhiRest="${bhiRest#*.}"
        bhiParts=$((bhiParts + 1))
        case "$bhiPart" in
            [0123456789] | [123456789][0123456789] | 1[0123456789][0123456789] | \
            2[01234][0123456789] | 25[012345]) ;;
            *) return 1 ;;
        esac
    done
    [ "$bhiParts" -eq 4 ]
}

# Appends one parsed option to RUN_ARGS: the flag $1 and, when the parser took
# the next word as its value ($3 = 2 words consumed), the value $2 — printed
# as '<redacted>' for a secret flag, with a URL's user:password@ redacted.
# A value still holding "<redacted>" is a pasted hint whose secrets were not
# filled in: refused, or it would land in .env, where a corrected run keeps
# it unless --force-env. A retired flag is left out, value and all.
RUN_ARGS=""
recordRunArg() {
    if isRetiredFlag "$1"; then
        return 0
    fi
    RUN_ARGS="$RUN_ARGS $(shellWord "$1")"
    [ "$3" -eq 2 ] || return 0
    case "$2" in
        *"<redacted>"*) die "$1: replace '<redacted>' with the real value" ;;
    esac
    if isSecretFlag "$1"; then
        RUN_ARGS="$RUN_ARGS '<redacted>'"
    else
        RUN_ARGS="$RUN_ARGS $(shellWord "$(redactUserinfo "$2")")"
    fi
}

# The file this run reads, when there is one — under any name, a renamed
# local copy too — so a re-run runs the same installer. Piped (`sh -s`) $0 is
# the shell: a bare name, or the path of a binary that is not this script.
SELF_PATH=""
if [ -f "$0" ] && [ -r "$0" ] && grep -qF 'OPENCACHE_INSTALL_LIB:-0' "$0" 2> /dev/null; then
    SELF_PATH="$(CDPATH='' cd -- "$(dirname -- "$0")" 2> /dev/null && pwd)/${0##*/}" || SELF_PATH=""
fi

rerunCommand() {
    if [ -n "$SELF_PATH" ]; then
        printf 'sh %s%s' "$(shellWord "$SELF_PATH")" "$RUN_ARGS"
    else
        printf 'fetch -qo - %s | sh -s --%s' "$INSTALLER_URL" "$RUN_ARGS"
    fi
}

# The error for an argument the parser does not know, which must never print
# a secret (pfoundation/opencache#236). A value-taking option followed by a
# secret option takes that option as its value (`--pop-id --baas-token TOKEN`),
# and the token is then the unknown argument. So the word is printed only when
# it looks like an option (starts with -) and is not where a value would be:
# right after a value-taking option (the one parsed last, or the word it took
# as its value), or after a secret value (the rest of a secret holding a
# space). Of an --option=value word only the option is printed. PARSED_FLAG,
# PARSED_VALUE and PARSED_COUNT describe the option parsed last.
unknownArgument() {
    uaShow=1
    case "$1" in -*) ;; *) uaShow=0 ;; esac
    uaPrev="$PARSED_FLAG"
    [ "$PARSED_COUNT" -ne 2 ] || uaPrev="$PARSED_VALUE"
    if takesValue "$uaPrev"; then uaShow=0; fi
    if [ "$PARSED_COUNT" -eq 2 ] && isSecretFlag "$PARSED_FLAG"; then uaShow=0; fi
    uaPrev=""
    if [ "$uaShow" -eq 1 ]; then
        case "$1" in
            *=*) err "unknown argument: ${1%%=*}=… (value not shown) — an option takes its value as the next word: ${1%%=*} <value>" ;;
            *) err "unknown argument: $1" ;;
        esac
    elif [ -z "$PARSED_FLAG" ]; then
        err "unexpected argument (not shown, as it may be a secret) — every option starts with --"
    elif [ "$PARSED_COUNT" -eq 2 ]; then
        err "unexpected argument after the value of $PARSED_FLAG (not shown, as it may be a secret) — did an option miss its value?"
    else
        err "unexpected argument after $PARSED_FLAG (not shown, as it may be a secret) — did an option miss its value?"
    fi
}

# --drain-seconds $1: a whole number of seconds, 0..3600. Leading zeros are
# dropped first ($((0300)) would read octal). A value that is not digits is
# not shown: it may be a secret the option took as its value.
setDrainSeconds() {
    sdsValue="$1"
    case "$sdsValue" in
        "" | *[!0123456789]*)
            err "--drain-seconds needs a whole number of seconds from 0 to 3600 (value not shown)"
            usage; exit 1 ;;
    esac
    while :; do
        case "$sdsValue" in 0?*) sdsValue="${sdsValue#0}" ;; *) break ;; esac
    done
    if [ "${#sdsValue}" -gt 4 ] || [ "$sdsValue" -gt 3600 ]; then
        err "--drain-seconds $sdsValue is out of range — 0 to 3600 seconds"
        usage; exit 1
    fi
    UPGRADE_DRAIN_SECONDS="$sdsValue"
    sdsValue=""
}

# ── Argument parsing ─────────────────────────────────────────────────────────
PARSED_FLAG=""; PARSED_VALUE=""; PARSED_COUNT=0
while [ $# -gt 0 ]; do
    runArgFlag="$1"; runArgValue="${2-}"; runArgCount=$#
    case "$1" in
        --version)           VERSION="${2:?--version needs a value}"; shift 2 ;;
        --dir)               INSTALL_DIR="${2:?--dir needs a value}"; shift 2 ;;
        --pop-id)            OPT_POP_ID="${2:?}"; shift 2 ;;
        --baas-host)         setBaasHost "${2:?}" --baas-host; shift 2 ;;
        --baas-token)        OPT_BAAS_TOKEN="${2:?}"; shift 2 ;;
        # Deprecated aliases, kept so one set of
        # provisioning docs works on both platforms.
        --dus-upstream)      setBaasHost "${2:?}" --dus-upstream; shift 2 ;;
        --kvs-api-base)      setBaasHost "${2:?}" --kvs-api-base; shift 2 ;;
        --dus-token)         OPT_BAAS_TOKEN="${2:?}"; shift 2 ;;
        --kvs-project-id)    OPT_BAAS_PROJECT_ID="${2:?}"; shift 2 ;;
        --baas-version)      OPT_BAAS_VERSION="${2:?}"; shift 2 ;;
        --baas-project-id)   OPT_BAAS_PROJECT_ID="${2:?}"; shift 2 ;;
        # Retired: GeoIP comes from the OpenCache mirror through the BaaS API.
        # Accepted (value included) and ignored so existing runbooks don't break.
        --geoip-account-id|--geoip-license-key)
            warn "$1 is retired and ignored (GeoIP databases come from the OpenCache mirror via the BaaS API)"
            case "${2:-}" in --* | "") shift ;; *) shift 2 ;; esac ;;
        # Retired: nothing ships to Grafana Cloud anymore (logs AND metrics go
        # to the ClickHouse warehouse). Accepted (and ignored with a warning)
        # so existing provisioning scripts don't break.
        --gcloud-metrics-id|--gcloud-logs-id|--gcloud-api-key)
            warn "$1 is retired (observability ships to the ClickHouse warehouse — use --logs-push-*)"; shift 2 ;;
        --logs-push-url)      OPT_LOGS_PUSH_URL="${2:?}"; shift 2 ;;
        --logs-push-user)     OPT_LOGS_PUSH_USER="${2:?}"; shift 2 ;;
        --logs-push-password) OPT_LOGS_PUSH_PASSWORD="${2:?}"; shift 2 ;;
        --bundle-tarball)    BUNDLE_TARBALL="${2:?}"; shift 2 ;;
        --upgrade)           MODE="upgrade"; shift ;;
        --drain-seconds)     setDrainSeconds "${2:?--drain-seconds needs a value}"; shift 2 ;;
        --no-drain)          UPGRADE_DRAIN_SECONDS=0; shift ;;
        --skip-bird-restart) SKIP_BIRD_RESTART=1; shift ;;
        --skip-ssh)          SKIP_SSH=1; shift ;;
        --skip-sysctl)       SKIP_SYSCTL=1; shift ;;
        --skip-loader-conf)  SKIP_LOADER_CONF=1; shift ;;
        --skip-firewall)     SKIP_FIREWALL=1; shift ;;
        --skip-ntp)          SKIP_NTP=1; shift ;;
        --skip-local-resolver) SKIP_LOCAL_RESOLVER=1; shift ;;
        --skip-hostname)     SKIP_HOSTNAME=1; shift ;;
        --skip-ipmi)         SKIP_IPMI=1; shift ;;
        --skip-ossl)         SKIP_OSSL=1; shift ;;
        --skip-nginx-build)  SKIP_NGINX_BUILD=1; shift ;;
        --no-deploy)         NO_DEPLOY=1; shift ;;
        --force-env)         FORCE_ENV=1; shift ;;
        --dry-run)           DRY_RUN=1; shift ;;
        --yes | -y)          ASSUME_YES=1; shift ;;
        --help | -h)         usage; exit 0 ;;
        *)                   unknownArgument "$1"; usage; exit 1 ;;
    esac
    recordRunArg "$runArgFlag" "$runArgValue" $((runArgCount - $#))
    PARSED_FLAG="$runArgFlag"; PARSED_VALUE="$runArgValue"; PARSED_COUNT=$((runArgCount - $#))
done
unset runArgFlag runArgValue runArgCount PARSED_FLAG PARSED_VALUE PARSED_COUNT

ENV_FILE="$INSTALL_DIR/.env"
ENV_WAS_CREATED=0
NGINX_BIN="/usr/local/sbin/nginx"
# Set by installNginx when this run actually (re)built the binary — decides
# restart vs reload on upgrade.
NGINX_REBUILT=0
# Set by syncHostname when this run changed the running hostname — Alloy reads
# it only at start, so the upgrade restarts it.
HOSTNAME_CHANGED=0
# Set by configureTimezone when this run moved the host from a zone that is
# not UTC to UTC — the upgrade then restarts nginx instead of reloading it,
# so the master runs with TZ=UTC pinned (nginx re-reads /etc/localtime at a
# reload, but a TZ in the master's environment survives one).
TIMEZONE_CHANGED=0
# Set by configurePf when it found pf not running and left it off (an
# --upgrade, or an install whose pf.conf is not the bundled default;
# pfoundation/opencache#263) — repeated in the summary with PF_ENABLE_NOTE
# (whether pf_enable was YES already or this run set it).
PF_LEFT_OFF=0
PF_ENABLE_NOTE=""
# The drain marker rc.d/opencache_nginx drain creates and undrain removes
# (prefix-monitor answers 503 draining while it exists). Set by drainForUpgrade:
# UPGRADE_DRAINED=1 once this run drained the node, for how long.
DRAIN_MARKER="${OC_DRAIN_MARKER:-/tmp/shutdown}"
# The drain hold (holdDrainForUpgrade, pfoundation/opencache#370): while it
# names this run, rc.d/opencache_nginx's start keeps the drain marker, so an
# nginx restart inside the drain does not end it before undrainAfterUpgrade.
DRAIN_HOLD="${OC_NGINX_DRAIN_HOLD:-/var/run/opencache-nginx.drain-hold}"
UPGRADE_DRAINED=0
UPGRADE_DRAIN_ELAPSED=0
DRAIN_SLEEP_PID=""
# Set by stopWatcherForUpgrade when it stopped a running watcher before the
# drain (pfoundation/opencache#280); cleared once it runs again.
UPGRADE_WATCHER_STOPPED=0
# Set by restartNginxForUpgrade when the nginx restart gave up on processes
# stuck in the kernel (pfoundation/opencache#281): the node stays drained.
# NGINX_RESTARTING: that restart is running (or its outcome not read yet).
NGINX_RESTART_STUCK=0
NGINX_RESTARTING=0
# Where an INT/TERM/HUP lands during an upgrade (upgradeInterrupted): drain
# (from the watcher stop through the drain wait) or restart (the restart
# step); UPGRADE_DRAIN_BEGUN=1 once the drain verb was called.
UPGRADE_PHASE=""
UPGRADE_DRAIN_BEGUN=0
# The output of the last svcResult call.
SVC_RESULT_OUT=""
ALLOY_INPUTS_HASH_BEFORE=""
# Set by installAlloy when this run installed a new alloy binary, with the
# version it replaced (`none` without one): a running Alloy keeps the old one
# until it restarts, so the upgrade restarts it (pfoundation/opencache#325).
# ALLOY_SUMMARY: what the upgrade did about it, for the summary.
ALLOY_REINSTALLED=0
ALLOY_PREVIOUS_VERSION=""
ALLOY_SUMMARY=""
# Set by restartBirdForUpgrade when it restarted a BIRD that did not run the
# installed bird2 (pfoundation/opencache#330): waitForBgpAfterBirdRestart
# then waits for bgp1 before the undrain. BIRD_SUMMARY: what the upgrade did
# about a stale BIRD, for the summary.
BIRD_RESTARTED=0
BIRD_SUMMARY=""
# The memory-tier tmpfs (pfoundation/opencache#296), set by memoryTierPlan:
# its mountpoint, configured size and source (MT_BAD: ignored sources), the
# mounted size and what to do (MT_ACTION). MEMORY_TIER_RESULT: what this run
# did about a size that differed, for the summary. MEMORY_TIER_REMOUNTING: a
# remount is between its umount and its mount. MEMORY_TIER_LEFT_DOWN: neither
# size mounted again, nginx not started. MEMORY_TIER_HOLD: deployServices
# created the drain marker so the watcher's first cycle starts no nginx.
MT_MOUNT=""
MT_WANTED=""
MT_SOURCE=""
MT_BAD="-"
MT_BAD_WARNED=0
MT_MOUNTED=""
MT_ACTION=""
MT_MOUNT_ERR=""
MTG_VERDICT=ok
MTG_TEXT=""
MEMORY_TIER_RESULT=""
MEMORY_TIER_REMOUNTING=0
MEMORY_TIER_LEFT_DOWN=0
MEMORY_TIER_HOLD=0

fileHash() {
    f="$1"
    [ -f "$f" ] || return 0
    sha256 -q "$f" 2> /dev/null || sha256sum "$f" | cut -d' ' -f1
}

# Everything a running Alloy only picks up at start: its config, its launcher
# and the env-defaults helper the launcher sources. A missing file hashes as
# empty.
alloyInputsHash() {
    printf '%s %s %s' \
        "$(fileHash "$INSTALL_DIR/alloy/config.alloy")" \
        "$(fileHash "$INSTALL_DIR/freebsd/launch-alloy.sh")" \
        "$(fileHash "$INSTALL_DIR/freebsd/env-defaults.sh")"
}

# ── Preflight ────────────────────────────────────────────────────────────────
preflight() {
    step "Preflight"

    [ "$(uname -s)" = "FreeBSD" ] || die "OpenCache runs on FreeBSD — this host reports $(uname -s)"
    [ "$(id -u)" -eq 0 ] || die "must run as root (installs packages, rc.d services and builds nginx)"

    case "$(uname -m)" in
        amd64) ;;
        *) warn "pinned third-party binaries (alloy, nginx-exporter) are amd64 — $(uname -m) is untested" ;;
    esac

    osrel="$(freebsd-version -u 2> /dev/null || uname -r)"
    info "host   : FreeBSD $osrel $(uname -m)"
    info "target : $INSTALL_DIR"
    case "$osrel" in
        1[3-9].* | [2-9][0-9].*) ;;
        *) warn "FreeBSD 13+ expected — $osrel is untested" ;;
    esac

    # pkg may be unbootstrapped on a fresh host.
    if ! pkg -N > /dev/null 2>&1; then
        info "bootstrapping pkg"
        run env ASSUME_ALWAYS_YES=YES pkg bootstrap -f
    fi
    ok "preflight passed"
}

# One name from a preference list of candidate packages (node LTS naming moves
# over time). Prints the first that installs; fails if none do.
installFirstOf() {
    for p in "$@"; do
        if pkg info -e "$p" 2> /dev/null; then
            echo "$p"
            return 0
        fi
    done
    for p in "$@"; do
        if run pkg install -y "$p" > /dev/null 2>&1; then
            echo "$p"
            return 0
        fi
    done
    return 1
}

# The packages the installer installs by name, on every install AND --upgrade
# (pkg install also upgrades any of them, and their dependencies, that is out
# of date on the repository branch). Recorded in installer.bom, so the
# inventory can tell them from packages installed by hand.
#
# curl (releases API with headers — fetch(1) cannot send them), jq (manifest
# JSON), git/pcre2/libmaxminddb (nginx build; no cmake since ngx_brotli
# v1.0.0rc compiles the encoder in, pfoundation/opencache#328 — and the cmake
# metaport has no FreeBSD:15:quarterly amd64 package, which failed the whole
# list, pfoundation/opencache#453), gettext-runtime (envsubst for bird.conf),
# bird2, ca_root_nss (TLS trust for fetch/curl/node),
# ipmitool (prefix-monitor's BMC sensor reads, pfoundation/opencache#314) on
# every PoP, VMs included: without /dev/ipmi0 it is simply never run, and
# dmidecode (the inventory's DIMM slots and CPU sockets,
# pfoundation/opencache#322). libmaxminddb also ships mmdblookup, which
# scripts/geoip-update.sh uses to verify a downloaded database.
INSTALL_PACKAGES="curl jq git pcre2 libmaxminddb gettext-runtime bird2 ca_root_nss ipmitool dmidecode"

installPackages() {
    step "Packages"

    # mtr-nox11 (net/mtr@nox11, pfoundation/opencache#331): mtr without X11.
    # The GTK flavour (pkg `mtr`, net/mtr@x11) conflicts with it, and pkg
    # would answer the conflict by removing it or by failing the whole list,
    # so a host that has it keeps it and is told how to swap it. `pkg info -e`
    # matches the exact name (or name-version), never `mtr-nox11`. stdin is
    # /dev/null: an unbootstrapped pkg (--dry-run skips the bootstrap) must
    # neither prompt nor read the script a `fetch | sh` install runs from.
    mtrPkg=mtr-nox11
    if pkg info -e mtr < /dev/null > /dev/null 2>&1; then
        mtrPkg=""
        warn "the GTK build of mtr (pkg mtr) is installed and conflicts with mtr-nox11 — left as it is, mtr-nox11 not installed. Swap it off-peak: pkg delete -y mtr && pkg install -y mtr-nox11, then pkg autoremove -n and, once it lists only the X11/GTK stack, pkg autoremove -y (pfoundation/opencache#331)"
    fi
    # shellcheck disable=SC2086 # a word list on purpose
    run pkg install -y $INSTALL_PACKAGES $mtrPkg > /dev/null
    ok "core packages installed"
}

# ── Node runtime ─────────────────────────────────────────────────────────────
# Called from BOTH main() and doUpgrade(), after installPackages(), whose
# `pkg install` has just refreshed pkg's catalogue. node is deliberately NOT in
# INSTALL_PACKAGES: the package name carries the major (node20, node24), and
# node24 conflicts with node20/node22 over /usr/local/bin/node
# (CONFLICTS_INSTALL), so on such a host that list would fail before the
# fetch-first swap below gets to run.
#
# Two jobs:
# - a major below NODE_TARGET_MAJOR is swapped for node<target>. Before this
#   existed an established PoP kept whatever major it was first installed
#   with, forever — the fleet drifted away from CI with nothing to correct it;
# - node<target> follows its pkg branch: every install and --upgrade brings it
#   to the newest version there, as `pkg install` does for the other packages
#   (pfoundation/opencache#329). Before that, nothing upgraded node24 once a
#   PoP ran it, so the fleet drifted by install date (oix1 sat on 24.18.0
#   while the branch had 24.22.1, two security releases later).
# A major above the target, or a node that no node<target> package owns, is
# left alone.
#
# NODE_TARGET_MAJOR is what CI builds and tests against. NODE_MIN_MAJOR is the
# floor the compiled payload actually needs; between the two we warn but keep
# running, so a fleet mid-rollout is not half-broken.
#
# NODE_PIN_VERSION: empty = follow the branch. A release that sets it (e.g.
# 24.22.1; a port revision such as 24.22.1_1 matches too) keeps a PoP at that
# version instead: held when it is installed, installed while the branch
# offers it, else node is left as it is, with a warning. pkg.FreeBSD.org keeps
# only the current build of each package, so a pin that is gone from the
# branch needs a package mirror (pfoundation/opencache#345). Never `pkg lock`:
# it would also block upgrades of every library node depends on, curl's and
# git's among them.
#
# No restarts here: running processes keep the binary they started from, and
# --upgrade restarts the watcher and prefix-monitor after the drain anyway.
# What the run did goes to the summary and to node-runtime.info (0644,
# `key=value` lines; OC_NODE_RUNTIME_INFO for tests), which health-check.sh
# § Node runtime reads.
NODE_TARGET_MAJOR=24
NODE_MIN_MAJOR=20
NODE_PIN_VERSION=""

# Set by ensureNodeRuntime. What it found: NR_BEFORE (`node --version` without
# the v; empty when node does not run), NR_PACKAGE (the package owning that
# node), NR_INSTALLED / NR_OFFERED (node<target>'s version installed / in
# pkg's catalogue). What it decided (NR_ACTION), what node runs afterwards
# (NR_VERSION) and the outcome (NODE_RESULT, NODE_SUMMARY).
NR_BEFORE=""
NR_VERSION=""
NR_PACKAGE=""
NR_INSTALLED=""
NR_OFFERED=""
NR_ACTION=""
NODE_RESULT=""
NODE_SUMMARY=""

nodeRuntimeInfoPath() { echo "${OC_NODE_RUNTIME_INFO:-/var/db/opencache/node-runtime.info}"; }

nodeMajor() {
    node --version 2> /dev/null | sed -n 's/^v\([0-9][0-9]*\)\..*$/\1/p'
}

# `node --version` without its v (24.18.0), or nothing when node does not run.
nodeVersion() {
    node --version 2> /dev/null | sed -n '1s/^v\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$/\1/p'
}

# Read-only pkg lookups. stdin is /dev/null, so pkg can neither prompt (an
# unbootstrapped pkg under --dry-run) nor read the script a `fetch | sh` run
# reads. Each prints nothing when pkg cannot answer.
# pkgInstalledVersion NAME: NAME's installed version (pkg's database).
pkgInstalledVersion() { pkg query '%v' "$1" < /dev/null 2> /dev/null | sed -n 1p; }
# pkgOfferedVersion NAME: NAME's version in pkg's local catalogue. -U: never
# fetches it (the package step's pkg install has just refreshed it).
pkgOfferedVersion() { pkg rquery -U '%v' "$1" < /dev/null 2> /dev/null | sed -n 1p; }
# The name of the package that owns the node on PATH (pkg which -q prints
# name-version), or nothing.
nodeOwnerPackage() {
    nopPath="$(command -v node 2> /dev/null || :)"
    case "$nopPath" in
        /*) ;;
        *) return 0 ;;
    esac
    nopOwner="$(pkg which -q "$nopPath" < /dev/null 2> /dev/null | sed -n 1p)"
    printf '%s' "${nopOwner%-*}"
}

# nodePinMatches PKGVERSION: PKGVERSION is NODE_PIN_VERSION, or that version
# with a port revision added (24.22.1_1 for 24.22.1). An epoch (,1) is
# ignored. A pin with a revision matches only itself.
nodePinMatches() {
    [ -n "$NODE_PIN_VERSION" ] && [ -n "$1" ] || return 1
    npmVersion="${1%%,*}"
    case "$NODE_PIN_VERSION" in
        *_*) [ "$npmVersion" = "$NODE_PIN_VERSION" ] ;;
        *) [ "${npmVersion%%_*}" = "$NODE_PIN_VERSION" ] ;;
    esac
}

# What node runs, what pkg has, and so what to do (NR_ACTION): install (no
# node runs, node<target> not installed), repair (installed, does not run),
# floor (below NODE_MIN_MAJOR: stop), swap (below the target), not-managed,
# and for node<target> itself held / pin-unavailable (a pin is set), current
# or upgrade. Reads only.
nodeRuntimeDecide() {
    nrPkg="node${NODE_TARGET_MAJOR}"
    NR_BEFORE="$(nodeVersion)"
    NR_VERSION="$NR_BEFORE"
    NR_PACKAGE="$(nodeOwnerPackage)"
    NR_INSTALLED="$(pkgInstalledVersion "$nrPkg")"
    NR_OFFERED="$(pkgOfferedVersion "$nrPkg")"
    if [ -z "$NR_BEFORE" ]; then
        if [ -n "$NR_INSTALLED" ]; then NR_ACTION=repair; else NR_ACTION=install; fi
        return 0
    fi
    nrMajor="${NR_BEFORE%%.*}"
    if [ "$nrMajor" -lt "$NODE_MIN_MAJOR" ]; then
        NR_ACTION=floor
    elif [ "$nrMajor" -lt "$NODE_TARGET_MAJOR" ]; then
        NR_ACTION=swap
    elif [ "$nrMajor" -gt "$NODE_TARGET_MAJOR" ] || [ "$NR_PACKAGE" != "$nrPkg" ] || [ -z "$NR_INSTALLED" ]; then
        NR_ACTION=not-managed
    elif [ -n "$NODE_PIN_VERSION" ]; then
        if nodePinMatches "$NR_OFFERED" && [ "$NR_OFFERED" != "$NR_INSTALLED" ]; then
            NR_ACTION=upgrade
        elif nodePinMatches "$NR_INSTALLED"; then
            NR_ACTION=held
        else
            NR_ACTION=pin-unavailable
        fi
    elif [ -n "$NR_OFFERED" ] && [ "$NR_OFFERED" = "$NR_INSTALLED" ]; then
        NR_ACTION=current
    else
        NR_ACTION=upgrade
    fi
}

# --dry-run: the decision, from pkg's local catalogue (a dry run does not
# refresh it). Changes nothing and writes no state.
nodeRuntimePlan() {
    nrPkg="node${NODE_TARGET_MAJOR}"
    nrFrom="does not run"
    [ -z "$NR_BEFORE" ] || nrFrom="v$NR_BEFORE"
    info "node $nrFrom${NR_PACKAGE:+ ($NR_PACKAGE)}; $nrPkg installed: ${NR_INSTALLED:-no}; pkg's local catalogue offers: ${NR_OFFERED:-nothing}${NODE_PIN_VERSION:+; NODE_PIN_VERSION $NODE_PIN_VERSION}"
    case "$NR_ACTION" in
        install) nrPlan="pkg install -y $nrPkg (no node runtime yet; falls back to node22, node20, node)" ;;
        repair) nrPlan="pkg install -fy $nrPkg ($nrPkg $NR_INSTALLED is installed but 'node --version' fails)" ;;
        floor) nrPlan="stop: node v$NR_BEFORE is below the v$NODE_MIN_MAJOR floor the app payload needs" ;;
        swap) nrPlan="swap ${NR_PACKAGE:-node v$NR_BEFORE} for $nrPkg (pkg fetch first, then pkg delete + pkg install)" ;;
        not-managed) nrPlan="leave node v$NR_BEFORE (${NR_PACKAGE:-owned by no package}) alone: the installer manages $nrPkg only" ;;
        held) nrPlan="keep $nrPkg $NR_INSTALLED: held at NODE_PIN_VERSION $NODE_PIN_VERSION" ;;
        pin-unavailable) nrPlan="leave $nrPkg $NR_INSTALLED as it is: pkg's catalogue does not offer NODE_PIN_VERSION $NODE_PIN_VERSION" ;;
        current) nrPlan="nothing: $nrPkg $NR_INSTALLED is the newest in pkg's catalogue" ;;
        *) nrPlan="pkg install -y $nrPkg: $NR_INSTALLED -> ${NR_OFFERED:-the newest on the pkg branch}" ;;
    esac
    echo "    ${C_YELLOW}dry-run${C_RESET} $nrPlan"
    NODE_SUMMARY="$nrFrom — dry-run: $nrPlan"
}

# nodeRunsOrDie WHAT PACKAGE: stop the run unless node runs now. Nothing has
# restarted yet, and the services already running keep the binary they
# started from.
nodeRunsOrDie() {
    NR_VERSION="$(nodeVersion)"
    [ -z "$NR_VERSION" ] || return 0
    die "$1, but 'node --version' fails. Services already running keep the binary
    they started from — do NOT restart opencache_watcher or opencache_prefix_monitor
    until node runs again ('pkg check -d $2' lists missing libraries):
        pkg install -fy $2 && $(rerunCommand)"
}

# nodePinUnavailable INSTALLED: the pin is not what runs.
nodePinUnavailable() {
    warn "NODE_PIN_VERSION is $NODE_PIN_VERSION, but node${NODE_TARGET_MAJOR} ${1:-?} is installed and pkg's catalogue offers ${NR_OFFERED:-no node${NODE_TARGET_MAJOR}} — the pin is not applied. pkg.FreeBSD.org keeps only the current build of a package, so a pin installs only while its branch still offers it (a package mirror: pfoundation/opencache#345)"
    NODE_RESULT=pin-unavailable
}

# node<target> to the newest version on its branch, in place: same package,
# no conflict, so no delete. pkg renames the new files over the old ones; a
# running node keeps its binary until it restarts (the every-minute access-log
# cleanup starts a fresh one each run).
nodeUpgradeInMajor() {
    nrPkg="node${NODE_TARGET_MAJOR}"
    info "upgrading $nrPkg $NR_INSTALLED -> ${NR_OFFERED:-the newest on the pkg branch}"
    nrPkgOk=1
    run pkg install -y "$nrPkg" > /dev/null 2>&1 || nrPkgOk=0
    # Whatever pkg did, node must run before anything restarts.
    if [ "$nrPkgOk" -eq 1 ]; then
        nodeRunsOrDie "$nrPkg was upgraded" "$nrPkg"
    else
        nodeRunsOrDie "pkg install -y $nrPkg failed" "$nrPkg"
    fi
    nrAfter="$(pkgInstalledVersion "$nrPkg")"
    if [ "$nrPkgOk" -eq 0 ]; then
        warn "pkg install -y $nrPkg FAILED — node stays at v$NR_VERSION ($nrPkg ${nrAfter:-$NR_INSTALLED}), which still runs the payload. The next install or --upgrade tries again; by hand: pkg install -y $nrPkg"
        NODE_RESULT=upgrade-failed
    elif [ "$nrAfter" != "$NR_INSTALLED" ]; then
        ok "node upgraded: v$NR_BEFORE -> v$NR_VERSION ($nrPkg $NR_INSTALLED -> ${nrAfter:-?})"
        NODE_RESULT=upgraded
    else
        ok "node v$NR_VERSION ($nrPkg $NR_INSTALLED, the newest on the pkg branch)"
        NODE_RESULT=current
    fi
}

# A major below the target (NR_BEFORE) -> node<target>.
nodeSwapMajor() {
    major="${NR_BEFORE%%.*}"
    info "node v$major is below the v$NODE_TARGET_MAJOR target — upgrading"

    # FreeBSD's node majors CONFLICT over /usr/local/bin/node, so this is a
    # delete-then-install, not an in-place upgrade. Fetch FIRST: that is the
    # difference between a clean swap and a host left with no runtime at all
    # if the repo is unreachable or node24 is absent for this FreeBSD major.
    if ! pkg fetch -y "node${NODE_TARGET_MAJOR}" > /dev/null 2>&1; then
        warn "node${NODE_TARGET_MAJOR} is not available from pkg — staying on v$major"
        warn "  (v$major still runs the payload; CI targets v$NODE_TARGET_MAJOR, so this host is drifted)"
        NODE_RESULT=upgrade-failed
        return 0
    fi

    # Ask pkg which package owns the current binary rather than guessing the
    # name — it may be node22, node20, or plain `node`.
    nodeOwner="$(pkg which -q "$(command -v node)" 2> /dev/null || true)"

    if [ -n "$nodeOwner" ]; then
        info "removing $nodeOwner"
        # Running processes keep executing from the unlinked inode, so the
        # watcher and prefix-monitor survive this window; doUpgrade's existing
        # restarts are what actually move them onto the new runtime.
        run pkg delete -y "$nodeOwner" > /dev/null 2>&1 \
            || warn "could not cleanly remove $nodeOwner — continuing"
    fi

    if ! run pkg install -y "node${NODE_TARGET_MAJOR}" > /dev/null 2>&1; then
        die "node${NODE_TARGET_MAJOR} install FAILED after removing ${nodeOwner:-the previous runtime}.
    This host currently has NO node runtime. Services already running survive on
    the unlinked binary — do NOT restart opencache_watcher or
    opencache_prefix_monitor until this is fixed:
        pkg install -y node${NODE_TARGET_MAJOR} && $(rerunCommand)"
    fi

    newMajor="$(nodeMajor)"
    if [ -z "$newMajor" ] || [ "$newMajor" -lt "$NODE_TARGET_MAJOR" ]; then
        die "node${NODE_TARGET_MAJOR} installed but 'node --version' reports '${newMajor:-nothing}'. Resolve before restarting services."
    fi
    NR_VERSION="$(nodeVersion)"
    ok "node upgraded: v$NR_BEFORE -> v$NR_VERSION (${nodeOwner:-node} -> node${NODE_TARGET_MAJOR})"
    NODE_RESULT=swapped
}

nodeRuntimeApply() {
    nrPkg="node${NODE_TARGET_MAJOR}"
    case "$NR_ACTION" in
        install)
            nrNew="$(installFirstOf node24 node22 node20 node)" \
                || die "could not install a node runtime (tried node24/node22/node20/node)"
            nodeRunsOrDie "$nrNew is installed" "$nrNew"
            ok "node installed ($nrNew): v$NR_VERSION"
            NODE_RESULT=installed
            ;;
        repair)
            # Today's failure mode was `node installed (node24): ?` and a run
            # that went on to start services that cannot run.
            info "$nrPkg $NR_INSTALLED is installed but 'node --version' fails — reinstalling it"
            run pkg install -fy "$nrPkg" > /dev/null 2>&1 \
                || warn "pkg install -fy $nrPkg failed"
            nodeRunsOrDie "$nrPkg was reinstalled" "$nrPkg"
            ok "node repaired ($nrPkg reinstalled): v$NR_VERSION"
            NODE_RESULT=repaired
            ;;
        floor)
            die "node v${NR_BEFORE%%.*} is below the v$NODE_MIN_MAJOR floor the app payload needs. Install node$NODE_TARGET_MAJOR and re-run."
            ;;
        swap)
            nodeSwapMajor
            ;;
        not-managed)
            if [ "${NR_BEFORE%%.*}" -gt "$NODE_TARGET_MAJOR" ]; then
                ok "node v$NR_BEFORE${NR_PACKAGE:+ ($NR_PACKAGE)} — above the v$NODE_TARGET_MAJOR target, left alone"
            else
                ok "node v$NR_BEFORE (${NR_PACKAGE:-owned by no package}) — not $nrPkg, left alone"
            fi
            NODE_RESULT=not-managed
            ;;
        held)
            ok "node v$NR_BEFORE ($nrPkg $NR_INSTALLED) — held at NODE_PIN_VERSION $NODE_PIN_VERSION${NR_OFFERED:+ (the pkg catalogue offers $NR_OFFERED)}"
            NODE_RESULT=held
            ;;
        pin-unavailable)
            nodePinUnavailable "$NR_INSTALLED"
            ;;
        current)
            ok "node v$NR_BEFORE ($nrPkg $NR_INSTALLED, the newest on the pkg branch)"
            NODE_RESULT=current
            ;;
        *)
            nodeUpgradeInMajor
            ;;
    esac

    # An install, swap or repair takes what the branch has: say so when that
    # is not the pin.
    if [ -n "$NODE_PIN_VERSION" ]; then
        case "$NODE_RESULT" in
            installed | swapped | repaired | upgraded)
                nrNow="$(pkgInstalledVersion "$nrPkg")"
                nodePinMatches "$nrNow" || nodePinUnavailable "$nrNow"
                ;;
        esac
    fi
}

renderNodeRuntimeInfo() {
    printf '%s\n' \
        "target_major=$NODE_TARGET_MAJOR" \
        "pin=$NODE_PIN_VERSION" \
        "package=$NR_PACKAGE" \
        "before=$NR_BEFORE" \
        "version=$NR_VERSION" \
        "offered=$NR_OFFERED" \
        "result=$NODE_RESULT" \
        "at=$(date +%s)"
}

# The summary line and node-runtime.info. Never fatal.
nodeRuntimeRecord() {
    NR_PACKAGE="$(nodeOwnerPackage)"
    nrShow="v$NR_VERSION"
    if [ -z "$NR_BEFORE" ]; then
        nrShow="none -> v$NR_VERSION"
    elif [ "$NR_BEFORE" != "$NR_VERSION" ]; then
        nrShow="v$NR_BEFORE -> v$NR_VERSION"
    fi
    NODE_SUMMARY="$nrShow (${NR_PACKAGE:-owned by no package}, $NODE_RESULT${NODE_PIN_VERSION:+, NODE_PIN_VERSION $NODE_PIN_VERSION})"
    case "$NODE_RESULT" in
        upgrade-failed | pin-unavailable) NODE_SUMMARY="$NODE_SUMMARY — see the warning above" ;;
    esac
    nrInfo="$(nodeRuntimeInfoPath)"
    { mkdir -p "$(dirname "$nrInfo")" && renderNodeRuntimeInfo | writeAtomic "$nrInfo" 644; } \
        || warn "could not write $nrInfo — health-check.sh cannot show what this run did with node"
}

ensureNodeRuntime() {
    step "Node runtime"
    nodeRuntimeDecide
    if [ "$DRY_RUN" -eq 1 ]; then
        nodeRuntimePlan
        return 0
    fi
    nodeRuntimeApply
    nodeRuntimeRecord
}

# ── Version resolution (anonymous GitHub releases API — no credentials) ──────
# Releases that actually CARRY a bundle tarball. A release without the asset
# (e.g. an accidental tag) must not win version resolution — fetchBundle would
# then 404.
releaseAssetTags() {
    netBounded "$RELEASES_API_TIMEOUT" \
        curl -fsSL --connect-timeout "$NET_CONNECT_TIMEOUT" --retry 2 --retry-delay "$NET_RETRY_DELAY" \
            -m "$RELEASES_API_TIMEOUT" "https://api.github.com/repos/${INSTALLER_RELEASES_REPO}/releases?per_page=100" 2> /dev/null \
        | jq -r '.[] | select([.assets[]?.name] | any(test("^opencache-v[0-9].*\\.tar\\.gz$"))) | .tag_name'
}

resolveLatestVersion() {
    releaseAssetTags | grep -E '^v[0-9]' | sort -V | tail -1
}

resolveVersion() {
    step "Version"
    if [ -n "$BUNDLE_TARBALL" ] && [ -z "$VERSION" ]; then
        VERSION="local"
        info "local tarball install — version read from the bundle itself"
        return 0
    fi
    if [ -n "$VERSION" ]; then
        info "pinned by --version"
    else
        info "resolving newest published release from ${INSTALLER_RELEASES_REPO}"
        VERSION="$(resolveLatestVersion || true)"
        [ -n "$VERSION" ] || die "could not resolve a published vX.Y[.Z] release: api.github.com did not answer within ${RELEASES_API_TIMEOUT} s, or no release of ${INSTALLER_RELEASES_REPO} carries a bundle — pass --version explicitly, or install offline with --bundle-tarball (docs/install.md § Air-gapped installs)"
    fi
    ok "version: ${C_BOLD}${VERSION}${C_RESET}"
}

# ── Bundle fetch ─────────────────────────────────────────────────────────────
# The offline install of the release asset at URL $1, on stderr, for a host
# that cannot download it: fetch it and its .sha256 elsewhere, copy both here
# and run with --bundle-tarball. A piped run needs the installer copied too —
# raw.githubusercontent.com is on the same CDN as the release assets.
bundleOfflineHint() {
    {
        echo "    Offline alternative — on a host that reaches GitHub, download"
        echo "        $1"
        echo "        $1.sha256"
        echo "    copy both into one directory on this host (e.g. /tmp) and run"
        if [ -n "$SELF_PATH" ]; then
            echo "        $(rerunCommand) --bundle-tarball /tmp/${1##*/}"
        else
            echo "        sh /tmp/install-freebsd.sh$RUN_ARGS --bundle-tarball /tmp/${1##*/}"
            echo "    with the installer copied there too ($INSTALLER_URL,"
            echo "    or ./packaging/install-freebsd.sh from the tarball)."
        fi
        echo "    The installer checks the tarball against the .sha256 next to it."
    } >&2
}

# sha256FileHash FILE NAME — the sha256 the checksum FILE records for NAME,
# lowercase: from a `<hash>  <name>` line (sha256sum, `sha256 -r`; `*<name>`
# in binary mode) or a `SHA256 (<name>) = <hash>` line (FreeBSD sha256). The
# line naming NAME wins; without one, the first line with a hash — a copy may
# have been renamed, and the name in the file is the one the hash was taken
# of. Nothing when FILE records no hash.
sha256FileHash() {
    awk -v name="$2" '
        function hex(h) { h = tolower(h); return (length(h) == 64 && h !~ /[^0-9a-f]/) ? h : "" }
        {
            h = hex($1); f = $2
            if (h == "" && NF == 4 && $3 == "=") { h = hex($4); gsub(/^[(]|[)]$/, "", f) }
            if (h == "") next
            sub(/^[*]/, "", f); sub(/.*\//, "", f)
            if (f == name) { print h; found = 1; exit }
            if (first == "") first = h
        }
        END { if (!found && first != "") print first }' "$1" 2> /dev/null
}

# verifyBundleSha256 TARBALL SUMS WHAT NAME — checks TARBALL against the
# sha256 the file SUMS records for NAME (WHAT names SUMS in messages) and dies
# on a mismatch, before anything is extracted. Returns 1 when SUMS records no
# sha256.
verifyBundleSha256() {
    vbsWant="$(sha256FileHash "$2" "$4")"
    [ -n "$vbsWant" ] || return 1
    vbsHave="$(fileHash "$1" | tr 'ABCDEF' 'abcdef')"
    [ "$vbsHave" = "$vbsWant" ] \
        || die "the bundle has sha256 ${vbsHave:-unknown}, but $3 says $vbsWant: the download is corrupt, it is another tarball, or the release was re-published while it downloaded — re-run, or fetch both files again. Nothing was extracted, drained or restarted"
    ok "sha256 $vbsHave matches $3"
    BUNDLE_CHECK="sha256 $vbsHave verified against $3"
}

# The bundle is installed unverified, for the reason $1 — a warning, and the
# summary says so. The .sha256 comes from the same release over the same
# channel: it catches a corrupt download, not a forged one, so a missing one
# does not stop the run.
bundleNotVerified() {
    warn "the bundle's sha256 is NOT verified: $1"
    BUNDLE_CHECK="sha256 NOT verified ($1)"
}

# The tarball attached to the PUBLIC installer repo's release for this version
# — the exact tree makeBundle.sh staged. A release without it (HTTP 404)
# returns 1; any other failed download dies with the host it failed on and
# the offline alternative — before the drain, so nothing was drained or
# restarted.
fetchBundleFromRelease() {
    relName="opencache-${VERSION}.tar.gz"
    relUrl="https://github.com/${INSTALLER_RELEASES_REPO}/releases/download/${VERSION}/${relName}"
    info "trying release asset: $relUrl"
    if ! netDownload "$STAGE_DIR/bundle.tar.gz" "$relUrl" curl fetch; then
        # Only curl reports the HTTP status: on the fetch fallback (no curl
        # installed) a missing asset gets the offline steps too.
        if [ "$NET_HTTP_STATUS" = 404 ]; then
            warn "no release asset $relName on ${INSTALLER_RELEASES_REPO} ($(netFailureText))"
            return 1
        fi
        warn "could not download $relName — $(netFailureText)"
        bundleOfflineHint "$relUrl"
        die "could not download the bundle for ${VERSION} from ${NET_HOST:-GitHub}; nothing was drained or restarted — install it offline as shown above"
    fi
    # Its .sha256, tightly bounded: a checksum that does not come stops
    # nothing (bundleNotVerified), a wrong one stops the run.
    if netDownloadWithin "$SHA256_TIMEOUT" "$STAGE_DIR/bundle.tar.gz.sha256" "$relUrl.sha256" curl fetch; then
        verifyBundleSha256 "$STAGE_DIR/bundle.tar.gz" "$STAGE_DIR/bundle.tar.gz.sha256" "the release's $relName.sha256" "$relName" \
            || bundleNotVerified "the release's $relName.sha256 records no sha256"
    elif [ "$NET_HTTP_STATUS" = 404 ]; then
        bundleNotVerified "the release publishes no $relName.sha256"
    else
        bundleNotVerified "could not download $relName.sha256 — $(netFailureText)"
    fi
    mkdir -p "$STAGE_DIR/tree"
    tar -xpf "$STAGE_DIR/bundle.tar.gz" -C "$STAGE_DIR/tree" || {
        warn "could not extract the release asset"
        return 1
    }
    rm -f "$STAGE_DIR/bundle.tar.gz"
    BUNDLE_TREE="$STAGE_DIR/tree"
}

# installBundleTree SRC DST — puts every entry of the extracted bundle SRC at
# the same path under DST without rewriting any file in place
# (pfoundation/opencache#232). `cp -Rp` used to truncate and rewrite each file
# — same inode — so a script running or being sourced during the copy (the
# every-minute access-log cleanup cron, geoip-update.sh, the anycast.sh and
# env-defaults.sh helpers, this installer) read on from its old offset into
# the new content. Now each file and symlink is RENAMED over the old one:
# rename(2) swaps the directory entry in one step, so a reader that has the
# old file open keeps its old inode to the end, and a new reader only ever
# sees a complete file. SRC must be on DST's filesystem (fetchBundle stages it
# inside the install directory). mv keeps the mode, owner and mtime tar gave
# the file — what cp -p preserved.
#
# A directory DST lacks is renamed in whole, one it has is merged into and
# keeps its own owner, mode and mtime (cp -Rp reset them to the archive's).
# One mv per directory moves all its files, which keeps an upgrade fast (the
# bundle has ~2000 files in ~200 directories). Nothing DST holds that SRC
# lacks is touched — node-local state, and files a later release dropped,
# stay, as they did with cp -Rp. A directory where the bundle has a file or
# symlink, or a file where it has a directory, stops the run.
installBundleTree() {
    ibtSrc="$1"; ibtDst="$2"
    # The directory list is one name per line.
    ibtNl="$(printf '*\n*')"
    if [ -n "$(find "$ibtSrc" -type d -name "$ibtNl" -print 2> /dev/null | head -1)" ]; then
        err "the bundle holds a directory name with a newline — refusing to install it"
        return 1
    fi
    # Listed before anything moves: a directory moved in whole takes its
    # subdirectories along, and they are skipped below.
    ibtDirs="$(find "$ibtSrc" -type d)" || return 1
    ibtMoved=""
    while IFS= read -r ibtDir; do
        if [ -n "$ibtMoved" ]; then
            case "$ibtDir" in "$ibtMoved"/*) continue ;; esac
        fi
        ibtTarget="$ibtDst${ibtDir#"$ibtSrc"}"
        if [ "$ibtDir" != "$ibtSrc" ] && [ ! -e "$ibtTarget" ] && [ ! -L "$ibtTarget" ]; then
            mv -- "$ibtDir" "$ibtTarget" || return 1
            ibtMoved="$ibtDir"
            continue
        fi
        if [ ! -d "$ibtTarget" ]; then
            err "$ibtTarget is not a directory, but the bundle has one there — move it away and re-run"
            return 1
        fi
        set --
        for ibtEntry in "$ibtDir"/* "$ibtDir"/.[!.]* "$ibtDir"/..?*; do
            [ -e "$ibtEntry" ] || [ -L "$ibtEntry" ] || continue
            [ -d "$ibtEntry" ] && [ ! -L "$ibtEntry" ] && continue
            if [ -d "$ibtTarget/${ibtEntry##*/}" ] && [ ! -L "$ibtTarget/${ibtEntry##*/}" ]; then
                err "$ibtTarget/${ibtEntry##*/} is a directory, but the bundle has a file there — move it away and re-run"
                return 1
            fi
            set -- "$@" "$ibtEntry"
            # Well below ARG_MAX, whatever the directory holds.
            if [ $# -ge 256 ]; then
                mv -f -- "$@" "$ibtTarget/" || return 1
                set --
            fi
        done
        if [ $# -gt 0 ]; then
            mv -f -- "$@" "$ibtTarget/" || return 1
        fi
    done << EOF
$ibtDirs
EOF
    ibtDirs=""
    return 0
}

# A stage an interrupted run left behind (the EXIT trap does not run on
# SIGKILL or a power cut).
removeStaleStages() {
    for rssDir in "$INSTALL_DIR/$STAGE_PREFIX".*; do
        if [ -d "$rssDir" ] && [ ! -L "$rssDir" ]; then
            rm -rf -- "$rssDir"
            info "removed $rssDir (left by an interrupted run)"
        fi
    done
    return 0
}

fetchBundle() {
    step "Runtime bundle"

    # What every message prints of it: a URL's user:password@ never is.
    bundleShown="$(redactUserinfo "$BUNDLE_TARBALL")"
    if [ "$DRY_RUN" -eq 1 ]; then
        if [ -n "$BUNDLE_TARBALL" ]; then
            echo "    ${C_YELLOW}dry-run${C_RESET} extract $bundleShown -> $INSTALL_DIR"
        else
            echo "    ${C_YELLOW}dry-run${C_RESET} fetch opencache-${VERSION}.tar.gz from ${INSTALLER_RELEASES_REPO} releases -> $INSTALL_DIR"
        fi
        return 0
    fi

    # Staged INSIDE the install directory: on the filesystem of the files it
    # replaces, so installBundleTree can rename each one into place. umask
    # 022: a new install directory (and a missing /opt) is 0755 whatever the
    # caller's umask — under 002 a group member could replace the scripts
    # root runs. An existing one keeps its mode. (main sets 022 for the whole
    # run; this keeps fetchBundle right on its own.)
    (umask 022; mkdir -p "$INSTALL_DIR")
    removeStaleStages
    STAGE_DIR="$(mktemp -d "$INSTALL_DIR/$STAGE_PREFIX.XXXXXX")"
    if [ -n "$BUNDLE_TARBALL" ]; then
        info "source: $bundleShown"
        case "$BUNDLE_TARBALL" in
            http://* | https://*)
                netDownload "$STAGE_DIR/bundle.tar.gz" "$BUNDLE_TARBALL" curl fetch \
                    || die "could not download $bundleShown — $(netFailureText)"
                localTar="$STAGE_DIR/bundle.tar.gz"
                BUNDLE_CHECK="sha256 not checked (a --bundle-tarball URL)"
                ;;
            *)
                [ -f "$BUNDLE_TARBALL" ] || die "tarball not found: $bundleShown"
                localTar="$BUNDLE_TARBALL"
                # The offline path: the release's .sha256 copied next to it.
                if [ -f "$BUNDLE_TARBALL.sha256" ]; then
                    verifyBundleSha256 "$localTar" "$BUNDLE_TARBALL.sha256" "$bundleShown.sha256" "${BUNDLE_TARBALL##*/}" \
                        || bundleNotVerified "$bundleShown.sha256 records no sha256"
                else
                    info "no $bundleShown.sha256 next to it — sha256 not checked"
                    BUNDLE_CHECK="sha256 not checked (no $bundleShown.sha256 next to it)"
                fi
                ;;
        esac
        mkdir -p "$STAGE_DIR/tree"
        # -p: the archive's modes, never the umask (root's default anyway).
        tar -xpf "$localTar" -C "$STAGE_DIR/tree" || die "could not extract $bundleShown"
        BUNDLE_TREE="$STAGE_DIR/tree"
    else
        fetchBundleFromRelease \
            || die "no bundle for ${VERSION} on ${INSTALLER_RELEASES_REPO} — pass --version or --bundle-tarball"
    fi

    # The native payload is what this PoP RUNS — a bundle without it (built
    # before FreeBSD support, or a local makeBundle.sh run without --native)
    # cannot work here.
    if [ ! -d "$BUNDLE_TREE/native/config-generator/dist" ] \
        || [ ! -d "$BUNDLE_TREE/native/prefix-monitor/dist" ]; then
        die "bundle carries no native app payload (native/…) — it predates FreeBSD support; use a newer --version"
    fi
    [ -d "$BUNDLE_TREE/freebsd/rc.d" ] \
        || die "bundle carries no freebsd/ tree — it predates FreeBSD support; use a newer --version"

    # A bundle carrying node-local state would overwrite operator credentials
    # or cache on upgrade. Refuse rather than proceed.
    leaked=""
    # -L too: a dangling symlink would replace the path as well.
    for p in $PROTECTED_PATHS; do
        if [ -e "$BUNDLE_TREE/$p" ] || [ -L "$BUNDLE_TREE/$p" ]; then
            leaked="$leaked $p"
        fi
    done
    [ -z "$leaked" ] || die "bundle contains protected node-local path(s):$leaked — refusing to extract"

    n="$(find "$BUNDLE_TREE" -type f | wc -l | tr -d ' ')"
    installBundleTree "$BUNDLE_TREE" "$INSTALL_DIR" \
        || die "could not install the bundle into $INSTALL_DIR (the files already moved are the new release's; re-run to finish)"
    rm -rf "$STAGE_DIR"; STAGE_DIR=""

    ok "extracted $n files to $INSTALL_DIR (version $(cat "$INSTALL_DIR/VERSION" 2> /dev/null || echo '?'))"
}

# ── nginx (source build + layout) ────────────────────────────────────────────
ensureNginxUser() {
    if ! pw groupshow nginx > /dev/null 2>&1; then
        run pw groupadd nginx
    fi
    if ! pw usershow nginx > /dev/null 2>&1; then
        run pw useradd nginx -g nginx -d /nonexistent -s /usr/sbin/nologin -c "OpenCache nginx worker"
    fi
}

# Replace <link> with a symlink to <target>, tolerating: already correct,
# missing, or an empty real directory. A NON-empty real directory is left
# alone with a warning — never silently discard operator data.
ensureSymlink() {
    link="$1"; target="$2"
    if [ -L "$link" ]; then
        [ "$(readlink "$link")" = "$target" ] && return 0
        run rm -f "$link"
    elif [ -d "$link" ]; then
        if rmdir "$link" 2> /dev/null; then
            :
        else
            warn "$link is a non-empty directory — expected a symlink to $target; leaving it (resolve manually)"
            return 0
        fi
    elif [ -e "$link" ]; then
        run rm -f "$link"
    fi
    run ln -s "$target" "$link"
    info "$link -> $target"
}

# The node-local directories the config watcher writes into. A missing one is
# created with its mode from the start (mkdir -m), whatever the umask; an
# existing one keeps its own. certs/ (TLS keys, ssl_session_ticket.key) and
# nginx/generated/ (the live config set, which carries every site's
# secureToken.secret) are read by root only — nginx's master loads both at
# config time, its workers never open them — so 0700. env/ is 0755: its one
# secret file, .env.defaults, the watcher creates 0600.
ensureNodeLocalDirs() {
    run mkdir -p -m 0755 "$INSTALL_DIR/env"
    run mkdir -p -m 0700 "$INSTALL_DIR/certs" "$INSTALL_DIR/nginx/generated"
}

# env/ and certs/ as an older install may have left them: an installer run
# under umask 002 made env/ group-writable, and root's launchers source its
# env/.env.* files. On every install and upgrade run group and other WRITE is
# taken off each directory, and off every file and directory in it (chmod
# go-w; symlinks are not followed, read bits stay), with one notice per
# directory naming its old mode. nginx/generated/ is the watcher's to keep
# (pfoundation/opencache#244).
repairNodeLocalModes() {
    for rnmDir in "$INSTALL_DIR/env" "$INSTALL_DIR/certs"; do
        [ -d "$rnmDir" ] || continue
        rnmState="$(dirIdsMode "$rnmDir")"
        rnmWas="$(printf '%s\n' "$rnmState" | awk 'NF == 5 { printf "%04d", $3 }')"
        # The directory itself (-H: also when it is a symlink), then what is
        # in it, never through a symlink.
        rnmList="$(find -H "$rnmDir" \( -type f -o -type d \) \( -perm -0020 -o -perm -0002 \) -print 2> /dev/null)" || rnmList=""
        [ -n "$rnmList" ] || continue
        rnmSelf=0; rnmEntries=0
        while IFS= read -r rnmPath; do
            if [ "$rnmPath" = "$rnmDir" ]; then rnmSelf=1; else rnmEntries=$((rnmEntries + 1)); fi
        done << EOF
$rnmList
EOF
        rnmWhat=""
        [ "$rnmSelf" -eq 0 ] || rnmWhat="the directory (was ${rnmWas:-?})"
        [ "$rnmEntries" -eq 0 ] || rnmWhat="${rnmWhat:+$rnmWhat and }$rnmEntries entr$([ "$rnmEntries" -eq 1 ] && echo y || echo ies) in it"
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "    ${C_YELLOW}dry-run${C_RESET} chmod go-w $rnmDir: $rnmWhat" >&2
            continue
        fi
        rnmFailed=0
        while IFS= read -r rnmPath; do
            [ -e "$rnmPath" ] || continue
            chmod go-w "$rnmPath" 2> /dev/null || rnmFailed=1
        done << EOF
$rnmList
EOF
        if [ "$rnmFailed" -eq 0 ]; then
            warn "$rnmDir: group/other write taken off $rnmWhat — root sources and reads files from it, so only root may write there"
        else
            warn "could not take group/other write off everything in $rnmDir ($rnmWhat) — run: chmod -R go-w $rnmDir"
        fi
    done
    rnmList=""
    return 0
}

installNginx() {
    step "nginx (source build)"

    ensureNginxUser

    markerBefore="$(cat /var/db/opencache/nginx-build.info 2> /dev/null || true)"
    if [ "$SKIP_NGINX_BUILD" -eq 1 ] && [ ! -x "$NGINX_BIN" ]; then
        die "nginx not installed and --skip-nginx-build was given"
    fi
    run sh "$INSTALL_DIR/scripts/build-nginx-freebsd.sh"
    markerAfter="$(cat /var/db/opencache/nginx-build.info 2> /dev/null || true)"
    if [ "$DRY_RUN" -eq 0 ] && [ "$markerBefore" != "$markerAfter" ]; then
        NGINX_REBUILT=1
    fi

    # Fleet nginx.conf is bundle-owned: always current. (build-nginx leaves
    # the stock one only for bare-build testing.)
    run cp -p "$INSTALL_DIR/nginx/nginx.conf" /etc/nginx/nginx.conf

    # The generated-config, certificate and GeoIP paths inside nginx.conf and
    # every generated file are the CONTAINER paths — symlinking them onto the
    # native locations is what lets both platforms share one generator with
    # zero divergence in emitted config.
    ensureNodeLocalDirs
    repairNodeLocalModes
    ensureSymlink /etc/nginx/conf.d  "$INSTALL_DIR/nginx/generated"
    ensureSymlink /etc/nginx/certs   "$INSTALL_DIR/certs"
    run mkdir -p /usr/local/share/GeoIP
    ensureSymlink /usr/share/GeoIP   /usr/local/share/GeoIP

    # Same rationale, different mechanism: generated configs reference the
    # LINUX CA bundle path (ssl_trusted_certificate / proxy_ssl_trusted_
    # certificate → /etc/ssl/certs/ca-certificates.crt), which does not exist
    # on FreeBSD — without this, staged `nginx -t` fails on every cycle and NO
    # config ever goes live. A COPY rather than a symlink, deliberately:
    # certctl(8) rehash (triggered by ca_root_nss pkg upgrades) purges
    # symlinks in /etc/ssl/certs, and a purge would put the node right back
    # into the everything-fails state. Refreshed on every install/upgrade run.
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} install CA bundle at /etc/ssl/certs/ca-certificates.crt"
    elif [ -f /usr/local/share/certs/ca-root-nss.crt ]; then
        mkdir -p /etc/ssl/certs
        install -m 0644 /usr/local/share/certs/ca-root-nss.crt /etc/ssl/certs/ca-certificates.crt
        info "CA bundle installed at /etc/ssl/certs/ca-certificates.crt (from ca_root_nss)"
    elif [ -f /etc/ssl/cert.pem ]; then
        mkdir -p /etc/ssl/certs
        install -m 0644 /etc/ssl/cert.pem /etc/ssl/certs/ca-certificates.crt
        info "CA bundle installed at /etc/ssl/certs/ca-certificates.crt (from base cert.pem)"
    else
        warn "no CA bundle found (ca_root_nss missing?) — nginx -t will fail on ssl_trusted_certificate"
    fi

    repairRootOwnedDirs
    run mkdir -p /var/log/nginx /var/run/nginx
    if [ "$DRY_RUN" -eq 0 ]; then
        mkdir -p /var/cache/nginx
        chown nginx:nginx /var/cache/nginx /var/log/nginx /var/run/nginx 2> /dev/null || true
    fi
    ensureNginxLogDirs

    ok "nginx ready: $($NGINX_BIN -v 2>&1 || echo 'not built (dry-run)')"
}

# The per-property access logs (/var/log/nginx/access/<rid>.<HOUR>.log) and
# nginx's default document root. A log path with variables is opened per
# request, by the worker, and nginx DROPS the line — silently — when the
# request's root directory is missing; the default root is /etc/nginx/html
# (prefix /etc/nginx), which only `make install` creates. rc.d/opencache_nginx
# re-checks both on every start. OC_ACCESS_LOG_DIR / OC_NGINX_HTML_DIR
# override the paths (tests).
accessLogDirPath() { echo "${OC_ACCESS_LOG_DIR:-/var/log/nginx/access}"; }
nginxHtmlDirPath() { echo "${OC_NGINX_HTML_DIR:-/etc/nginx/html}"; }

ensureNginxLogDirs() {
    enlAccess="$(accessLogDirPath)"
    enlHtml="$(nginxHtmlDirPath)"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} install -d -o nginx -g nginx -m 0755 $enlAccess" >&2
        [ -d "$enlHtml" ] || echo "    ${C_YELLOW}dry-run${C_RESET} mkdir -p $enlHtml" >&2
        return 0
    fi
    if mkdir -p "$enlAccess" && chmod 0755 "$enlAccess"; then
        chown nginx:nginx "$enlAccess" 2> /dev/null \
            || warn "could not chown $enlAccess to nginx:nginx — nginx cannot write the per-property access logs"
        info "access logs: $enlAccess"
    else
        warn "could not create $enlAccess — nginx cannot write the per-property access logs"
    fi
    if [ ! -d "$enlHtml" ]; then
        if mkdir -p "$enlHtml"; then
            info "created $enlHtml (nginx drops access-log lines without it)"
        else
            warn "could not create $enlHtml — nginx DROPS the access-log line of every request without its own root until it exists"
        fi
    fi
}

# ── Root-owned system directories ────────────────────────────────────────────
# /var/log and /var/run must stay root:wheel and writable by root only (FreeBSD
# ships them root:wheel 0755). The config watcher's staged validation used to
# chown the PARENT of every directory a generated config references to the
# nginx worker (pfoundation/opencache#203), which handed it /var/run (parent of
# the tier-hop socket dir /var/run/nginx) and /var/log (parent of
# /var/log/nginx): a compromised worker could then replace or delete system
# logs and pid files. Repaired on every install and upgrade, back to
# root:wheel 0755 — only when wrong, so a root:wheel directory that is not
# group/other-writable keeps its mode. scripts/health-check.sh applies the same
# rule (test-guarded). Cache disk mount points are deliberately NOT listed:
# scanCacheDisks hands /mnt/nvme-<i> and /mnt/hdd-<i> to nginx on purpose.
# OC_ROOT_OWNED_DIRS overrides the list, OC_ROOT_OWNED_UID / OC_ROOT_OWNED_GID
# the uid / gid 0 that rootOnlyDir expects (tests).
#
# The directories are not all: FreeBSD gives a new file the group of its
# directory, so what root created in them while they were nginx's still has
# group nginx (pfoundation/opencache#258) — BIRD's control socket
# /var/run/bird.ctl among them, 0660, through which the nginx user could send
# BIRD any command. repairGroupNginxEntries puts those back to wheel.
# scripts/repair-root-owned-dirs.sh carries the same functions
# (test-guarded) and rc.d/opencache_watcher runs it before every start, from
# the bundle the watcher runs: every installer restarts the watcher after
# installing the new bundle's rc.d scripts, so an upgrade run by an older
# installed copy, which repairs less, is repaired all the same.
rootOwnedDirs() { echo "${OC_ROOT_OWNED_DIRS:-/var/log /var/run}"; }

# "<uid> <gid> <mode> <owner> <group>" of a directory (or file — .env:
# secureEnvFile), symlinks followed, or
# nothing when unreadable; the mode keeps its special bits (%Mp%Lp, %a). FreeBSD
# stat -f; GNU stat -c (tests) — GNU stat also takes -f (file-system status),
# so an answer counts only in this shape.
dirIdsMode() {
    dim=$(stat -L -f '%u %g %Mp%Lp %Su %Sg' "$1" 2> /dev/null) || dim=""
    idsModeShape "$dim" || dim=$(stat -L -c '%u %g %a %U %G' "$1" 2> /dev/null) || dim=""
    idsModeShape "$dim" || dim=""
    printf '%s' "$dim"
}
idsModeShape() {
    printf '%s\n' "$1" | awk 'NF == 5 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-7]+$/ { n++ } END { exit !(n == 1 && NR == 1) }'
}
# Exit 0 when a dirIdsMode answer is uid 0, gid 0 and writable by its owner
# only.
rootOnlyDir() {
    printf '%s\n' "$1" | awk -v ruid="${OC_ROOT_OWNED_UID:-0}" -v rgid="${OC_ROOT_OWNED_GID:-0}" '{
        m = sprintf("%04d", $3)
        g = substr(m, 3, 1); o = substr(m, 4, 1)
        exit !($1 == ruid && $2 == rgid && int(g / 2) % 2 == 0 && int(o / 2) % 2 == 0)
    }'
}

# The entries below directory $1 that root owns with group nginx, at any
# depth: one path per line, or the find action given after $1 run on each.
# Skipped whole (neither listed nor entered): $1/nginx (nginx's own tree, its
# group by design), any file system mounted below $1, any name with a newline
# (it would read as two paths, the second one anywhere), and any directory
# root does not own. Its owner could link a root:nginx file into it under such
# a name, or swap a directory on the way for a symlink; root creates a file in
# the group of its directory, so a real leftover is never in one. Without an
# nginx group there are none. OC_ROOT_OWNED_USER / OC_ROOT_OWNED_NGINX_GROUP
# override root / nginx (tests).
groupNginxEntries() {
    gneDir="$1"; shift
    [ "$#" -gt 0 ] || set -- -print
    gneNl='
'
    find "$gneDir" -xdev -mindepth 1 \
        \( -path "$gneDir/nginx" -o -name "*$gneNl*" -o -type d ! -user "${OC_ROOT_OWNED_USER:-root}" \) -prune -o \
        -user "${OC_ROOT_OWNED_USER:-root}" -group "${OC_ROOT_OWNED_NGINX_GROUP:-nginx}" "$@" 2> /dev/null || :
}

# groupNginxEntries of directory $1 back to group wheel, with one notice for
# the directory. --dry-run lists each one. A real run changes them with find's
# -execdir, from inside the directory find walked into, so no path is resolved
# again, then counts what is left. Only the group changes, never a mode or an
# owner, and -h changes a symlink itself, never what it points to. A live
# socket's new group applies to the next connection: BIRD keeps running.
# OC_ROOT_OWNED_GROUP overrides wheel (tests).
repairGroupNginxEntries() {
    rgnList="$(groupNginxEntries "$1")"
    [ -n "$rgnList" ] || return 0
    rgnCount="$(printf '%s\n' "$rgnList" | wc -l | tr -d ' ')"
    rgnWhat="$rgnCount root-owned entr$([ "$rgnCount" -eq 1 ] && echo y || echo ies)"
    rgnBird=""
    if printf '%s\n' "$rgnList" | grep -Fqx "$1/bird.ctl"; then
        rgnBird=", $1/bird.ctl among them (BIRD's control socket: the nginx user could send BIRD any command)"
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        while IFS= read -r rgnPath; do
            run chgrp -h "${OC_ROOT_OWNED_GROUP:-wheel}" "$rgnPath"
        done << EOF
$rgnList
EOF
        rgnList=""
        return 0
    fi
    rgnList=""
    groupNginxEntries "$1" -execdir chgrp -h "${OC_ROOT_OWNED_GROUP:-wheel}" {} +
    rgnLeft="$(groupNginxEntries "$1")"
    if [ -z "$rgnLeft" ]; then
        ok "$1: $rgnWhat back from group nginx to wheel$rgnBird — left there while $1 was nginx's (pfoundation/opencache#203); modes unchanged"
    else
        rgnLeftEg="$(printf '%s\n' "$rgnLeft" | awk 'NR <= 3 { printf "%s%s", (NR > 1 ? ", " : ""), $0 } END { if (NR > 3) printf ", …" }')"
        warn "$1: could not put $(printf '%s\n' "$rgnLeft" | wc -l | tr -d ' ') of $rgnWhat back from group nginx to wheel$rgnBird (still: $rgnLeftEg) — fix each by hand: chgrp -h wheel <path>"
    fi
    rgnLeft=""
    return 0
}

repairRootOwnedDirs() {
    for rod in $(rootOwnedDirs); do
        [ -d "$rod" ] || continue
        rodState="$(dirIdsMode "$rod")"
        if [ -z "$rodState" ]; then
            warn "could not read the owner and mode of $rod — it must be root:wheel 0755"
            continue
        elif ! rootOnlyDir "$rodState"; then
            rodWas="$(printf '%s\n' "$rodState" | awk '{ printf "%s:%s %04d", $4, $5, $3 }')"
            if run chown root:wheel "$rod" && run chmod 0755 "$rod"; then
                [ "$DRY_RUN" -eq 1 ] || ok "$rod repaired to root:wheel 0755 (was $rodWas — a non-root user could replace or delete the system logs and pid files in it)"
            else
                warn "could not repair $rod (it is $rodWas) — run: chown root:wheel $rod && chmod 0755 $rod"
            fi
        fi
        # The entries only while the directory is root's alone, read again
        # right before the walk: its repair may have failed, or an old
        # watcher (v26.10.13 and older, until its restart) may have handed it
        # back since. The next run repairs them (the installer's second call
        # on --upgrade, every opencache_watcher start).
        if [ "$DRY_RUN" -eq 0 ] && ! rootOnlyDir "$(dirIdsMode "$rod")"; then
            warn "$rod is not root:wheel and writable by root only right now — the entries in it still in group nginx are left for the next repair (install-freebsd.sh --upgrade, every opencache_watcher start)"
            continue
        fi
        repairGroupNginxEntries "$rod"
    done
}

# ── .env ─────────────────────────────────────────────────────────────────────
seedEnv() {
    step "Configuration (.env)"

    if [ ! -f "$ENV_FILE" ]; then
        ENV_WAS_CREATED=1
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "    ${C_YELLOW}dry-run${C_RESET} create $ENV_FILE from .env.example"
        else
            # Created 0600 (umask 077), not chmod'ed after: a reader that
            # opened it while it was 0644 would keep reading it, BAAS_TOKEN
            # included, once setEnvKv writes it. The chmod only narrows an
            # odd archive mode (the copy takes .env.example's, minus 077).
            (umask 077; cp "$INSTALL_DIR/.env.example" "$ENV_FILE")
            chmod 600 "$ENV_FILE"
            ok "created $ENV_FILE from .env.example (mode 0600)"
        fi
    else
        ok "$ENV_FILE exists — existing values preserved"
    fi
    # Before anything is written to it.
    secureEnvFile \
        || die "could not make $ENV_FILE private (owner $(id -un 2> /dev/null || id -u), mode 0600) — nothing was written to it; fix it by hand and re-run"

    setEnvFromFlag "$ENV_FILE" POP_ID                   "$OPT_POP_ID"
    setEnvFromFlag "$ENV_FILE" BAAS_HOST                "$OPT_BAAS_HOST"
    setEnvFromFlag "$ENV_FILE" BAAS_TOKEN               "$OPT_BAAS_TOKEN"
    setEnvFromFlag "$ENV_FILE" BAAS_VERSION             "$OPT_BAAS_VERSION"
    setEnvFromFlag "$ENV_FILE" BAAS_PROJECT_ID          "$OPT_BAAS_PROJECT_ID"
    setEnvFromFlag "$ENV_FILE" OC_LOGS_PUSH_URL         "$OPT_LOGS_PUSH_URL"
    setEnvFromFlag "$ENV_FILE" OC_LOGS_PUSH_USER        "$OPT_LOGS_PUSH_USER"
    setEnvFromFlag "$ENV_FILE" OC_LOGS_PUSH_PASSWORD    "$OPT_LOGS_PUSH_PASSWORD"

    promptForRequired
    warnBaasHostProblem
}

# .env holds BAAS_TOKEN and the push credentials. On every install and
# upgrade run, before anything is written to it, it is made the file of the
# user running the installer (root: preflight) and mode 0600 — an operator's
# 0644 copy, or one owned by another user, used to keep its mode while the
# installer wrote BAAS_TOKEN into it. The notice names the old owner and
# mode, never a value. Returns 1 when that could not be done.
secureEnvFile() {
    [ -f "$ENV_FILE" ] || return 0
    sefState="$(dirIdsMode "$ENV_FILE")"
    if [ -z "$sefState" ]; then
        warn "could not read the owner and mode of $ENV_FILE"
        return 1
    fi
    read -r sefUid _ sefMode sefOwner sefGroup << EOF
$sefState
EOF
    sefWant="$(id -u)"
    sefWantName="$(id -un 2> /dev/null || echo "uid $sefWant")"
    if [ "$sefUid" = "$sefWant" ] && [ "$((0$sefMode))" -eq "$((0600))" ]; then
        return 0
    fi
    sefWas="$(printf '%s:%s %04o' "$sefOwner" "$sefGroup" "$((0$sefMode))")"
    if [ "$DRY_RUN" -eq 1 ]; then
        [ "$sefUid" = "$sefWant" ] \
            || echo "    ${C_YELLOW}dry-run${C_RESET} chown $sefWant $ENV_FILE (owned by $sefOwner)" >&2
        echo "    ${C_YELLOW}dry-run${C_RESET} chmod 600 $ENV_FILE (now $sefWas)" >&2
        return 0
    fi
    if [ "$sefUid" != "$sefWant" ]; then
        chown "$sefWant" "$ENV_FILE" || return 1
    fi
    chmod 600 "$ENV_FILE" || return 1
    warn "$ENV_FILE was $sefWas — now owned by $sefWantName, mode 0600: it holds BAAS_TOKEN, nobody else may read it"
    return 0
}

# A BAAS_HOST already in .env that the runtime refuses (baasHostProblem),
# read as the launchers read it (sourced, then trimmed): said by name, never
# the value.
warnBaasHostProblem() {
    wbhProblem=""
    if loadEffectiveEnvValue BAAS_HOST; then
        wbhValue="$(trimSpace "$EEV_VALUE")"
        EEV_VALUE=""
        [ -z "$wbhValue" ] || wbhProblem="$(baasHostProblem "$wbhValue")"
        wbhValue=""
    fi
    if [ -n "$wbhProblem" ]; then
        warn "BAAS_HOST in $ENV_FILE $wbhProblem — the config watcher and prefix-monitor cannot use it; set the plain origin there (its value is not shown)"
    fi
    return 0
}

promptForRequired() {
    [ "$DRY_RUN" -eq 0 ] || return 0
    for key in BAAS_HOST BAAS_TOKEN POP_ID BAAS_PROJECT_ID; do
        val="$(envValue "$ENV_FILE" "$key")"
        [ -n "$val" ] && continue
        case "$key" in
            BAAS_HOST)       hint=" (origin serving BOTH /items/* and /dsb/v1/*, e.g. https://baas.example.com)" ;;
            BAAS_PROJECT_ID) hint=" (project UUID the PoP's KVS records live under)" ;;
            *)               hint="" ;;
        esac
        pfrHow=""
        if [ "$key" = BAAS_TOKEN ]; then pfrHow=secret; fi
        val="$(promptValue "$key is required$hint — enter value" "$pfrHow")" || val=""
        if [ "$key" = BAAS_HOST ] && [ -n "$val" ]; then
            val="$(trimSpace "$val")"
            pfrProblem="$(baasHostProblem "$val")"
            if [ -n "$pfrProblem" ]; then
                warn "BAAS_HOST $pfrProblem — not set (its value is not shown)"
                val=""
            fi
        fi
        if [ -n "$val" ]; then
            setEnvKv "$ENV_FILE" "$key" "$val"
            ok "$key set"
        else
            case "$key" in
                BAAS_PROJECT_ID) consequence="this node will not report metrics or BGP prefixes" ;;
                *)               consequence="config generation will not work" ;;
            esac
            warn "$key is empty — $consequence until it is set in $ENV_FILE"
        fi
    done
}

# ── tmpfs mounts (RAM-backed certs + memory cache tier) ──────────────────────
# ensureTmpfs <mountpoint> <mount-opts> <label> [owner:group] [mode]
#
# owner/mode (optional) are re-applied to the tmpfs ROOT on EVERY run, mounted
# or not: tmpfs root attributes reset on each mount, so a mount (or fstab
# line) without uid=/gid= leaves the root root:wheel — and for the memory
# cache tier that means the nginx WORKER cannot even traverse into the
# mountpoint and every cache open() fails with EACCES (nginx's master chowns
# the proxy_cache_path root INSIDE the mount, never the mountpoint above it).
# The certs store deliberately passes no owner: 0700 root is correct there
# (only nginx's root master reads key files, at config load).
#
# The fstab entry is REPLACED when its options drifted from the desired ones —
# a pre-fix line (rw,mode=0700,size=...) would silently re-break the memory
# tier on the next reboot even after the live mount was repaired.
ensureTmpfs() {
    mnt="$1"; opts="$2"; label="$3"; tmpOwner="${4:-}"; tmpMode="${5:-}"

    run mkdir -p "$mnt"
    if mount -p 2> /dev/null | awk '{print $2}' | grep -qx "$mnt"; then
        ok "$label already mounted at $mnt"
    else
        run mount -t tmpfs -o "$opts" tmpfs "$mnt"
        ok "$label mounted at $mnt ($opts)"
    fi
    if [ -n "$tmpOwner" ]; then
        run chown "$tmpOwner" "$mnt"
        [ -n "$tmpMode" ] && run chmod "$tmpMode" "$mnt"
    fi
    persistTmpfsFstab "$mnt" "$opts"
}

# The fstab line of the tmpfs at $1 with the mount options $2: replaced when
# it drifted, appended when missing, left alone when current.
persistTmpfsFstab() {
    ptfMnt="$1"; ptfOpts="$2"
    ptfFstab="$(fstabPath)"
    wantLine="$(printf 'tmpfs\t%s\ttmpfs\trw,%s\t0\t0' "$ptfMnt" "$ptfOpts")"
    haveLine="$(awk -v m="$ptfMnt" '$2 == m && $3 == "tmpfs" { print; exit }' "$ptfFstab" 2> /dev/null)" || haveLine=""
    if [ "$haveLine" = "$wantLine" ]; then
        : # fstab already current
    elif [ "$DRY_RUN" -eq 1 ]; then
        if [ -n "$haveLine" ]; then
            echo "    ${C_YELLOW}dry-run${C_RESET} replace stale $ptfMnt tmpfs entry in $ptfFstab ($ptfOpts)"
        else
            echo "    ${C_YELLOW}dry-run${C_RESET} append $ptfMnt tmpfs entry to $ptfFstab ($ptfOpts)"
        fi
    else
        if [ -n "$haveLine" ]; then
            awk -v m="$ptfMnt" '!($2 == m && $3 == "tmpfs")' "$ptfFstab" > "$ptfFstab.opencache.tmp" \
                && cat "$ptfFstab.opencache.tmp" > "$ptfFstab"
            rm -f "$ptfFstab.opencache.tmp"
        fi
        printf '%s\n' "$wantLine" >> "$ptfFstab"
        ok "persisted to $ptfFstab${haveLine:+ (stale entry replaced)}"
    fi
}

# ── Memory tier size (pfoundation/opencache#296) ─────────────────────────────
# The memory-tier tmpfs keeps the size it was mounted with: FreeBSD cannot
# resize a mounted tmpfs (`mount -u -o size=` returns EOPNOTSUPP), so a new
# size takes `umount` + `mount`, with every file on it closed — nginx stopped.
# A fresh install applies it before nginx first starts (deployServices), an
# --upgrade between the stop and the start of nginx inside its drain
# (memoryTierUpgradePlan, restartNginxWithRemount). A remount empties the
# memory tier; it refills from the disk tiers.
#
# memoryTierMount, memoryTierEnvBytes, memoryTierWanted, memoryTierMounted,
# memoryTierPageSize, memoryTierRoundUp and memoryTierHuman are also in
# scripts/health-check.sh and scripts/generate-config.sh, with the same
# bodies (test-guarded).

# The mountpoint (OC_MEMORY_TIER_MOUNT for tests).
memoryTierMount() {
    echo "${OC_MEMORY_TIER_MOUNT:-/var/cache/nginx/memory}"
}

# The last MEMORY_CACHE_SIZE_BYTES assignment in env file $1, one level of
# quotes removed; nothing when there is none.
memoryTierEnvBytes() {
    [ -f "$1" ] || return 0
    sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}MEMORY_CACHE_SIZE_BYTES=//p' "$1" 2> /dev/null \
        | tail -1 \
        | sed -e 's/[[:space:]]*$//' -e "s/^'\\(.*\\)'\$/\\1/" -e 's/^"\(.*\)"$/\1/'
}

# `<bytes> <source> <ignored>`: the configured size of the memory tier from
# the root .env ($1, where an operator can pin it), else the generated
# env/.env.nginx ($2: the memory zones' max_size + 20%, or
# nodeConfig.cache.memoryTierTotalSize), else the 8 GiB fallback. A value that
# is not a whole number of bytes (digits only, no leading zero — size=0 would
# be an unlimited tmpfs) is skipped and named in <ignored> (`-` for none).
memoryTierWanted() {
    mtwBad=""
    for mtwSource in .env env/.env.nginx; do
        if [ "$mtwSource" = .env ]; then mtwFile="$1"; else mtwFile="$2"; fi
        mtwValue="$(memoryTierEnvBytes "$mtwFile")"
        case "$mtwValue" in
            '') ;;
            0* | *[!0123456789]* | ????????????????*) mtwBad="${mtwBad:+$mtwBad,}$mtwSource" ;;
            *)
                echo "$mtwValue $mtwSource ${mtwBad:--}"
                return 0
                ;;
        esac
    done
    echo "8589934592 fallback ${mtwBad:--}"
}

# The size in bytes of the tmpfs mounted at $1, from df (statfs); nothing when
# no tmpfs is mounted there. Never from `mount -p`, whose options carry no
# size= for a tmpfs.
memoryTierMounted() {
    [ "$(mount -p 2> /dev/null | awk -v m="$1" '$2 == m { t = $3 } END { print t }')" = tmpfs ] || return 0
    mtmKib="$(df -kP "$1" 2> /dev/null | awk 'NR == 2 { print $2 }')"
    case "$mtmKib" in
        '' | *[!0123456789]*) return 0 ;;
    esac
    echo $((mtmKib * 1024))
}

# The kernel's page size; 4096 when it cannot be read.
memoryTierPageSize() {
    mtpPage="$(sysctl -n hw.pagesize 2> /dev/null)" || mtpPage=""
    case "$mtpPage" in
        '' | 0* | *[!0123456789]*) mtpPage=4096 ;;
    esac
    echo "$mtpPage"
}

# $1 bytes rounded up to a multiple of $2: a tmpfs is sized in whole pages,
# and df reports what the kernel made of size=.
memoryTierRoundUp() {
    echo $((($1 + $2 - 1) / $2 * $2))
}

# $1 bytes as `16 GiB`, `1.5 GiB`, `512 MiB`.
memoryTierHuman() {
    if [ "$1" -ge 1073741824 ]; then
        mthTenths=$((($1 * 10 + 536870912) / 1073741824))
        mthUnit=GiB
    else
        mthTenths=$((($1 * 10 + 524288) / 1048576))
        mthUnit=MiB
    fi
    if [ $((mthTenths % 10)) -eq 0 ]; then
        echo "$((mthTenths / 10)) $mthUnit"
    else
        echo "$((mthTenths / 10)).$((mthTenths % 10)) $mthUnit"
    fi
}

# The tmpfs options for a memory tier of $1 bytes: owned by the nginx WORKER
# user (numeric uid/gid — boot-time fstab must not depend on name
# resolution); without them only when that user cannot be resolved.
memoryTierMountOptions() {
    mtoUid="$(id -u nginx 2> /dev/null)" || mtoUid=""
    mtoGid="$(pw groupshow nginx 2> /dev/null | cut -d: -f3)" || mtoGid=""
    if [ -n "$mtoUid" ] && [ -n "$mtoGid" ]; then
        echo "mode=0750,uid=$mtoUid,gid=$mtoGid,size=$1"
    else
        echo "mode=0750,size=$1"
    fi
}

# The bytes of shared memory nginx's configuration declares: every keys_zone=,
# js_shared_dict_zone, limit_req_zone / limit_conn_zone, ssl_session_cache
# shared: and upstream `zone`, each name counted once, from nginx.conf and the
# live generated set. A floor of what nginx takes: no worker heap, no
# connection arrays.
nginxSharedMemoryBytes() {
    nsmGen="$INSTALL_DIR/nginx/generated"
    {
        [ ! -f "$INSTALL_DIR/nginx/nginx.conf" ] || printf '%s\n' "$INSTALL_DIR/nginx/nginx.conf"
        [ ! -d "$nsmGen" ] || find "$nsmGen" -maxdepth 2 \
            \( -type d \( -name .staging -o -name blue -o -name green \) -prune \) \
            -o -type f \( -name '*.conf' -o -name '*.inc' \) -print 2> /dev/null
    } | while IFS= read -r nsmFile; do
        cat "$nsmFile" 2> /dev/null
        echo
    done | awk '
        function bytes(s,   n, u) {
            if (s !~ /^[0-9]+[kKmMgG]?$/) return -1
            u = substr(s, length(s))
            n = s + 0
            if (u ~ /[kK]/) return n * 1024
            if (u ~ /[mM]/) return n * 1048576
            if (u ~ /[gG]/) return n * 1073741824
            return n
        }
        function add(kind, spec,   p, size) {
            p = index(spec, ":")
            if (p < 2) return
            size = bytes(substr(spec, p + 1))
            if (size < 0) return
            if ((kind SUBSEP substr(spec, 1, p - 1)) in seen) return
            seen[kind SUBSEP substr(spec, 1, p - 1)] = 1
            total += size
        }
        {
            sub(/#.*/, "")
            sub(/;[[:space:]]*$/, "")
            if ($1 == "zone" && NF >= 3) add("upstream", $2 ":" $3)
            for (i = 2; i <= NF; i++) {
                f = $i
                sub(/;$/, "", f)
                if (f ~ /^keys_zone=/) add("keys_zone", substr(f, 11))
                else if (($1 == "js_shared_dict_zone" || $1 == "limit_req_zone" || $1 == "limit_conn_zone") && f ~ /^zone=/) add($1, substr(f, 6))
                else if ($1 == "ssl_session_cache" && f ~ /^shared:/) add($1, substr(f, 8))
            }
        }
        END { printf "%.0f\n", total }'
}

# The memory guard for a memory tier going from $1 bytes (empty: nothing
# mounted) to $2. Sets MTG_VERDICT — ok, warn (the tmpfs plus nginx's declared
# shared memory above 75% of RAM) or refuse (above all of it) — and MTG_TEXT,
# the numbers. A shrink, or a size that stays, is always ok. Host RAM from
# hw.physmem; when it cannot be read, ok with a note.
memoryTierGuard() {
    MTG_VERDICT=ok; MTG_TEXT=""
    [ "$2" -gt "${1:-0}" ] || return 0
    mtgShm="$(nginxSharedMemoryBytes)"
    case "$mtgShm" in
        '' | *[!0123456789]*) mtgShm=0 ;;
    esac
    mtgRam="$(sysctl -n hw.physmem 2> /dev/null)" || mtgRam=""
    case "$mtgRam" in
        '' | 0* | *[!0123456789]*)
            MTG_TEXT="host RAM unknown (sysctl hw.physmem) — the memory check was skipped"
            return 0
            ;;
    esac
    mtgTotal=$(($2 + mtgShm))
    MTG_TEXT="$(memoryTierHuman "$2") tmpfs + $(memoryTierHuman "$mtgShm") nginx shared memory = $(memoryTierHuman "$mtgTotal") of $(memoryTierHuman "$mtgRam") RAM ($((mtgTotal * 100 / mtgRam))%)"
    if [ "$mtgTotal" -gt "$mtgRam" ]; then
        MTG_VERDICT=refuse
    elif [ $((mtgTotal * 4)) -gt $((mtgRam * 3)) ]; then
        MTG_VERDICT=warn
    fi
}

# What the memory tier needs, in globals: MT_MOUNT, MT_WANTED + MT_SOURCE (+
# MT_BAD, the ignored sources or -), MT_MOUNTED (empty: no tmpfs there, or df
# cannot read it), MTG_VERDICT/MTG_TEXT, and MT_ACTION:
#   none     the mounted size is the configured one
#   remount  it differs, and the memory guard lets it (ok or warn)
#   refused  it would grow past host RAM: the mount and fstab keep the size
#   unknown  no tmpfs is mounted there
memoryTierPlan() {
    MT_MOUNT="$(memoryTierMount)"
    mtpWanted="$(memoryTierWanted "$ENV_FILE" "$INSTALL_DIR/env/.env.nginx")"
    MT_WANTED="${mtpWanted%% *}"
    mtpWanted="${mtpWanted#* }"
    MT_SOURCE="${mtpWanted%% *}"
    MT_BAD="${mtpWanted#* }"
    MT_MOUNTED="$(memoryTierMounted "$MT_MOUNT")"
    MTG_VERDICT=ok; MTG_TEXT=""
    if [ -z "$MT_MOUNTED" ]; then
        MT_ACTION=unknown
    elif [ "$(memoryTierRoundUp "$MT_WANTED" "$(memoryTierPageSize)")" -eq "$MT_MOUNTED" ]; then
        MT_ACTION=none
    else
        memoryTierGuard "$MT_MOUNTED" "$MT_WANTED"
        if [ "$MTG_VERDICT" = refuse ]; then
            MT_ACTION=refused
        else
            MT_ACTION=remount
        fi
    fi
    if [ "$MT_BAD" != - ] && [ "$MT_BAD_WARNED" -eq 0 ]; then
        MT_BAD_WARNED=1
        warn "MEMORY_CACHE_SIZE_BYTES in $MT_BAD is not a whole number of bytes — ignored; the memory tier uses $(memoryTierHuman "$MT_WANTED") ($MT_SOURCE)"
    fi
}

# Where the configured size comes from, for messages.
memoryTierSourceText() {
    case "$MT_SOURCE" in
        .env) echo "pinned in $ENV_FILE" ;;
        env/.env.nginx) echo "env/.env.nginx" ;;
        *) echo "the 8 GiB fallback: no MEMORY_CACHE_SIZE_BYTES configured" ;;
    esac
}

# `mounted X, configured Y (source)`.
memoryTierSizesText() {
    echo "mounted $(memoryTierHuman "${MT_MOUNTED:-0}"), configured $(memoryTierHuman "$MT_WANTED") ($(memoryTierSourceText))"
}

# The size was not applied: $1 why, $2 what to do. For the summary.
memoryTierNotApplied() {
    MEMORY_TIER_RESULT="NOT resized ($(memoryTierSizesText)): $1; next: $2"
}

# The plan (memoryTierPlan), said once; $1: when a remount happens.
memoryTierDescribe() {
    case "$MT_ACTION" in
        none) ok "memory tier $(memoryTierHuman "$MT_MOUNTED"), as configured ($(memoryTierSourceText))" ;;
        remount)
            info "memory tier: $(memoryTierSizesText) — $1"
            if [ "$MTG_VERDICT" = warn ]; then
                warn "memory tier: $MTG_TEXT — above 75% of RAM; the size is applied anyway"
            elif [ -n "$MTG_TEXT" ]; then
                info "memory tier: $MTG_TEXT"
            fi
            ;;
        refused)
            warn "memory tier: $(memoryTierSizesText) — NOT grown: $MTG_TEXT, more than the host has; it stays at $(memoryTierHuman "$MT_MOUNTED"), in $(fstabPath) too, so a reboot does not apply it either"
            warn "lower nodeConfig.cache.memoryTierTotalSize, the memory zones' maxSize or the keys_zone sizes in the KVS, then run install-freebsd.sh --upgrade"
            ;;
    esac
}

# Mount the memory tier at $1 bytes and give its root to the nginx worker
# (its attributes reset on every mount). The exit status of the mount; its
# error in MT_MOUNT_ERR.
memoryTierMountAt() {
    mmaOpts="$(memoryTierMountOptions "$1")"
    if MT_MOUNT_ERR="$(mount -t tmpfs -o "$mmaOpts" tmpfs "$MT_MOUNT" 2>&1 < /dev/null)"; then
        case "$mmaOpts" in
            *uid=*)
                chown nginx:nginx "$MT_MOUNT" 2> /dev/null || :
                chmod 0750 "$MT_MOUNT" 2> /dev/null || :
                ;;
        esac
        return 0
    fi
    MT_MOUNT_ERR="$(printf '%s' "$MT_MOUNT_ERR" | tr '\n' ' ' | sed 's/ *$//')"
    return 1
}

# What holds files open on the memory tier (fstat -f, at most 10 lines,
# bounded); nothing when fstat is missing or finds nothing.
memoryTierHolders() {
    command -v fstat > /dev/null 2>&1 || return 0
    if command -v timeout > /dev/null 2>&1; then
        timeout 10 fstat -f "$MT_MOUNT" 2> /dev/null < /dev/null | sed 1d | head -10 || :
    else
        fstat -f "$MT_MOUNT" 2> /dev/null < /dev/null | sed 1d | head -10 || :
    fi
}

# Remount the memory tier from MT_MOUNTED to MT_WANTED bytes, with nginx
# stopped (memoryTierPlan ran). umount never forces: up to 3 tries, a second
# apart. Exit status:
#   0  remounted at the new size (fstab follows)
#   1  the old size is mounted: the umount failed (EBUSY), or the new size did
#      not mount and the old one did again (fstab back to it, so a reboot
#      does not try the size that failed)
#   2  nothing is mounted: the old size did not mount again either — nginx
#      must NOT start (it would write the memory tier to the root filesystem)
# MEMORY_TIER_REMOUNTING is set from right before the umount until a tmpfs is
# back, for a signal in between (memoryTierRestoreMount).
remountMemoryTier() {
    rmtTries=0
    MEMORY_TIER_REMOUNTING=1
    while :; do
        rmtTries=$((rmtTries + 1))
        if rmtErr="$(umount "$MT_MOUNT" 2>&1 < /dev/null)"; then
            break
        fi
        rmtErr="$(printf '%s' "$rmtErr" | tr '\n' ' ' | sed 's/ *$//')"
        if [ "$rmtTries" -ge 3 ]; then
            MEMORY_TIER_REMOUNTING=0
            warn "could not unmount the memory tier at $MT_MOUNT: ${rmtErr:-umount failed} — it stays at $(memoryTierHuman "$MT_MOUNTED")"
            rmtHolders="$(memoryTierHolders)"
            if [ -n "$rmtHolders" ]; then
                warn "files on it are held open by (fstat -f $MT_MOUNT):"
                printf '%s\n' "$rmtHolders" | sed 's/^/          /' >&2
            fi
            memoryTierNotApplied "umount failed (${rmtErr:-busy})" "stop what holds files open on $MT_MOUNT (fstat -f $MT_MOUNT), then run install-freebsd.sh --upgrade again"
            return 1
        fi
        sleep 1
    done
    if memoryTierMountAt "$MT_WANTED"; then
        MEMORY_TIER_REMOUNTING=0
        persistTmpfsFstab "$MT_MOUNT" "$(memoryTierMountOptions "$MT_WANTED")"
        ok "memory tier remounted: $(memoryTierHuman "$MT_MOUNTED") -> $(memoryTierHuman "$MT_WANTED") (emptied; it refills from the disk tiers)"
        MEMORY_TIER_RESULT="$(memoryTierHuman "$MT_MOUNTED") -> $(memoryTierHuman "$MT_WANTED") (remounted; emptied, it refills from the disk tiers)"
        return 0
    fi
    rmtNewErr="$MT_MOUNT_ERR"
    warn "mounting the memory tier at $(memoryTierHuman "$MT_WANTED") FAILED: ${rmtNewErr:-mount failed} — mounting the previous $(memoryTierHuman "$MT_MOUNTED") again"
    if memoryTierMountAt "$MT_MOUNTED"; then
        MEMORY_TIER_REMOUNTING=0
        persistTmpfsFstab "$MT_MOUNT" "$(memoryTierMountOptions "$MT_MOUNTED")"
        memoryTierNotApplied "mount -t tmpfs at the new size failed (${rmtNewErr:-mount failed})" "check the size and the host's free memory, then run install-freebsd.sh --upgrade again"
        return 1
    fi
    MEMORY_TIER_REMOUNTING=0
    MEMORY_TIER_LEFT_DOWN=1
    warn "mounting it again at $(memoryTierHuman "$MT_MOUNTED") FAILED too: ${MT_MOUNT_ERR:-mount failed} — NOTHING is mounted at $MT_MOUNT, so nginx is NOT started: it would write the memory tier to the root filesystem"
    warn "next: mount -t tmpfs -o $(memoryTierMountOptions "$MT_MOUNTED") tmpfs $MT_MOUNT && service opencache_nginx start"
    MEMORY_TIER_RESULT="NOT MOUNTED ($(memoryTierSizesText)): neither size mounted, nginx not started; next: mount -t tmpfs -o $(memoryTierMountOptions "$MT_MOUNTED") tmpfs $MT_MOUNT && service opencache_nginx start"
    return 2
}

# A signal between the umount and the mount of remountMemoryTier: a tmpfs
# goes back before anything else, the new size first, else the old one.
memoryTierRestoreMount() {
    [ "$MEMORY_TIER_REMOUNTING" -eq 1 ] || return 0
    MEMORY_TIER_REMOUNTING=0
    [ -z "$(memoryTierMounted "$MT_MOUNT")" ] || return 0
    if memoryTierMountAt "$MT_WANTED"; then
        warn "the memory tier was unmounted when the signal came — mounted again at $(memoryTierHuman "$MT_WANTED")"
    elif memoryTierMountAt "$MT_MOUNTED"; then
        warn "the memory tier was unmounted when the signal came — mounted again at $(memoryTierHuman "$MT_MOUNTED")"
    else
        warn "the memory tier was unmounted when the signal came and does NOT mount again (${MT_MOUNT_ERR:-mount failed}) — mount it before nginx starts: mount -t tmpfs -o $(memoryTierMountOptions "$MT_MOUNTED") tmpfs $MT_MOUNT"
    fi
}

configureTmpfs() {
    step "RAM-backed mounts"

    # Certificates: private keys must never reach the block device. If keys
    # already sat on disk (pre-tmpfs install), the migration order is
    # load-bearing:
    #
    #   1. stage into a THROWAWAY tmpfs — never /tmp, which on FreeBSD is
    #      commonly disk-backed, so a plain mktemp staging dir would copy the
    #      keys onto a second disk location
    #   2. scrub the on-disk originals BEFORE the permanent tmpfs mounts over
    #      the directory — mounting first merely HIDES them underneath the
    #      mount, permanently out of reach of any overwrite
    #   3. mount the permanent tmpfs and restore from the staging tmpfs
    #
    # rm -P overwrites before unlinking: real on UFS, advisory on ZFS (CoW
    # keeps old blocks in snapshots — rotate this node's certs in the KVS if
    # that matters).
    certsDir="$INSTALL_DIR/certs"
    # -m is for certs itself; its parent is the install directory.
    # shellcheck disable=SC2174
    mkdir -p -m 0700 "$certsDir"
    if mount -p 2> /dev/null | awk '{print $2}' | grep -qx "$certsDir"; then
        ensureTmpfs "$certsDir" "mode=0700,size=67108864" "certificate store"
    elif [ -n "$(find "$certsDir" -type f 2> /dev/null | head -1)" ] && [ "$DRY_RUN" -eq 0 ]; then
        info "migrating existing ON-DISK certs into RAM"
        migrate="$(mktemp -d)"
        mount -t tmpfs -o mode=0700,size=67108864 tmpfs "$migrate" \
            || die "could not mount a staging tmpfs for the cert migration"
        cp -Rp "$certsDir/." "$migrate/"
        find "$certsDir" -type f -exec rm -P -- {} + 2> /dev/null \
            || find "$certsDir" -type f -exec rm -- {} +
        ensureTmpfs "$certsDir" "mode=0700,size=67108864" "certificate store"
        cp -Rp "$migrate/." "$certsDir/"
        umount "$migrate" 2> /dev/null || true
        rmdir "$migrate" 2> /dev/null || true
        warn "certs were previously ON DISK — originals scrubbed with rm -P (thorough on UFS;"
        warn "ZFS snapshots can retain old blocks — consider rotating this node's certs in the KVS)"
    else
        ensureTmpfs "$certsDir" "mode=0700,size=67108864" "certificate store"
    fi

    # Memory cache tier (proxy_cache_path on tmpfs). Owned by the nginx WORKER
    # user (numeric uid/gid — boot-time fstab must not depend on name
    # resolution): unlike the certs store this filesystem is written and read
    # by the workers, and a root:wheel 0700 root (the pre-v26.08.11 mount)
    # made every memory-zone cache open() fail with EACCES.
    # Sizing follows nodeConfig: the config generator sums the memory-tier
    # zones (+20% headroom) and writes MEMORY_CACHE_SIZE_BYTES to
    # env/.env.nginx. Root .env is checked FIRST so an operator can pin the
    # size locally; the generated value is the normal source (memoryTierPlan).
    #
    # A tmpfs already mounted at another size is NOT remounted here: that
    # needs nginx stopped. A fresh install remounts before nginx first starts
    # (deployServices), an --upgrade inside its drain (memoryTierUpgradePlan).
    # fstab gets the size this run decided on: the configured one, or the
    # mounted one while the memory guard refuses the grow, so a reboot never
    # applies a size the guard refused.
    memoryTierPlan
    case "$(memoryTierMountOptions 1)" in
        *uid=*) ;;
        *) warn "nginx user/group not resolvable — mounting memory tier root-owned (cache writes WILL fail until fixed)" ;;
    esac
    if [ -z "$MT_MOUNTED" ]; then
        memoryTierGuard "" "$MT_WANTED"
        case "$MTG_VERDICT" in
            refuse) warn "memory tier: $MTG_TEXT — more than the host has; mounted anyway, as nothing was mounted (lower nodeConfig.cache.memoryTierTotalSize or the memory zones' maxSize in the KVS)" ;;
            warn) warn "memory tier: $MTG_TEXT — above 75% of RAM" ;;
        esac
        ensureTmpfs "$MT_MOUNT" "$(memoryTierMountOptions "$MT_WANTED")" \
            "memory cache tier" nginx:nginx 0750
    else
        if [ "$MODE" = upgrade ]; then
            memoryTierDescribe "applied in the restart step below: nginx is stopped, the tmpfs remounted and nginx started again"
        else
            memoryTierDescribe "applied before nginx starts"
        fi
        run mkdir -p "$MT_MOUNT"
        case "$(memoryTierMountOptions 1)" in
            *uid=*)
                run chown nginx:nginx "$MT_MOUNT"
                run chmod 0750 "$MT_MOUNT"
                ;;
        esac
        if [ "$MT_ACTION" = refused ]; then
            persistTmpfsFstab "$MT_MOUNT" "$(memoryTierMountOptions "$MT_MOUNTED")"
        else
            persistTmpfsFstab "$MT_MOUNT" "$(memoryTierMountOptions "$MT_WANTED")"
        fi
    fi

    if [ "$(swapinfo 2> /dev/null | wc -l | tr -d ' ')" -gt 1 ]; then
        warn "swap is ENABLED — tmpfs pages (incl. TLS keys) can reach the swap device, and memory-tier hits become disk reads."
        warn "OpenCache PoPs should run without swap (docs/install.md § Swap): in a maintenance window run 'swapoff -a' and remove swap from /etc/fstab."
    fi
}

# ── Kernel tuning ────────────────────────────────────────────────────────────
# Values are written to
# /etc/sysctl.conf.local inside a managed marker block (re-run = replace) and
# applied immediately. Everything below is runtime-settable — no reboot.
configureSysctl() {
    step "Kernel tuning"

    if [ "$SKIP_SYSCTL" -eq 1 ]; then
        info "skipped (--skip-sysctl)"
        return 0
    fi

    f=/etc/sysctl.conf.local
    tmp="$(mktemp)"
    cat > "$tmp" <<- 'EOF'
	# BEGIN opencache-managed — edits inside this block are overwritten by install-freebsd.sh
	# Fleet-wide edge tuning.
	# nginx worker_rlimit_nofile is 1048576 — the per-process ceiling must exceed it.
	kern.maxfiles=2097152
	kern.maxfilesperproc=1300000
	# Accept queue for 65536-connection workers (somaxconn is the legacy alias).
	kern.ipc.soacceptqueue=65535
	# Socket buffer ceilings: 16 MiB auto-tuned TCP buffers for long-fat client paths.
	kern.ipc.maxsockbuf=33554432
	net.inet.tcp.sendbuf_max=16777216
	net.inet.tcp.recvbuf_max=16777216
	net.inet.tcp.sendspace=131072
	net.inet.tcp.recvspace=131072
	# More outbound ports for origin fetches.
	net.inet.ip.portrange.first=1024
	# Recycle FIN_WAIT_2 sockets aggressively — cache traffic churns connections.
	net.inet.tcp.fast_finwait2_recycle=1
	# END opencache-managed
	EOF

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} write managed block to $f and apply via sysctl"
        rm -f "$tmp"
        return 0
    fi

    # Its own mktemp: "$tmp.rest" was a name anyone who saw $tmp appear in
    # /tmp could create first, as a symlink root would then write through.
    rest="$(mktemp)"
    if [ -f "$f" ]; then
        awk '/^# BEGIN opencache-managed/{skip=1} skip==0{print} /^# END opencache-managed/{skip=0}' "$f" > "$rest"
    fi
    cat "$rest" "$tmp" > "$f"
    rm -f "$tmp" "$rest"

    applied=0
    while IFS= read -r line; do
        case "$line" in
            \#* | "") continue ;;
            *=*)
                if sysctl "$line" > /dev/null 2>&1; then
                    applied=$((applied + 1))
                else
                    warn "could not apply: $line"
                fi
                ;;
        esac
    done <<- EOF
	$(sed -n '/^# BEGIN opencache-managed/,/^# END opencache-managed/p' "$f")
	EOF

    ok "$applied sysctl value(s) applied and persisted to $f"
}

# ── Boot-time kernel tunables ────────────────────────────────────────────────
# Deliberately separate from configureSysctl(): NOTHING here can be applied
# live. The loader sets these before the kernel starts, and pf sizes its state
# hash exactly once, when the module loads. Writing the file is therefore only
# half the job, and this function says a reboot is pending rather than
# reporting success the way configureSysctl() legitimately can.
#
# /boot/loader.conf.local is read AFTER /boot/loader.conf and is the designated
# place for local overrides, so this cannot fight the base system or whatever a
# hosting provider wrote into loader.conf.
configureLoaderConf() {
    step "Boot-time kernel tunables"

    if [ "$SKIP_LOADER_CONF" -eq 1 ]; then
        info "skipped (--skip-loader-conf)"
        return 0
    fi

    # Sized to `set limit states` in the generated ruleset (PF_LIMIT_FLOOR in
    # config-generator/src/firewall.ts) and in freebsd/pf.conf.default. Keep the
    # three in step.
    #
    # pf defaults to 32768 buckets. Once ACTIVE states exceed the bucket count,
    # state lookups degrade into chain walks and throughput drops several-fold —
    # so a node raised to 2,000,000 states on the default hash buys capacity and
    # keeps the slowdown. The rule of thumb is hash >= max states, rounded to a
    # power of two; 2^21 costs roughly 80 B/bucket (~168 MiB) wired when pf
    # loads, which is the only part of pf's memory paid up front.
    #
    # net.pf.source_nodes_hashsize is deliberately NOT raised. FirewallRule
    # exposes no sticky-address / max-src-conn surface, so nothing ever
    # populates the source-node table, and its hash is allocated up front all
    # the same — raising it would wire memory for a table that stays empty.
    pfStatesHashsize=2097152

    f=/boot/loader.conf.local
    tmp="$(mktemp)"
    cat > "$tmp" <<- EOF
	# BEGIN opencache-managed — edits inside this block are overwritten by install-freebsd.sh
	# pf state hash buckets. MUST track \`set limit states\` in the pf ruleset;
	# past this count state lookups become bucket chain walks. Boot-time only.
	net.pf.states_hashsize="$pfStatesHashsize"
	# END opencache-managed
	EOF

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} write managed block to $f (net.pf.states_hashsize=$pfStatesHashsize)" >&2
        rm -f "$tmp"
        return 0
    fi

    # Its own mktemp: "$tmp.rest" was a name anyone who saw $tmp appear in
    # /tmp could create first, as a symlink root would then write through.
    rest="$(mktemp)"
    if [ -f "$f" ]; then
        awk '/^# BEGIN opencache-managed/{skip=1} skip==0{print} /^# END opencache-managed/{skip=0}' "$f" > "$rest"
    fi
    cat "$rest" "$tmp" > "$f"
    rm -f "$tmp" "$rest"

    # Unreadable when pf.ko is not loaded, which is the normal state on a fresh
    # install at this point — configurePf() runs later. Not a failure.
    running="$(sysctl -n net.pf.states_hashsize 2> /dev/null || true)"

    if [ -z "$running" ]; then
        ok "net.pf.states_hashsize=$pfStatesHashsize written to $f (applies at next boot)"
    elif [ "$running" = "$pfStatesHashsize" ]; then
        ok "net.pf.states_hashsize is $running (persisted to $f)"
    else
        warn "REBOOT PENDING: $f now sets net.pf.states_hashsize=$pfStatesHashsize but the running kernel has $running. This is a boot-time tunable and does NOT take effect now. Until the next reboot pf runs $running hash buckets against a 2000000-state limit, which still works but makes state lookups walk long bucket chains."
    fi
}

# ── IPMI (BMC hardware sensors) ──────────────────────────────────────────────
# prefix-monitor reads temperatures, fans, PSUs and the SEL from the BMC with
# ipmitool through /dev/ipmi0 (pfoundation/opencache#314), which exists only
# while ipmi(4) is loaded. Bare metal only (kern.vm_guest = none): a VM has no
# BMC. When ipmi(4) is not loaded it is loaded once to probe; it stays (and is
# added to rc.conf's kld_list, so it loads at boot) only when /dev/ipmi0
# appears, else it is unloaded again. An ipmi_load="YES" already in
# loader.conf(.local) is left as the boot path. watchdogd is never touched
# (ipmi(4) offers a watchdog; nothing here arms it). Every failure only warns.
# OC_VM_GUEST / OC_IPMI_DEVICE / OC_IPMI_LOADER_CONFS / OC_IPMI_ATTACH_WAIT
# are for tests.
ipmiVmGuest() {
    if [ -n "${OC_VM_GUEST:-}" ]; then
        echo "$OC_VM_GUEST"
    else
        sysctl -n kern.vm_guest 2> /dev/null || :
    fi
}

ipmiDevice() { echo "${OC_IPMI_DEVICE:-/dev/ipmi0}"; }

# ipmi(4) loads at boot: ipmi_load="YES" in loader.conf(.local) is honoured
# as is, else ipmi joins kld_list (once).
ipmiPersist() {
    for ipF in ${OC_IPMI_LOADER_CONFS:-/boot/loader.conf /boot/loader.conf.local}; do
        if [ -f "$ipF" ] \
            && grep -Eq '^[[:space:]]*ipmi_load[[:space:]]*=[[:space:]]*"?[Yy][Ee][Ss]"?[[:space:]]*(#.*)?$' "$ipF" 2> /dev/null; then
            info "ipmi_load=\"YES\" in $ipF loads ipmi(4) at boot — kld_list left alone"
            return 0
        fi
    done
    ipList="$(sysrc -n kld_list 2> /dev/null)" || ipList=""
    for ipMod in $ipList; do
        case "$ipMod" in
            ipmi | ipmi.ko | */ipmi.ko)
                info "ipmi already in kld_list (loads at boot)"
                return 0 ;;
        esac
    done
    if run sysrc -q kld_list+=" ipmi" > /dev/null; then
        ok "ipmi added to kld_list in rc.conf (loads at boot)"
    else
        warn "could not add ipmi to kld_list — ipmi(4) will not load at the next boot, and hardware sensors stop being reported until it is loaded (sysrc kld_list+=\" ipmi\")"
    fi
}

configureIpmi() {
    step "IPMI (BMC hardware sensors)"

    if [ "$SKIP_IPMI" -eq 1 ]; then
        info "skipped (--skip-ipmi)"
        return 0
    fi

    ipGuest="$(ipmiVmGuest)"
    if [ "$ipGuest" != "none" ]; then
        info "virtual machine (kern.vm_guest=${ipGuest:-unknown}) — no BMC, ipmi(4) not loaded"
        return 0
    fi

    ipDev="$(ipmiDevice)"
    if kldstat -q -n ipmi 2> /dev/null || [ -e "$ipDev" ]; then
        if [ -e "$ipDev" ]; then
            ok "ipmi(4) loaded, BMC at $ipDev"
        else
            info "ipmi(4) loaded but $ipDev is missing — no BMC answered; hardware sensors are not reported"
        fi
        ipmiPersist
        return 0
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} kldload -n ipmi; if $ipDev appears add ipmi to kld_list (unless loader.conf sets ipmi_load), else kldunload ipmi" >&2
        return 0
    fi

    if ! kldload -n ipmi > /dev/null 2>&1; then
        warn "could not load ipmi(4) (kldload -n ipmi) — hardware sensors are not reported"
        return 0
    fi
    # The device can show up a moment after the module attaches.
    ipWait="${OC_IPMI_ATTACH_WAIT:-3}"
    while [ ! -e "$ipDev" ] && [ "$ipWait" -gt 0 ]; do
        sleep 1
        ipWait=$((ipWait - 1))
    done
    if [ -e "$ipDev" ]; then
        ok "ipmi(4) loaded, BMC at $ipDev"
        ipmiPersist
    else
        kldunload ipmi > /dev/null 2>&1 \
            || warn "could not unload ipmi(4) again (kldunload ipmi) — harmless, it is not added to kld_list"
        info "no BMC found ($ipDev did not appear) — ipmi(4) unloaded, hardware sensors are not reported"
    fi
}

# ── Kernel TLS crypto driver (ossl) ──────────────────────────────────────────
# ossl(4)'s AES-GCM code path on this CPU, from the CPUID flags the kernel
# printed at boot (/var/run/dmesg.boot, the last boot's lines; OC_DMESG_BOOT
# for tests), under ossl_cpuid()'s rule (sys/crypto/openssl/ossl_x86.c):
# AES-NI first, then AVX-512F/DQ/BW/VL + VAES + VPCLMULQDQ with OSXSAVE
# (ossl_vaes_vpclmulqdq_capable(), on the XCR0-masked bits) = avx512, else
# AVX + PCLMULQDQ + MOVBE = avx. Prints one line: avx512 | avx |
# none <missing flags, comma-separated> | no-aesni | unknown (no readable
# Features2 line). ossl's XCR0 checks themselves are not visible here.
# Byte-identical in scripts/health-check.sh (test-guarded).
osslAesGcmPath() {
    ogDmesg="${OC_DMESG_BOOT:-/var/run/dmesg.boot}"
    if [ ! -r "$ogDmesg" ]; then
        echo unknown
        return 0
    fi
    awk '
        function has(line, flag) {
            return index(line, "<" flag ",") || index(line, "," flag ",") \
                || index(line, "," flag ">") || index(line, "<" flag ">")
        }
        function need(flags,    n, i, f, miss) {
            n = split(flags, f, " ")
            miss = ""
            for (i = 1; i <= n; i++)
                if (!has(f2, f[i]) && !has(s1, f[i]) && !has(s2, f[i]))
                    miss = miss (miss == "" ? "" : ",") f[i]
            return miss
        }
        /^  Features2=/ { f2 = $0; s1 = ""; s2 = "" }
        /^  Structured Extended Features=/ { s1 = $0 }
        /^  Structured Extended Features2=/ { s2 = $0 }
        END {
            if (f2 == "") { print "unknown"; exit }
            if (!has(f2, "AESNI")) { print "no-aesni"; exit }
            if (need("OSXSAVE AVX512F AVX512DQ AVX512BW AVX512VL VAES VPCLMULQDQ") == "") {
                print "avx512"; exit
            }
            miss = need("AVX PCLMULQDQ MOVBE")
            if (miss == "") { print "avx"; exit }
            print "none " miss
        }' "$ogDmesg" 2> /dev/null || echo unknown
}

# The ossl_load the loader applies: it reads /boot/loader.conf, then
# /boot/loader.conf.local, and the LAST assignment wins (commented lines do
# not count; the value is compared case-insensitively). Prints "YES <file>"
# or "NO <file>" (the file holding that last assignment), nothing when
# neither file sets it. A NO only keeps the LOADER from loading ossl: rc.d/kld
# still loads whatever rc.conf's kld_list names. OC_OSSL_LOADER_CONFS for
# tests. Byte-identical in scripts/health-check.sh (test-guarded).
osslLoaderSetting() {
    olLast=""
    for olF in ${OC_OSSL_LOADER_CONFS:-/boot/loader.conf /boot/loader.conf.local}; do
        [ -f "$olF" ] || continue
        olVal="$(awk '
            /^[[:space:]]*ossl_load[[:space:]]*=/ {
                v = $0
                sub(/^[[:space:]]*ossl_load[[:space:]]*=[[:space:]]*"?/, "", v)
                sub(/[^A-Za-z].*$/, "", v)
                last = toupper(v)
                seen = 1
            }
            END { if (seen) print (last == "" ? "-" : last) }' "$olF" 2> /dev/null)" || olVal=""
        case "$olVal" in
            YES | NO) olLast="$olVal $olF" ;;
            ?*) olLast="" ;;
        esac
    done
    if [ -n "$olLast" ]; then
        echo "$olLast"
    fi
    return 0
}

# The installer's line for osslAesGcmPath (health-check.sh phrases its own).
osslReportAesGcmPath() {
    orPath="$(osslAesGcmPath)" || orPath=unknown
    case "$orPath" in
        avx512) info "ossl AES-GCM path: AVX-512 VAES" ;;
        avx) info "ossl AES-GCM path: AVX" ;;
        none\ *)
            orMissing="${orPath#none }"
            info "ossl AES-GCM path: none (missing: $orMissing; aesni keeps AES-GCM, ossl serves ChaCha20-Poly1305)" ;;
        no-aesni) warn "CPU (or VM CPU model) has no AES-NI — AES-GCM kTLS runs in cryptosoft (plain C)" ;;
        *) info "ossl AES-GCM path: unknown (no CPU feature lines in dmesg.boot)" ;;
    esac
}

# ossl(4) gives software kTLS OpenSSL's AES-GCM and ChaCha20-Poly1305
# assembly (pfoundation/opencache#415, #463). aesni(4) and ossl tie in
# crypto_select_driver(), so each NEW session goes to the one holding fewer
# sessions; an open session keeps its driver, which is why a load needs no
# drain. Persisted through rc.conf's kld_list, the pattern ipmiPersist uses:
# rc.d/kld loads it before netif, so before nginx's first session, aesni
# still registers first, a failed load at boot only logs, it is undone with
# `sysrc kld_list-=" ossl"`, and it does not depend on --skip-loader-conf or
# the managed loader.conf.local block.
#
# ossl_load in loader.conf(.local) is read as the loader applies it
# (osslLoaderSetting: loader.conf.local after loader.conf, the last
# uncommented assignment wins). YES is the boot path as is: kld_list is left
# alone. NO is the persistent opt-out (--skip-ossl skips one run only):
# nothing is loaded, and since rc.d/kld loads kld_list whatever the loader
# says, our own `ossl` word is removed from kld_list (config only; any other
# form, ossl.ko or a path, is someone else's: a warning names it). An ossl
# attached at that point stays until the next reboot.
#
# Attachment is read from dev.ossl.0's OID name only (sysctl -N): a dev.*
# VALUE read takes the newbus topology lock. A compiled-in ossl is told by
# the missing ossl.ko on kern.module_path, never by kldstat, which takes
# kld_sx. Never kldunload: crypto_unregister_all() sleeps until the driver's
# last session closes while holding kld_sx and the topology lock, and every
# later kldstat/kldload (this run's `kldload -n pf` included) would hang
# behind it. Every failure only warns. OC_OSSL_LOADER_CONFS /
# OC_KLD_MODULE_PATH / OC_DMESG_BOOT are for tests.

# The kld_list word that loads ossl (ossl, ossl.ko or a path to ossl.ko),
# nothing when none. An unset kld_list makes sysrc fail: empty.
osslKldListEntry() {
    okList="$(sysrc -n kld_list 2> /dev/null)" || okList=""
    for okMod in $okList; do
        case "$okMod" in
            ossl | ossl.ko | */ossl.ko)
                echo "$okMod"
                return 0 ;;
        esac
    done
    return 0
}

# ossl(4) loads at boot: ossl_load="YES" in loader.conf(.local) is honoured
# as is, else ossl joins kld_list (once). Never called under ossl_load="NO".
# $1: when it loads (default "at boot").
osslPersist() {
    opWhen="${1:-at boot}"
    opSetting="$(osslLoaderSetting)" || opSetting=""
    case "$opSetting" in
        YES\ *)
            info "ossl_load=\"YES\" in ${opSetting#YES } loads ossl(4) $opWhen — kld_list left alone"
            return 0 ;;
    esac
    opEntry="$(osslKldListEntry)" || opEntry=""
    if [ -n "$opEntry" ]; then
        info "ossl already in kld_list (loads $opWhen)"
        return 0
    fi
    if run sysrc -q kld_list+=" ossl" > /dev/null; then
        ok "ossl added to kld_list in rc.conf (loads $opWhen)"
    else
        warn "could not add ossl to kld_list — ossl(4) will not load at the next boot and kTLS falls back to aesni/cryptosoft (sysrc kld_list+=\" ossl\")"
    fi
}

# ossl_load="NO" in $1: nothing is loaded, and kld_list must not load it
# either. Only the plain `ossl` word (what osslPersist adds) is removed.
osslOptOut() {
    ooFile="$1"
    info "ossl_load=\"NO\" in $ooFile — ossl(4) opted out, not loaded (remove that line to opt back in)"
    ooEntry="$(osslKldListEntry)" || ooEntry=""
    if [ "$ooEntry" = "ossl" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            run sysrc -q kld_list-=" ossl"
        elif sysrc -q kld_list-=" ossl" > /dev/null 2>&1; then
            ok "ossl removed from kld_list (ossl_load=\"NO\" in $ooFile) — it no longer loads at boot"
        else
            warn "could not remove ossl from kld_list — it still loads at boot despite ossl_load=\"NO\" in $ooFile (sysrc kld_list-=\" ossl\")"
        fi
    elif [ -n "$ooEntry" ]; then
        warn "ossl_load=\"NO\" in $ooFile, but kld_list still loads $ooEntry at boot — remove it: sysrc kld_list-=\" $ooEntry\""
    fi
    if sysctl -N dev.ossl.0.%desc > /dev/null 2>&1; then
        info "ossl(4) stays attached until the next shutdown -r now — never kldunload it while nginx serves"
    fi
    return 0
}

# kern.module_path (OC_KLD_MODULE_PATH for tests); empty when unreadable.
osslModulePath() {
    if [ -n "${OC_KLD_MODULE_PATH:-}" ]; then
        echo "$OC_KLD_MODULE_PATH"
    else
        sysctl -n kern.module_path 2> /dev/null || :
    fi
}

# The first ;-separated kern.module_path directory holding ossl.ko; 1 if none.
osslModuleFile() {
    omPath="$(osslModulePath)" || omPath=""
    omIfs="$IFS"
    IFS=';'
    for omDir in $omPath; do
        if [ -n "$omDir" ] && [ -f "$omDir/ossl.ko" ]; then
            IFS="$omIfs"
            echo "$omDir/ossl.ko"
            return 0
        fi
    done
    IFS="$omIfs"
    return 1
}

configureOssl() {
    step "Kernel TLS crypto driver (ossl)"

    if [ "$SKIP_OSSL" -eq 1 ]; then
        info "skipped (--skip-ossl)"
        return 0
    fi

    osSetting="$(osslLoaderSetting)" || osSetting=""
    case "$osSetting" in
        NO\ *)
            osslOptOut "${osSetting#NO }"
            return 0 ;;
    esac

    if sysctl -N dev.ossl.0.%desc > /dev/null 2>&1; then
        ok "ossl(4) attached"
        if osslModuleFile > /dev/null; then
            osslPersist
        else
            info "ossl is attached and kern.module_path has no ossl.ko — compiled into the kernel; no kld_list entry needed"
        fi
        osslReportAesGcmPath
        return 0
    fi

    if ! osslModuleFile > /dev/null; then
        osPath="$(osslModulePath)" || osPath=""
        warn "ossl.ko not found in ${osPath:-kern.module_path} — a custom or stripped kernel; kTLS stays on aesni/cryptosoft. Restore it from the running kernel's own release; the installer never installs kernel files."
        return 0
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} kldload -n ossl; add ossl to kld_list (unless loader.conf sets ossl_load)" >&2
        osslReportAesGcmPath
        return 0
    fi

    if kldload -n ossl > /dev/null 2>&1; then
        ok "ossl(4) loaded — new kTLS sessions now choose between aesni and ossl; open sessions keep their driver"
        osslPersist
        osslReportAesGcmPath
        return 0
    fi

    # A kernel installed but not booted yet: the module on disk is the new
    # kernel's and may not load into the running one, so it waits for the boot.
    osKernel="$(freebsd-version -k 2> /dev/null)" || osKernel=""
    osRunning="$(freebsd-version -r 2> /dev/null)" || osRunning=""
    if [ -n "$osKernel" ] && [ -n "$osRunning" ] && [ "$osKernel" != "$osRunning" ]; then
        warn "could not load ossl(4) (kldload -n ossl) — the installed kernel ($osKernel) is not the running one ($osRunning), and its module may not load into the running kernel; kTLS stays on aesni/cryptosoft until the reboot"
        osslPersist "at the next boot"
        return 0
    fi
    warn "could not load ossl(4) (kldload -n ossl) — kTLS stays on aesni/cryptosoft; nothing persisted"
    return 0
}

# ── Time sync (NTP) ──────────────────────────────────────────────────────────
# TLS validity, cache freshness/age math and every log and metric timestamp
# ride on the wall clock, and nothing else in the stack keeps it right. Base
# ntpd is used — it ships with FreeBSD, so there is no package to fetch — with
# the stock /etc/ntp.conf (FreeBSD pool, modify/query refused).
#
# Deliberately conservative on a host someone else already set up:
#   * a chronyd or openntpd the hosting provider enabled is LEFT IN CHARGE —
#     two daemons disciplining one clock fight each other;
#   * an existing /etc/ntp.conf is never rewritten (a provider may point it at
#     their own servers); one is written only when the file is missing;
#   * a running ntpd is never restarted.
#
# ntpd_sync_on_start=YES makes rc.d/ntpd pass -g, so a clock that is far off
# at boot is STEPPED once instead of ntpd refusing to correct it.

# Sets CLOCK_DAEMON (ntpd|chronyd|openntpd|none), CLOCK_SYNCED
# (yes|no|unknown) and CLOCK_OFFSET_MS (empty when not reported; positive =
# local clock behind). Read-only. Same logic as scripts/health-check.sh.
readClockState() {
    CLOCK_DAEMON=none; CLOCK_SYNCED=unknown; CLOCK_OFFSET_MS=""

    if pgrep -x chronyd > /dev/null 2>&1; then
        CLOCK_DAEMON=chronyd
        rec="$(chronyc -c tracking 2> /dev/null | head -1)"
        [ -n "$rec" ] || return 0
        if printf '%s\n' "$rec" | awk -F, '$14 == "Not synchronised" || $3 + 0 == 0 { exit 0 } { exit 1 }'; then
            CLOCK_SYNCED=no
        else
            CLOCK_SYNCED=yes
            CLOCK_OFFSET_MS="$(printf '%s\n' "$rec" | awk -F, '{ printf "%.3f", $5 * 1000 }')"
        fi
        return 0
    fi

    # base ntpd and OpenNTPD share the process name.
    if pgrep -x ntpd > /dev/null 2>&1; then
        CLOCK_DAEMON=ntpd
        rv="$(ntpq -c rv 2> /dev/null || true)"
        stratum="$(printf '%s\n' "$rv" | tr ',' '\n' | sed -n 's/^[[:space:]]*stratum=\([0-9][0-9]*\).*/\1/p' | head -1)"
        if [ -n "$stratum" ]; then
            if [ "$stratum" -ge 16 ] || printf '%s\n' "$rv" | grep -qE 'leap_alarm|sync_unspec'; then
                CLOCK_SYNCED=no
            else
                CLOCK_SYNCED=yes
                CLOCK_OFFSET_MS="$(printf '%s\n' "$rv" | tr ',' '\n' | sed -n 's/^[[:space:]]*offset=\([-+0-9.][0-9.]*\).*/\1/p' | head -1)"
            fi
            return 0
        fi
        if st="$(ntpctl -s status 2> /dev/null)"; then
            CLOCK_DAEMON=openntpd
            case "$st" in
                *"clock synced"*) CLOCK_SYNCED=yes ;;
                *"clock unsynced"*) CLOCK_SYNCED=no ;;
            esac
        fi
        return 0
    fi

    # No daemon: the kernel's own discipline state (code 5 = TIME_ERROR).
    if command -v ntptime > /dev/null 2>&1; then
        case "$(ntptime 2> /dev/null || true)" in
            *"returns code 5"*) CLOCK_SYNCED=no ;;
            *"returns code "[0-4]*) CLOCK_SYNCED=yes ;;
        esac
    fi
}

# rc.conf enable knob for a daemon, normalised to YES or empty.
rcEnabled() {
    case "$(sysrc -n "${1}_enable" 2> /dev/null)" in
        [Yy][Ee][Ss] | [Tt][Rr][Uu][Ee] | [Oo][Nn] | 1) echo YES ;;
    esac
}

describeClock() {
    case "$CLOCK_SYNCED" in
        yes) echo "synchronised ($CLOCK_DAEMON${CLOCK_OFFSET_MS:+, offset ${CLOCK_OFFSET_MS} ms})" ;;
        no) echo "NOT synchronised ($CLOCK_DAEMON)" ;;
        *) echo "sync state unreadable ($CLOCK_DAEMON)" ;;
    esac
}

configureNtp() {
    step "Time sync (NTP)"

    if [ "$SKIP_NTP" -eq 1 ]; then
        info "skipped (--skip-ntp)"
        return 0
    fi

    other=""
    [ -n "$(rcEnabled chronyd)" ] && other="chronyd"
    [ -n "$(rcEnabled openntpd)" ] && other="${other:+$other, }openntpd"
    if [ -n "$other" ]; then
        info "$other is enabled in rc.conf — leaving time sync to it (base ntpd not enabled)"
        if [ -n "$(rcEnabled ntpd)" ]; then
            warn "ntpd_enable=YES as well — two daemons will fight over the clock. Keep one: sysrc ntpd_enable=NO && service ntpd stop"
        fi
    else
        if [ ! -x /usr/sbin/ntpd ]; then
            warn "/usr/sbin/ntpd is missing (world built WITHOUT_NTP?) — NOT configuring time sync. Install and enable net/chrony instead."
            return 0
        fi

        if [ ! -f /etc/ntp.conf ]; then
            if [ "$DRY_RUN" -eq 1 ]; then
                echo "    ${C_YELLOW}dry-run${C_RESET} write /etc/ntp.conf (FreeBSD default: pool 0.freebsd.pool.ntp.org)" >&2
            else
                cat > /etc/ntp.conf <<- 'EOF'
				# Written by install-freebsd.sh because /etc/ntp.conf was missing.
				# Mirrors the FreeBSD default; edit freely — it is never overwritten.
				tos minclock 3 maxclock 6
				pool 0.freebsd.pool.ntp.org iburst
				restrict default limited kod nomodify notrap noquery nopeer
				restrict source  limited kod nomodify notrap noquery
				restrict 127.0.0.1
				restrict ::1
				leapfile "/var/db/ntpd.leap-seconds.list"
				EOF
                ok "/etc/ntp.conf was missing — wrote the FreeBSD default"
            fi
        else
            info "/etc/ntp.conf present — left as is"
        fi

        run sysrc -q ntpd_enable=YES > /dev/null
        run sysrc -q ntpd_sync_on_start=YES > /dev/null
        ok "ntpd enabled in rc.conf (ntpd_sync_on_start=YES)"

        if service ntpd status > /dev/null 2>&1; then
            ok "ntpd already running — not restarted"
        else
            info "starting ntpd (a clock that is far off is stepped once)"
            svc start ntpd
        fi
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        info "dry-run: would wait up to 60s for the clock to synchronise"
        return 0
    fi

    # ntpd reports unsynchronised until its first clock update — with iburst
    # against the pool that is typically 10-40s. Not fatal either way: the
    # node serves regardless, and health-check.sh / prefix-monitor keep
    # watching.
    i=0
    while :; do
        readClockState
        [ "$CLOCK_SYNCED" = "yes" ] && break
        [ "$i" -ge 60 ] && break
        sleep 5; i=$((i + 5))
    done
    if [ "$CLOCK_SYNCED" = "yes" ]; then
        ok "clock $(describeClock)"
    else
        warn "clock $(describeClock) after ${i}s — normal right after ntpd starts; re-check with scripts/health-check.sh. If it persists, check that outbound UDP 123 is not filtered upstream: ntpq -p"
    fi
}

# ── Timezone (UTC) ───────────────────────────────────────────────────────────
# A PoP runs on UTC (pfoundation/opencache#256). nginx names every hourly
# access log after its local clock, and the cleanup job reads those names as
# UTC hours; error.log, cron (the daily GeoIP update at 06:MM), syslog and
# BIRD's log follow the host zone too. Every install and upgrade therefore
# points /etc/localtime at the UTC zone file (a symlink, as tzsetup(8) makes
# it), records `UTC` in /var/db/zoneinfo (the zone `tzsetup -r` reinstalls
# after a zoneinfo update) and removes /etc/wall_cmos_clock, so the kernel
# keeps the hardware clock in UTC too. There is no opt-out. rc.d/opencache_nginx
# starts nginx with TZ=UTC on top of this, so a later hand edit of the zone
# cannot move the access-log hours again. OC_LOCALTIME, OC_ZONEINFO_DIR,
# OC_ZONEINFO_DB, OC_WALL_CMOS_CLOCK and OC_NGINX_PIDFILE override the paths
# (tests).
localtimePath() { echo "${OC_LOCALTIME:-/etc/localtime}"; }
zoneinfoDirPath() { echo "${OC_ZONEINFO_DIR:-/usr/share/zoneinfo}"; }
zoneinfoDbPath() { echo "${OC_ZONEINFO_DB:-/var/db/zoneinfo}"; }
wallCmosClockPath() { echo "${OC_WALL_CMOS_CLOCK:-/etc/wall_cmos_clock}"; }
nginxPidfilePath() { echo "${OC_NGINX_PIDFILE:-/var/run/nginx.pid}"; }

# 0 when the TZ value $1 keeps UTC: offset +0000 now AND half a year from now,
# so a zone with summer time is not UTC in either season (Europe/London is
# +0000 all winter). `:<path>` names a zone file. A name libc does not know is
# UTC to it, and so here. FreeBSD date(1) first (-r takes epoch seconds), GNU
# date as the fallback (dev hosts). Same rule as tzIsUtc in
# scripts/health-check.sh (test-guarded).
tzIsUtc() {
    tiuNow="$(date +%s)"
    for tiuAt in "$tiuNow" "$((tiuNow + 15778800))"; do
        tiuOff="$(TZ="$1" date -j -r "$tiuAt" +%z 2> /dev/null \
            || TZ="$1" date -d "@$tiuAt" +%z 2> /dev/null || true)"
        case "$tiuOff" in
            +0000 | -0000) ;;
            *) return 1 ;;
        esac
    done
    return 0
}

# The host zone's name, for messages: the symlink's target below zoneinfo/,
# else the name tzsetup recorded, else what /etc/localtime is.
hostZoneName() {
    hznLocaltime="$(localtimePath)"
    if [ -L "$hznLocaltime" ]; then
        readlink "$hznLocaltime" 2> /dev/null | sed 's|^.*/zoneinfo/||'
    elif [ -e "$hznLocaltime" ] && [ -s "$(zoneinfoDbPath)" ]; then
        echo "$(sed -n 1p "$(zoneinfoDbPath)") (a copied zone file)"
    elif [ -e "$hznLocaltime" ]; then
        echo "a copied zone file"
    else
        echo "UTC (no $hznLocaltime)"
    fi
}

configureTimezone() {
    step "Timezone (UTC)"
    TIMEZONE_CHANGED=0
    ctzLocaltime="$(localtimePath)"
    ctzUtc="$(zoneinfoDirPath)/UTC"
    ctzDb="$(zoneinfoDbPath)"
    ctzWas="$(hostZoneName)"
    ctzWasUtc=0
    if tzIsUtc ":$ctzLocaltime"; then ctzWasUtc=1; fi

    if [ ! -f "$ctzUtc" ]; then
        if [ "$ctzWasUtc" -eq 1 ]; then
            info "$ctzUtc is missing (world built WITHOUT_ZONEINFO?) — host timezone left as is ($ctzWas, which keeps UTC)"
        else
            warn "$ctzUtc is missing (world built WITHOUT_ZONEINFO?) — the host stays on $ctzWas: nginx runs on UTC regardless (TZ=UTC), cron and syslog do not"
        fi
        return 0
    fi

    ctzLinked=0
    if [ -L "$ctzLocaltime" ] && [ "$(readlink "$ctzLocaltime" 2> /dev/null || true)" = "$ctzUtc" ]; then
        ctzLinked=1
    fi
    if [ "$ctzLinked" -eq 1 ]; then
        ok "host timezone is UTC"
    elif ! run ln -sfn "$ctzUtc" "$ctzLocaltime"; then
        warn "could not point $ctzLocaltime at $ctzUtc — the host stays on $ctzWas: nginx runs on UTC regardless (TZ=UTC), cron and syslog do not"
        return 0
    elif [ "$ctzWasUtc" -eq 1 ]; then
        ok "host timezone: $ctzWas -> UTC (the same clock)"
    else
        TIMEZONE_CHANGED=1
        ok "host timezone: $ctzWas -> UTC"
    fi

    if [ "$(sed -n 1p "$ctzDb" 2> /dev/null || true)" != "UTC" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "    ${C_YELLOW}dry-run${C_RESET} write UTC to $ctzDb" >&2
        elif { mkdir -p "$(dirname "$ctzDb")" && printf 'UTC\n' > "$ctzDb"; } 2> /dev/null; then
            info "recorded UTC in $ctzDb (the zone tzsetup -r reinstalls)"
        else
            warn "could not record UTC in $ctzDb — a later 'tzsetup -r' would reinstall the zone it names"
        fi
    fi

    # The hardware clock: with this file the kernel reads and writes it in
    # local time (adjkerntz). Without it the kernel writes UTC from now on;
    # should the next boot still read the old local time, ntpd_sync_on_start
    # steps the clock once.
    ctzCmos="$(wallCmosClockPath)"
    if [ -e "$ctzCmos" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "    ${C_YELLOW}dry-run${C_RESET} rm $ctzCmos; sysctl machdep.wall_cmos_clock=0" >&2
        elif rm -f "$ctzCmos" 2> /dev/null && [ ! -e "$ctzCmos" ]; then
            sysctl machdep.wall_cmos_clock=0 > /dev/null 2>&1 || true
            ok "hardware clock kept in UTC from now on (removed $ctzCmos)"
        else
            warn "could not remove $ctzCmos — the kernel keeps the hardware clock in local time"
        fi
    fi

    # A running daemon keeps the zone it read at start. nginx is restarted
    # with the other services; BIRD is never restarted for this (it would drop
    # the BGP session), so its log is UTC from its next restart.
    if [ "$TIMEZONE_CHANGED" -eq 1 ]; then
        for ctzSvc in syslogd cron; do
            if service "$ctzSvc" status > /dev/null 2>&1; then
                svc restart "$ctzSvc"
            fi
        done
        info "syslogd and cron restarted on UTC; nginx follows with the service restarts; BIRD logs in UTC from its next restart"
    fi
}

# The TZ in the running nginx master's environment, printed. Returns 1 when
# its environment has none, 2 when it cannot be read (no pidfile, no live
# master, no procstat). procstat -e prints a header line, then the pid, the
# command and every NAME=value separated by spaces. Same reading as
# scripts/health-check.sh.
nginxMasterTz() {
    nmtPid="$(sed -n 1p "$(nginxPidfilePath)" 2> /dev/null || true)"
    case "$nmtPid" in
        "" | *[!0-9]*) return 2 ;;
    esac
    # ps(1), not kill -0: a stale pidfile can name a recycled pid.
    ps -p "$nmtPid" -o command= 2> /dev/null | grep -q nginx || return 2
    nmtEnv="$(procstat -e "$nmtPid" 2> /dev/null)" || return 2
    [ -n "$nmtEnv" ] || return 2
    nmtTz="$(printf '%s\n' "$nmtEnv" | sed 1d | tr ' \t' '\n\n' | grep '^TZ=' | tail -n 1 || true)"
    [ -n "$nmtTz" ] || return 1
    printf '%s\n' "${nmtTz#TZ=}"
}

# 0 when the running nginx master must be RESTARTED, not reloaded, to run on
# UTC (a reload keeps the master's environment, so a TZ other than UTC
# survives it; nginx re-reads /etc/localtime at a reload): it runs with a TZ
# that is not UTC, or it has no TZ (started before rc.d/opencache_nginx
# pinned TZ=UTC) and this run moved the host off a zone that is not UTC. A
# master without TZ on a host that already kept UTC is left alone: it runs on
# UTC, and its next restart pins TZ=UTC. Sets NGINX_TZ_REASON.
nginxNeedsUtcRestart() {
    NGINX_TZ_REASON=""
    if nnuTz="$(nginxMasterTz)"; then
        if tzIsUtc "$nnuTz"; then
            return 1
        fi
        NGINX_TZ_REASON="it runs with TZ=$nnuTz"
        return 0
    fi
    [ "$TIMEZONE_CHANGED" -eq 1 ] || return 1
    NGINX_TZ_REASON="it started on the previous host timezone"
    return 0
}

# ── Cache mount hardening (nosuid / noexec) ──────────────────────────────────
# FreeBSD's nightly periodic(8) security run walks every ufs/zfs mount on the
# host twice — once for setuid files, once for negative group permissions:
#
#   /etc/periodic/security/100.chksetuid
#   /etc/periodic/security/110.neggrpperm
#
# Both build their target list with the SAME expression:
#
#   MP=`mount -t ufs,zfs | awk '$0 !~ /no(suid|exec)/ { ...print mountpoint... }'`
#   find -sx $MP ...
#
# so a mount is skipped if — and only if — `nosuid` or `noexec` appears in its
# option string. A cache disk without either is therefore fully walked by find
# every night: on a PoP holding tens of millions of cache objects that is a
# multi-HOUR metadata storm at high CPU, competing with live traffic and with
# nginx's own cache loader, repeating daily and overlapping itself. One
# observed node spent 14.5 hours at 80% CPU on a single run.
#
# Marking the cache mounts nosuid+noexec removes them from that scan and is the
# correct posture independently: a cache store holds response bodies and must
# never hold an executable, let alone a setuid one. It is NOT the same as
# disabling the periodic check (`daily_status_security_chksetuid_enable=NO`),
# which would also stop covering the root filesystem — the part that matters.
#
# Applied live, and persisted: UFS via `mount -u` plus a rewrite of the fstab
# options field, ZFS via dataset properties (leaf datasets only).
cacheMountIsExcluded() {
    # Replicates the periodic(8) filter verbatim so this answers the real
    # question — "would tonight's scan skip this mount?" — rather than a proxy
    # for it. Exits 0 (success) when the mount is NOT in the scan list.
    mount -t ufs,zfs 2> /dev/null | awk -v mp="$1" '
        $0 !~ /no(suid|exec)/ {
            sub(/^.* on \//, "/")
            sub(/ \(.*\)/, "")
            if ($0 == mp) found = 1
        }
        END { exit(found ? 1 : 0) }
    '
}

# OC_FSTAB overrides the fstab the cache mounts are persisted to (tests).
fstabPath() { echo "${OC_FSTAB:-/etc/fstab}"; }
# Set once this run has removed the temp files earlier runs left next to it.
FSTAB_STALE_TEMPS_REMOVED=0

# fsync(1) when the system has it (FreeBSD base does; Linux test hosts do not).
fsyncIfAvailable() {
    command -v fsync > /dev/null 2>&1 || return 0
    fsync "$1"
}

# Field $2 (1 source, 3 fstype, 4 options) of mountpoint $1 in `mount -p`: the
# later entry of two stacked at one point, as in mountOfPath.
mountField() {
    mount -p 2> /dev/null | awk -v m="$1" -v f="$2" '$2 == m { v = $f } END { print v }'
}

# Add nosuid,noexec to the OPTIONS field of the fstab line for one mountpoint.
#
# Deliberately narrow: it edits field 4 of the line whose mountpoint matches and
# nothing else, leaving the device, dump and pass fields exactly as the operator
# wrote them, and it never APPENDS a line — an fstab entry we did not find is an
# entry we must not invent. Cache-disk fstab lines are operator-owned (see
# newSetup.md); the tmpfs lines this installer manages are handled separately by
# ensureTmpfs. Every line naming the mountpoint is edited (a noauto alternative
# too), the edited line's separators become tabs, and a missing final newline is
# added — all harmless to fstab(5).
#
# The edit goes to a temp file next to the fstab, given its owner and mode,
# fsync'ed and renamed over it: a crash leaves the old or the new file, never
# half of one (without the fsync, soft updates could commit the rename before
# the data). On a failure the fstab is untouched and the temp file is left for
# inspection; the first edit of the next run removes such leftovers, so a
# failure that repeats every upgrade leaves only the last run's.
hardenFstabOptions() {
    mp="$1"
    fstab="$(fstabPath)"
    # A symlinked fstab is edited where it lives; the rename must not replace the link.
    if [ -L "$fstab" ]; then
        fstab="$(realpath "$fstab" 2> /dev/null || printf '%s' "$fstab")"
    fi
    if [ ! -f "$fstab" ]; then
        warn "no $fstab — nosuid,noexec on $mp will not survive a reboot"
        return 0
    fi
    if awk -v m="$mp" '!/^[[:space:]]*#/ && $2 == m && $4 ~ /(^|,)(nosuid|noexec)(,|$)/ { f = 1 }
                       END { exit(f ? 0 : 1) }' "$fstab"; then
        return 0 # already persisted
    fi
    if ! awk -v m="$mp" '!/^[[:space:]]*#/ && NF >= 4 && $2 == m { f = 1 } END { exit(f ? 0 : 1) }' "$fstab"; then
        warn "$mp has no $fstab entry — nosuid,noexec will be lost at reboot (see newSetup.md)"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} add nosuid,noexec to the $fstab options for $mp" >&2
        return 0
    fi
    if [ "$FSTAB_STALE_TEMPS_REMOVED" -eq 0 ]; then
        FSTAB_STALE_TEMPS_REMOVED=1
        for fstabStale in "$fstab".opencache.??????; do
            if [ -f "$fstabStale" ] && [ ! -L "$fstabStale" ]; then
                rm -f "$fstabStale"
            fi
        done
    fi
    if ! fstabTmp="$(mktemp "$fstab.opencache.XXXXXX")"; then
        warn "could not create a temp file next to $fstab — add nosuid,noexec to the options of $mp by hand"
        return 0
    fi
    fstabIds="$(dirIdsMode "$fstab")"
    fstabOwner="$(printf '%s\n' "$fstabIds" | awk 'NF == 5 { print $1 ":" $2 }')"
    fstabMode="$(printf '%s\n' "$fstabIds" | awk 'NF == 5 { print $3 }')"
    if awk -v m="$mp" '
        BEGIN { OFS = "\t" }
        /^[[:space:]]*#/ || NF < 4 { print; next }
        $2 != m { print; next }
        {
            opts = $4
            if (opts !~ /(^|,)nosuid(,|$)/) opts = opts ",nosuid"
            if (opts !~ /(^|,)noexec(,|$)/) opts = opts ",noexec"
            $4 = opts
            print
        }
    ' "$fstab" > "$fstabTmp" \
        && { [ -z "$fstabOwner" ] || chown "$fstabOwner" "$fstabTmp"; } \
        && chmod "${fstabMode:-0644}" "$fstabTmp" \
        && fsyncIfAvailable "$fstabTmp" \
        && mv -f "$fstabTmp" "$fstab"; then
        ok "persisted nosuid,noexec for $mp to $fstab"
    else
        warn "could not replace $fstab — it is unchanged; the edited copy is $fstabTmp. Add nosuid,noexec to the options of $mp by hand"
    fi
}

# Prints why `zfs set setuid=off exec=off` on dataset $1 would reach more than
# the one cache mount, and exits 0; exits 1 when it is safe: not a pool root,
# and no child filesystems. A dataset passes an inherited setuid/exec down to
# every descendant — on inf3-lon1-71 the pool root `zroot` is mounted at /zroot,
# and / itself (zroot/ROOT/default) inherits exec from it. scripts/health-check.sh
# applies the same rule (test-guarded).
zfsDatasetReach() {
    case "$1" in
        */*) ;;
        *)
            echo "$1 is a pool root: zfs set on it reaches every dataset of the pool"
            return 0
            ;;
    esac
    zdrCount="$(zfs list -H -o name -r -t filesystem "$1" 2> /dev/null | wc -l | tr -d ' ')"
    case "$zdrCount" in
        1) return 1 ;;
        0) echo "zfs list cannot read $1" ;;
        *) echo "$1 has child datasets: zfs set on it reaches them too" ;;
    esac
    return 0
}

# $1 = mountpoint, $2 = the cache directory that put it here (none for a
# convention mount). Every caller goes through the keep-exec guard here, the
# /mnt/nvme-<i> / /mnt/hdd-<i> convention mounts included: such a mount is
# never touched, its fstab line neither. A failed remount or property set only
# warns: hardening is never worth aborting an install or upgrade for, and the
# check below reports the result.
hardenCacheMount() {
    mp="$1"
    holds="${2:-}"
    fstype="$(mountField "$mp" 3)"
    src="$(mountField "$mp" 1)"
    mopts="$(mountField "$mp" 4)"
    hcmAt="${holds:+ (holds $holds)}"

    if hcmKeep="$(cacheMountKeepsExec "$mp")"; then
        if [ -n "$holds" ]; then
            hcmFix="move the zone to a dedicated disk"
        else
            hcmFix="move ${hcmKeep%% \(*} off the cache disk"
        fi
        cacheMountIsExcluded "$mp" \
            || warn "cache mount $mp$hcmAt stays in the nightly setuid scan — $hcmKeep is on it and must keep exec, so it is not hardened ($hcmFix)"
        return 0
    fi

    if cacheMountIsExcluded "$mp"; then
        # Outside tonight's scan already; a UFS mount must stay out after a
        # reboot too (hardened by hand without the fstab, say).
        if [ "$fstype" = ufs ]; then
            hardenFstabOptions "$mp"
        fi
        return 0
    fi

    case "$fstype" in
        zfs)
            if hcmReach="$(zfsDatasetReach "$src")"; then
                warn "cache mount $mp$hcmAt stays in the nightly setuid scan — $hcmReach, so it is not hardened (give the zone a dataset of its own, e.g. zfs create $src/opencache)"
                return 0
            fi
            [ -z "$holds" ] || info "cache mount: $mp (holds $holds) — in the nightly setuid scan, hardening (nosuid,noexec)"
            # Per-dataset, not by inheritance: a child dataset can carry its own
            # local or temporary value that the parent's setting never reaches.
            if ! { run zfs set setuid=off "$src" && run zfs set exec=off "$src"; }; then
                warn "zfs set setuid=off exec=off $src failed — $mp stays in the nightly setuid scan"
                return 0
            fi
            # A property supplied at MOUNT time is recorded with source
            # `temporary` and outranks the persistent one until the dataset is
            # remounted — `zfs set` appears to succeed and changes nothing.
            if [ "$(zfs get -H -o source setuid "$src" 2> /dev/null)" = "temporary" ]; then
                warn "$src: setuid is overridden by a temporary (mount-time) option — the persistent property is set, but only a remount will apply it"
            fi
            ;;
        ufs)
            [ -z "$holds" ] || info "cache mount: $mp (holds $holds) — in the nightly setuid scan, hardening (nosuid,noexec)"
            # Live, without unmounting. An update clears every flag it is not
            # given, so `current` re-specifies the ones in force (a bare
            # `-o nosuid,noexec` dropped noatime until the next reboot). But
            # mount(8) also adds `noro` to every update without -r, which beats
            # the `ro` that `current` expands to: a read-only mount needs -r or
            # it comes back read-write.
            case ",$mopts," in
                *,ro,*) set -- -u -r -o current,nosuid,noexec "$mp" ;;
                *) set -- -u -o current,nosuid,noexec "$mp" ;;
            esac
            if ! run mount "$@"; then
                warn "mount $* failed — it stays in the nightly setuid scan"
                return 0
            fi
            hardenFstabOptions "$mp"
            ;;
        '')
            warn "$mp is not in the mount table — skipping nosuid/noexec"
            return 0
            ;;
        *)
            # Not scanned by periodic(8) at all (it filters -t ufs,zfs).
            return 0
            ;;
    esac

    # Verify against the periodic filter itself rather than trusting the set.
    if cacheMountIsExcluded "$mp"; then
        ok "$mp excluded from the nightly setuid scan (nosuid,noexec)"
    elif [ "$DRY_RUN" -eq 0 ]; then
        warn "$mp is STILL in the nightly periodic(8) setuid scan — 'find' will walk the whole cache tree every night. Check: mount | grep ' $mp '"
    fi
}

# The convention mounts are not the only cache stores: a nodeConfig can put a
# zone on any mount (/mnt/ssd-<i>, a legacy single-disk /nginx_cache), and
# those were left in the nightly scan (pfoundation/opencache#257). So every
# mount holding a cache directory the generated set declares is hardened too.
# The directories are the second field of each proxy_cache_path line, the same
# set scripts/health-check.sh reads; with no generated set yet (a fresh
# install before the watcher's first cycle) there are none, and deployServices
# runs this again once there is. Mounts are hardened only: their ownership
# stays the operator's.
configuredCacheDirs() {
    grep -hE '^[[:space:]]*proxy_cache_path[[:space:]]' "$INSTALL_DIR"/nginx/generated/*.conf 2> /dev/null \
        | awk '{print $2}' | sed 's/;$//' | sort -u
}

# The mountpoint a path lives on, from the mount table's text: the longest
# mountpoint that is the path itself or one of its parents (the later entry of
# two stacked at the same point). An existing path is resolved first, so a
# zone reached through a symlink counts for the disk it is on; one nginx has
# not created yet is taken as written. A zone behind a nullfs mount resolves to
# the nullfs mount, which is not hardened (the miss is safe). The same function
# is in scripts/health-check.sh (test-guarded).
mountOfPath() {
    mopPath="$(realpath "$1" 2> /dev/null || printf '%s' "$1")"
    mount -p 2> /dev/null | awk -v d="$mopPath" '
        $2 == "/" || $2 == d || index(d, $2 "/") == 1 {
            if (length($2) >= length(mp)) mp = $2
        }
        END { if (mp != "") print mp }'
}

# Paths whose filesystem must keep exec and setuid: the base system and the
# package tree, home directories, the scratch directories builds run in
# (build-nginx-freebsd.sh configures nginx under /var/tmp) and this install
# (rc.d executes its launchers). A mount that is one of them or a parent of one
# is never hardened, even when it holds a cache directory — each path as
# written, then where it really lives, so an install dir or /usr/local
# symlinked onto a cache disk keeps that disk executable. Prints the first such
# path on the mount; exits 1 when there is none. The same function is in
# scripts/health-check.sh, with $ROOT for $INSTALL_DIR (test-guarded).
cacheMountKeepsExec() {
    if [ "$1" = / ]; then
        echo /
        return 0
    fi
    for ckePass in written real; do
        for ckePath in /bin /boot /etc /home /lib /libexec /root /sbin /tmp /usr /usr/home /usr/local /var /var/tmp "$INSTALL_DIR"; do
            ckeAt="$ckePath"
            if [ "$ckePass" = real ]; then
                ckeAt="$(realpath "$ckePath" 2> /dev/null)" || continue
            fi
            case "$ckeAt/" in
                "$1"/*)
                    if [ "$ckeAt" = "$ckePath" ]; then
                        echo "$ckePath"
                    else
                        echo "$ckePath (-> $ckeAt)"
                    fi
                    return 0
                    ;;
            esac
        done
    done
    return 1
}

# $@ = mounts the caller already handled (the convention ones).
hardenConfiguredCacheMounts() {
    hcmDone=" $* "
    for hcmDir in $(configuredCacheDirs); do
        hcmMp="$(mountOfPath "$hcmDir")"
        [ -n "$hcmMp" ] || continue
        case "$hcmDone" in
            *" $hcmMp "*) continue ;;
        esac
        hcmDone="$hcmDone$hcmMp "
        # A zone on / has no cache disk of its own, and / is never touched.
        [ "$hcmMp" = / ] && continue
        # periodic(8) walks ufs and zfs only: a tmpfs (the memory tier),
        # nullfs, nfs or devfs mount is not in the scan, and not touched.
        case "$(mountField "$hcmMp" 3)" in
            ufs | zfs) ;;
            *) continue ;;
        esac
        hardenCacheMount "$hcmMp" "$hcmDir"
    done
}

# ── Cache disk scan ──────────────────────────────────────────────────────────
# Convention: dedicated cache disks are mounted at /mnt/nvme-<i> and
# /mnt/hdd-<i>. The disks are used at their real paths, so all this must do is
# find them, hand them to the nginx user, harden the mount, and tell the
# operator what the KVS nodeConfig should reference. Then every other mount
# the generated set keeps a cache zone on is hardened (ownership untouched).
scanCacheDisks() {
    step "Cache disks"

    found=""
    for mp in $(mount -p 2> /dev/null | awk '{print $2}'); do
        case "$mp" in
            /mnt/nvme-* | /mnt/hdd-*)
                suffix="${mp##*-}"
                case "$suffix" in
                    '' | *[!0-9]*) continue ;;
                esac
                found="$found $mp"
                ;;
        esac
    done

    if [ -z "$found" ]; then
        info "no /mnt/nvme-<i> or /mnt/hdd-<i> mounts found — caching under $INSTALL_DIR and /var/cache/nginx only"
    else
        for mp in $found; do
            if [ "$DRY_RUN" -eq 1 ]; then
                echo "    ${C_YELLOW}dry-run${C_RESET} chown nginx:nginx $mp (mode 750)"
            else
                chown nginx:nginx "$mp"
                chmod 750 "$mp"
            fi
            info "cache disk: $mp ($(df -h "$mp" 2> /dev/null | awk 'NR==2{print $2}' || echo '?'))"
            hardenCacheMount "$mp"
        done
        ok "$(echo "$found" | wc -w | tr -d ' ') cache disk(s) prepared"
        info "reference these paths from the KVS nodeConfig (cache.zoneOverrides /"
        info "multi-volume zone volumes) — config-watcher picks changes up live"
    fi
    # shellcheck disable=SC2086 # one word per mountpoint
    hardenConfiguredCacheMounts $found
}

# ── SSH hardening ────────────────────────────────────────────────────────────
# Keys first, hardening second, and hardening ONLY if a key verifiably landed
# for root — an installer must never be able to lock every operator out.
appendKeysToUser() {
    # $1 = username, $2 = home dir, $3 = file holding candidate keys. Sets
    # AKU_KEYS to the number of those keys the user now has.
    user="$1"; home="$2"; keysFile="$3"
    added=0; present=0
    sshDir="$home/.ssh"; auth="$sshDir/authorized_keys"
    # -m is for .ssh itself; its parent is the home directory.
    # shellcheck disable=SC2174
    mkdir -p -m 0700 "$sshDir"; chmod 700 "$sshDir"
    [ -f "$auth" ] || (umask 077; touch "$auth")
    chmod 600 "$auth"
    while IFS= read -r key; do
        case "$key" in ssh-* | ecdsa-* | sk-*) ;; *) continue ;; esac
        blob="$(printf '%s' "$key" | awk '{print $2}')"
        [ -n "$blob" ] || continue
        if grep -qF "$blob" "$auth" 2> /dev/null; then
            present=$((present + 1))
        else
            printf '%s\n' "$key" >> "$auth"
            added=$((added + 1))
        fi
    done < "$keysFile"
    chown -R "$user" "$sshDir" 2> /dev/null || true
    info "$user: $added key(s) added, $present already present"
    AKU_KEYS=$((added + present))
}

# fetchGithubKeys — sets ghKeys to what SSH_GITHUB_KEYS_URL publishes: fetch,
# else curl, both together within about SSH_KEYS_TIMEOUT seconds (+ 5 s for
# a KILL). curl only gets the time fetch left, at least 5 s, and none after a
# fetch that timed out (NET_TIMED_OUT=1). pfoundation/opencache#363.
fetchGithubKeys() {
    ghKeys=""
    NET_TIMED_OUT=0
    fgkStart="$(date +%s)"
    fgkStatus=0
    ghKeys="$(netBounded "$SSH_KEYS_TIMEOUT" fetch -qo - -T 15 "$SSH_GITHUB_KEYS_URL" 2> /dev/null)" || fgkStatus=$?
    [ "$fgkStatus" -eq 0 ] && return 0
    fgkNow="$(date +%s)"
    fgkLeft=$((SSH_KEYS_TIMEOUT - (fgkNow - fgkStart)))
    # A clock step (ntpd on a fresh install) must not stretch the budget.
    [ "$fgkLeft" -le "$SSH_KEYS_TIMEOUT" ] || fgkLeft="$SSH_KEYS_TIMEOUT"
    if netTimedOut "$fgkStatus" fetch || [ "$fgkLeft" -lt 5 ]; then
        ghKeys=""
        NET_TIMED_OUT=1
        return 1
    fi
    fgkStatus=0
    ghKeys="$(netBounded "$fgkLeft" curl -fsSL --connect-timeout 10 -m "$fgkLeft" "$SSH_GITHUB_KEYS_URL" 2> /dev/null)" || fgkStatus=$?
    [ "$fgkStatus" -eq 0 ] && return 0
    ghKeys=""
    netTimedOut "$fgkStatus" curl && NET_TIMED_OUT=1
    return 1
}

configureSsh() {
    step "SSH access"

    if [ "$SKIP_SSH" -eq 1 ]; then
        info "skipped (--skip-ssh)"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} install ops keys (+ $SSH_GITHUB_KEYS_URL) for root${SUDO_USER:+ and $SUDO_USER}"
        echo "    ${C_YELLOW}dry-run${C_RESET} disable sshd password authentication (lockout-guarded)"
        return 0
    fi

    keysFile="$(mktemp)"
    printf '%s\n' "$SSH_OPS_KEY" > "$keysFile"
    if fetchGithubKeys; then
        printf '%s\n' "$ghKeys" >> "$keysFile"
        ok "fetched $(printf '%s\n' "$ghKeys" | grep -Ec '^(ssh|ecdsa|sk)-' || true) key(s) from $SSH_GITHUB_KEYS_URL"
    elif [ "$NET_TIMED_OUT" -eq 1 ]; then
        warn "no answer from $SSH_GITHUB_KEYS_URL within ${SSH_KEYS_TIMEOUT} s — continuing with the built-in ops key only"
    else
        warn "could not fetch $SSH_GITHUB_KEYS_URL — continuing with the built-in ops key only"
    fi

    AKU_KEYS=0
    appendKeysToUser root /root "$keysFile"
    # A variable, not a "$keysFile.count" file: that name was one anyone who
    # saw $keysFile appear in /tmp could create first, as a symlink.
    rootKeys="$AKU_KEYS"

    # The user who invoked the installer via sudo/doas, when resolvable.
    invoker="${SUDO_USER:-${DOAS_USER:-}}"
    if [ -n "$invoker" ] && [ "$invoker" != "root" ]; then
        invokerHome="$(getent passwd "$invoker" | cut -d: -f6)"
        if [ -n "$invokerHome" ] && [ -d "$invokerHome" ]; then
            appendKeysToUser "$invoker" "$invokerHome" "$keysFile"
        fi
    fi
    rm -f "$keysFile"

    if [ "$rootKeys" -lt 1 ]; then
        warn "no SSH key made it into root's authorized_keys — NOT disabling password authentication"
        return 0
    fi

    # sshd applies the FIRST occurrence of a keyword, so the managed block is
    # PREPENDED — appending would silently lose to any earlier explicit
    # `PasswordAuthentication yes`.
    cfg=/etc/ssh/sshd_config
    tmp="$(mktemp)"
    {
        echo "# BEGIN opencache-managed — prepended (first match wins in sshd_config); maintained by install-freebsd.sh"
        echo "PasswordAuthentication no"
        echo "KbdInteractiveAuthentication no"
        echo "# END opencache-managed"
    } > "$tmp"
    if [ -f "$cfg" ]; then
        awk '/^# BEGIN opencache-managed/{skip=1} skip==0{print} /^# END opencache-managed/{skip=0}' "$cfg" >> "$tmp"
    fi

    if cmp -s "$tmp" "$cfg" 2> /dev/null; then
        rm -f "$tmp"
        ok "sshd already hardened (password authentication disabled)"
        return 0
    fi

    if ! sshd -t -f "$tmp" > /dev/null 2>&1; then
        rm -f "$tmp"
        warn "hardened sshd_config failed validation — leaving sshd untouched"
        return 0
    fi
    cat "$tmp" > "$cfg"
    rm -f "$tmp"

    if service sshd status > /dev/null 2>&1; then
        service sshd reload > /dev/null 2>&1 || service sshd restart > /dev/null 2>&1 || true
        ok "password authentication disabled; sshd reloaded (existing sessions unaffected)"
    else
        ok "password authentication disabled (sshd not currently running)"
    fi
}

# ── Firewall (pf) ────────────────────────────────────────────────────────────
# Runs AFTER configureSsh deliberately: the ruleset holds 22/tcp open, but the
# keys that make that port useful must already be installed before pf is
# enabled on a box we can only reach over the network.
#
# The ruleset itself is owned by the config-watcher, which renders
# nodeConfig.firewall to $PF_CONF and reloads pf with `pfctl -f`. This function
# only guarantees the two preconditions for that: pf is enabled, and a VALID
# ruleset exists at the path pf_rules points to before pf is ever started.
#
# OC_PF_CONF / OC_PF_DEVICE (the names health-check.sh and the watcher read)
# move the ruleset and the /dev/pf probe for tests.
configurePf() {
    step "Firewall (pf)"

    if [ "$SKIP_FIREWALL" -eq 1 ]; then
        info "skipped (--skip-firewall)"
        return 0
    fi

    pfConf="${OC_PF_CONF:-/usr/local/etc/opencache/pf.conf}"
    pfDevice="${OC_PF_DEVICE:-/dev/pf}"
    src="$INSTALL_DIR/freebsd/pf.conf.default"

    if [ ! -f "$src" ]; then
        warn "$src missing from the bundle — not enabling pf"
        return 0
    fi

    run mkdir -p "$(dirname "$pfConf")"

    # NEVER overwrite an existing ruleset. On an upgrade this file is whatever
    # the watcher last generated from the KVS; replacing it with the permissive
    # default would silently un-firewall a configured node.
    #
    # pfDefault: the ruleset pf would load is the bundled default — this run
    # installs it, or the file is byte-identical to it. Only then may an
    # install start pf (see below). Anything else, unreadable included, is 0.
    pfDefault=0
    if [ -f "$pfConf" ]; then
        info "$pfConf exists — leaving it alone (the config-watcher owns it)"
        if cmp -s "$src" "$pfConf"; then
            pfDefault=1
        fi
    else
        run install -m 0644 "$src" "$pfConf"
        ok "default ruleset installed to $pfConf"
        pfDefault=1
    fi

    # Load pf.ko BEFORE the parse-check below, not after. On FreeBSD 15 pfctl
    # opens /dev/pf unconditionally — `pfctl_open()` is called outside the
    # PF_OPT_NOACTION guard — so even `pfctl -n -f`, which was a pure userland
    # parse through FreeBSD 14, now fails with the badly-worded
    # "Failed to open netlink: No such file or directory" when the module is
    # absent. That ENOENT is /dev/pf, not netlink.
    #
    # pf is not in GENERIC, and the thing that normally loads it is
    # /etc/rc.d/pf (required_modules="pf"), which only runs once pf_enable=YES
    # is set BELOW. Parse-checking first therefore deadlocked a fresh install:
    # the check failed, we returned early, pf_enable was never set, rc.d/pf
    # never ran, the module never loaded — permanently, across reboots — and
    # the config-watcher re-hit the same failure every 60s poll while the node
    # sat with no firewall at all.
    #
    # Skipped entirely when pf is statically compiled into the kernel, since
    # /dev/pf exists then. Not routed through run(), which cannot redirect the
    # inner command alone — silencing it there would swallow the dry-run echo.
    if [ ! -c "$pfDevice" ]; then
        if [ "$DRY_RUN" -eq 1 ]; then
            echo "    ${C_YELLOW}dry-run${C_RESET} kldload -n pf" >&2
        else
            # -n is a no-op if it is somehow already loaded. A failure here is
            # not fatal on its own — the /dev/pf test below is what decides.
            kldload -n pf > /dev/null 2>&1 || true
        fi
    fi
    if [ "$DRY_RUN" -eq 0 ] && [ ! -c "$pfDevice" ]; then
        warn "pf.ko could not be loaded (no /dev/pf) — NOT enabling pf. Check \`kldload pf\`; a jail cannot load kernel modules."
        return 0
    fi

    # Parse-check before enabling. A pf_enable=YES pointed at a ruleset that
    # does not load leaves the node with pf up and NO rules on some paths, and
    # is a confusing failure at boot rather than here.
    if [ "$DRY_RUN" -eq 0 ] && ! pfctl -n -f "$pfConf" > /dev/null 2>&1; then
        warn "$pfConf failed \`pfctl -n -f\` — NOT enabling pf. Fix the ruleset and re-run."
        return 0
    fi

    # What rc.conf said before this run, for the warning below. Read-only,
    # so a dry run reads it too.
    pfEnableBefore="$(sysrc -n pf_enable 2> /dev/null || true)"
    run sysrc -q pf_enable=YES > /dev/null
    run sysrc -q pf_rules="$pfConf" > /dev/null
    # pflog is what makes a rule's `log: true` observable via tcpdump on pflog0.
    run sysrc -q pflog_enable=YES > /dev/null
    ok "pf enabled in rc.conf (rules: $pfConf)"

    # `service pf reload` (rc.d/pf: `pfctl -n -f`, then `pfctl -f`) swaps the
    # ruleset atomically and keeps the state table — established connections
    # survive. A START does not: rc.d/pf flushes everything (`pfctl -F all`)
    # and enables pf, and the TCP pass rules create state only from a SYN
    # (`keep state` implies `flags S/SA`). Every connection opened before the
    # start has no state, so under the generated default-deny ruleset its
    # inbound packets fall through to `block in all`: this SSH session, BGP,
    # origin keep-alives and client downloads hang until they time out
    # (pfoundation/opencache#263). The installer's own default has no block
    # rule (such a packet matches nothing and passes), so starting pf under it
    # strands nothing. Fail-safe, then: an install starts pf only when the
    # ruleset is that default (pfDefault). An --upgrade, and an install under
    # any other ruleset — the one the watcher generated from the KVS (the node
    # serves), a hand-written one, one it cannot read — leave a pf that is off
    # alone and say why; the next boot starts it. `onestatus`, not `status`:
    # rc.subr refuses `status` while pf_enable is not YES, which a dry run has
    # not set; both are read-only, so a dry run asks too.
    if service pf onestatus > /dev/null 2>&1; then
        if [ "$DRY_RUN" -eq 1 ]; then
            info "dry-run: would reload pf from $pfConf (states kept)"
        # Not svc, which only warns: the ok line needs the outcome. `service pf
        # reload` runs pfctl and starts no daemon, so capturing its output
        # cannot hang (see svc).
        elif pfReloadOut="$(service pf reload < /dev/null 2>&1)"; then
            ok "pf ruleset reloaded (states kept — existing connections unaffected)"
        else
            warn "service pf reload FAILED — pf keeps the ruleset it had loaded:"
            printf '%s\n' "$pfReloadOut" | tail -3 | sed 's/^/          /' >&2
        fi
    elif [ "$MODE" = "upgrade" ] || [ "$pfDefault" -eq 0 ]; then
        PF_LEFT_OFF=1
        case "$pfEnableBefore" in
            [Yy][Ee][Ss] | [Tt][Rr][Uu][Ee] | [Oo][Nn] | 1) PF_ENABLE_NOTE="pf_enable=YES" ;;
            *) PF_ENABLE_NOTE="pf_enable=YES (set by this run; it was ${pfEnableBefore:-unset})" ;;
        esac
        if [ "$MODE" = "upgrade" ]; then
            pfWhy="during the upgrade: \`service pf start\` drops"
        elif grep -q 'GENERATED by config-generator' "$pfConf" 2> /dev/null; then
            pfWhy="on this re-run ($pfConf is the KVS-generated ruleset: the node already serves): \`service pf start\` drops"
        else
            pfWhy="($pfConf is not the installer's default ruleset): \`service pf start\` under any other ruleset can drop"
        fi
        warn "$PF_ENABLE_NOTE but pf is not running — NOT starting it $pfWhy every established TCP connection (this SSH session and BGP included). Start it in a maintenance window: service pf start && service pflog start (the next boot starts it too)"
    elif [ "$DRY_RUN" -eq 1 ]; then
        info "dry-run: would start pf with $pfConf"
    else
        svc start pf
        svc start pflog
        ok "pf started"
    fi
}

# ── GeoIP ────────────────────────────────────────────────────────────────────
# The GeoLite2 databases come from the OpenCache mirror through the BaaS API
# (scripts/geoip-update.sh, with the node's own BAAS_* credentials); a node
# never talks to MaxMind and holds no MaxMind credentials. The mirror refreshes
# daily at 05:00 UTC, so the cron runs daily at 06:MM — MM fixed per PoP from
# POP_ID so the fleet does not fetch in the same minute. FreeBSD cron has no
# `~` random field, hence the computed minute. The updater is version-gated by
# the mirror's manifest: an unchanged mirror costs one request.
#
# OC_GEOIP_CONF / OC_GEOIP_CRON override the paths of the retired
# geoipupdate files (as in scripts/health-check.sh); OC_GEOIP_UPDATE_CRON the
# new cron file.
geoipCronPath() { echo "${OC_GEOIP_UPDATE_CRON:-/usr/local/etc/cron.d/opencache-geoip}"; }

geoipCronMinute() {
    gcmSeed="$(envValue "$ENV_FILE" POP_ID)"
    [ -n "$gcmSeed" ] || gcmSeed="$(hostname 2> /dev/null || echo opencache)"
    echo $(( $(printf '%s' "$gcmSeed" | cksum | awk '{print $1}') % 60 ))
}

renderGeoipCron() {
    printf '%s\n' \
        '# OpenCache — refresh the GeoLite2 databases from the OpenCache mirror (BaaS API), daily.' \
        '# The mirror updates at 05:00 UTC; the minute is fixed per PoP. Version-gated: an' \
        '# unchanged mirror costs one manifest request. Log: /var/log/opencache/geoip-update.log' \
        "${1:?minute} 6 * * * root ${2:?install dir}/scripts/geoip-update.sh --quiet > /dev/null 2>&1"
}

# Retire the per-node geoipupdate setup: its package, its weekly cron and
# GeoIP.conf, which held the MaxMind license key. Idempotent; runs on every
# install and upgrade.
removeLegacyGeoipupdate() {
    legacyConf="${OC_GEOIP_CONF:-/usr/local/etc/GeoIP.conf}"
    legacyCron="${OC_GEOIP_CRON:-/usr/local/etc/cron.d/opencache-geoipupdate}"

    if pkg info -e geoipupdate > /dev/null 2>&1; then
        if [ "$DRY_RUN" -eq 1 ]; then
            run pkg delete -y geoipupdate
        elif pkg delete -y geoipupdate > /dev/null 2>&1; then
            ok "removed the retired geoipupdate package"
        else
            warn "could not remove the geoipupdate package — remove it by hand: pkg delete -y geoipupdate"
        fi
    fi
    # After the pkg delete: pkg keeps a GeoIP.conf that differs from its sample.
    for f in "$legacyCron" "$legacyConf"; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        run rm -f "$f"
        [ "$DRY_RUN" -eq 1 ] || ok "removed $f (retired geoipupdate setup)"
    done
}

configureGeoip() {
    step "GeoIP"

    removeLegacyGeoipupdate
    # Read by nothing any more: GeoIP rides on BAAS_HOST/BAAS_TOKEN.
    if [ -n "${GEOIP_ACCOUNT_ID:-}${GEOIP_LICENSE_KEY:-}" ]; then
        info "GEOIP_ACCOUNT_ID / GEOIP_LICENSE_KEY in the environment are ignored (GeoIP comes from the OpenCache mirror via the BaaS API)"
    fi
    if [ -n "$(envValue "$ENV_FILE" GEOIP_ACCOUNT_ID)$(envValue "$ENV_FILE" GEOIP_LICENSE_KEY)" ]; then
        info "GEOIP_ACCOUNT_ID / GEOIP_LICENSE_KEY in $ENV_FILE are no longer used (GeoIP comes from the OpenCache mirror) — they can be removed"
    fi

    # /usr/local/share/GeoIP and its /usr/share/GeoIP symlink: installNginx.
    geoipScript="$INSTALL_DIR/scripts/geoip-update.sh"
    geoipCron="$(geoipCronPath)"
    geoipMinute="$(geoipCronMinute)"

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} write $geoipCron (daily 06:$(printf '%02d' "$geoipMinute"), $geoipScript --quiet)"
        echo "    ${C_YELLOW}dry-run${C_RESET} run $geoipScript (fetches only editions that changed on the mirror)"
        return 0
    fi

    mkdir -p "$(dirname "$geoipCron")"
    geoipTmp="$(mktemp "$geoipCron.XXXXXX")" || die "could not create a temp file for $geoipCron"
    if ! renderGeoipCron "$geoipMinute" "$INSTALL_DIR" > "$geoipTmp" \
        || ! chmod 644 "$geoipTmp" \
        || ! mv -f "$geoipTmp" "$geoipCron"; then
        rm -f "$geoipTmp"
        die "could not write $geoipCron"
    fi
    ok "daily GeoIP update cron at 06:$(printf '%02d' "$geoipMinute") ($geoipCron)"

    if [ ! -f "$geoipScript" ]; then
        warn "$geoipScript is missing from the bundle — nginx uses the GeoIP fallback config"
        return 0
    fi
    [ -x "$geoipScript" ] || warn "$geoipScript is not executable — the cron cannot run it"

    # A failure (BaaS unreachable, BAAS_* not set yet) is not fatal: nginx
    # starts on the GeoIP fallback config and the cron retries daily.
    info "fetching GeoLite2 databases from the OpenCache mirror"
    if /bin/sh "$geoipScript" --quiet < /dev/null; then
        ok "GeoIP databases up to date in /usr/local/share/GeoIP"
    else
        warn "GeoIP update failed — nginx uses the fallback config until it succeeds (see /var/log/opencache/geoip-update.log; retry: $geoipScript --force)"
    fi
}

# ── Access-log cleanup ───────────────────────────────────────────────────────
# nginx writes one access log per property per UTC hour and never rotates it;
# scripts/access-log-cleanup.sh, run every minute, deletes each file once
# Alloy has shipped it (by Alloy's saved positions) — or LOG_ROTATE_KEEP hours
# after its hour ended when the shipping marker says nothing ships — and
# deletes finished files oldest first when the log filesystem drops under 10%
# free. Runs are serialised by lockf in the script. newsyslog rotates its log
# (BN). OC_ACCESS_LOG_CLEANUP_CRON overrides the cron file path (tests).
accessLogCronPath() { echo "${OC_ACCESS_LOG_CLEANUP_CRON:-/usr/local/etc/cron.d/opencache-access-logs}"; }

renderAccessLogCron() {
    printf '%s\n' \
        '# OpenCache — delete the per-property access logs once Alloy shipped them (or' \
        '# LOG_ROTATE_KEEP hours after their hour when nothing ships); keep the log disk' \
        '# above the free-space floor. State: /var/db/opencache/access-logs-state.json' \
        "* * * * * root /bin/sh ${1:?install dir}/scripts/access-log-cleanup.sh >> /var/log/opencache/access-log-cleanup.log 2>&1"
}

configureAccessLogCleanup() {
    step "Access-log cleanup"

    alcScript="$INSTALL_DIR/scripts/access-log-cleanup.sh"
    alcCron="$(accessLogCronPath)"

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} write $alcCron (every minute, $alcScript)"
        return 0
    fi

    mkdir -p "$(dirname "$alcCron")"
    alcTmp="$(mktemp "$alcCron.XXXXXX")" || die "could not create a temp file for $alcCron"
    if ! renderAccessLogCron "$INSTALL_DIR" > "$alcTmp" \
        || ! chmod 644 "$alcTmp" \
        || ! mv -f "$alcTmp" "$alcCron"; then
        rm -f "$alcTmp"
        die "could not write $alcCron"
    fi
    ok "access-log cleanup cron every minute ($alcCron; log /var/log/opencache/access-log-cleanup.log)"

    [ -f "$alcScript" ] \
        || warn "$alcScript is missing from the bundle — access logs are never deleted and will fill the disk"
}

# ── Inventory ────────────────────────────────────────────────────────────────
# What is installed on the PoP and what it is built from (pfoundation/opencache
# #322): scripts/inventory.sh collects the packages, the OpenCache components
# and the hardware BOM and writes opencacheEmbedded:inventory:<POP_ID> ONLY when
# it changed. It runs daily from cron (05:MM UTC, the minute derived from
# POP_ID like the GeoIP cron's) and once here, at the END of an install or
# upgrade — after the restarts, so the running versions it records are the new
# ones. installer.bom records this run's pins and package list for it.
# OC_INVENTORY_CRON / OC_INSTALLER_BOM / OC_INVENTORY_LOG override the paths
# (tests).
inventoryCronPath() { echo "${OC_INVENTORY_CRON:-/usr/local/etc/cron.d/opencache-inventory}"; }
installerBomPath() { echo "${OC_INSTALLER_BOM:-/var/db/opencache/installer.bom}"; }
inventoryLogPath() { echo "${OC_INVENTORY_LOG:-/var/log/opencache/inventory.log}"; }

renderInventoryCron() {
    printf '%s\n' \
        '# OpenCache — the PoP inventory (packages, components, hardware BOM), daily. The' \
        '# KVS record opencacheEmbedded:inventory:<POP_ID> is written only when it changed.' \
        "# State: /var/db/opencache/inventory-state.json. Log: $(inventoryLogPath)" \
        "${1:?minute} 5 * * * root /bin/sh ${2:?install dir}/scripts/inventory.sh --scheduled --quiet >> $(inventoryLogPath) 2>&1"
}

renderInstallerBom() {
    ibRelease="$(sed -n 1p "$INSTALL_DIR/VERSION" 2> /dev/null || true)"
    printf '%s\n' \
        "release=${ibRelease:-$VERSION}" \
        "mode=$MODE" \
        "finishedAt=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "alloy=$ALLOY_VERSION" \
        "nginxExporter=$NGINX_EXPORTER_VERSION" \
        "birdwatcher=$BIRDWATCHER_COMMIT" \
        "nodeTargetMajor=$NODE_TARGET_MAJOR" \
        "nodeMinMajor=$NODE_MIN_MAJOR" \
        "nodePinVersion=$NODE_PIN_VERSION" \
        "packages=$INSTALL_PACKAGES"
    unset ibRelease
}

# writeAtomic FILE MODE — stdin to FILE through a temp file in its directory.
writeAtomic() {
    waTmp="$(mktemp "$1.XXXXXX")" || return 1
    if cat > "$waTmp" && chmod "$2" "$waTmp" && mv -f "$waTmp" "$1"; then
        unset waTmp
        return 0
    fi
    rm -f "$waTmp"
    unset waTmp
    return 1
}

configureInventory() {
    step "Inventory"

    invScript="$INSTALL_DIR/scripts/inventory.sh"
    invCron="$(inventoryCronPath)"
    invBom="$(installerBomPath)"
    invLog="$(inventoryLogPath)"
    invMinute="$(geoipCronMinute)"

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} write $invCron (daily 05:$(printf '%02d' "$invMinute"), $invScript --scheduled --quiet)"
        echo "    ${C_YELLOW}dry-run${C_RESET} write $invBom (this run's release, pins and package list)"
        echo "    ${C_YELLOW}dry-run${C_RESET} run $invScript (writes the inventory record only when it changed)"
        return 0
    fi

    # Nothing in this step is fatal: the PoP serves either way.
    if mkdir -p "$(dirname "$invCron")" \
        && renderInventoryCron "$invMinute" "$INSTALL_DIR" | writeAtomic "$invCron" 644; then
        ok "daily inventory cron at 05:$(printf '%02d' "$invMinute") ($invCron; log $invLog)"
    else
        warn "could not write $invCron — the inventory is not refreshed daily"
    fi
    { mkdir -p "$(dirname "$invBom")" && renderInstallerBom | writeAtomic "$invBom" 644; } \
        || warn "could not write $invBom — the inventory has no installer pins"

    if [ ! -f "$invScript" ]; then
        warn "$invScript is missing from the bundle — no inventory is published"
        return 0
    fi
    # The daily run retries a failure.
    mkdir -p "$(dirname "$invLog")" 2> /dev/null || :
    invStatus=0
    if command -v timeout > /dev/null 2>&1; then
        timeout -k 10 300 /bin/sh "$invScript" --quiet < /dev/null >> "$invLog" 2>&1 || invStatus=$?
    else
        /bin/sh "$invScript" --quiet < /dev/null >> "$invLog" 2>&1 || invStatus=$?
    fi
    if [ "$invStatus" -eq 0 ]; then
        ok "inventory up to date (opencacheEmbedded:inventory:<POP_ID>, written only when it changed)"
    else
        warn "inventory not published (exit $invStatus) — see $invLog; the daily run retries (by hand: $invScript)"
    fi
    unset invScript invCron invBom invLog invMinute invStatus
}

# The shipping marker the access-log cleanup reads: `yes` while Alloy ships
# (the Alloy launcher writes it at every start), anything else = nothing
# ships, so access logs are kept LOG_ROTATE_KEEP hours instead of waiting for
# Alloy to read them. Written `no` here when Alloy is not enabled at all.
logShippingMarkerPath() { echo "${OC_LOG_SHIPPING_MARKER:-/var/db/opencache/log-shipping}"; }

markLogShippingOff() {
    lsmFile="$(logShippingMarkerPath)"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} write 'no' to $lsmFile" >&2
        return 0
    fi
    if mkdir -p "$(dirname "$lsmFile")" && printf 'no\n' > "$lsmFile"; then
        info "log shipping marker $lsmFile: no (access logs kept LOG_ROTATE_KEEP hours)"
    else
        warn "could not write $lsmFile — the access-log cleanup may wait for an Alloy that never runs"
    fi
}

# ── Hostname ─────────────────────────────────────────────────────────────────
# The host's hostname follows nodeConfig.serverName, which the config watcher
# writes as SERVER_NAME to env/.env.prefix-monitor. It is the node's identity
# downstream: Alloy stamps it as the `instance` label on every log line and
# metric (read once, at Alloy start) and nginx exposes it as $hostname (re-read
# on reload/restart). Both the running hostname and rc.conf's are set, so a
# reboot keeps it. Never fatal: a jail that may not set its own hostname only
# warns. --skip-hostname opts out.

# Prints SERVER_NAME from an env file WITHOUT sourcing it: the last assignment
# wins, as it would when sourced, minus one pair of surrounding quotes (the
# watcher quotes shell-significant values; a valid hostname is always bare).
serverNameFromEnv() {
    [ -f "${1:-}" ] || return 0
    snfValue="$(grep '^SERVER_NAME=' "$1" 2> /dev/null | tail -n 1 | sed 's/^SERVER_NAME=//' || true)"
    case "$snfValue" in
        \"*\" | \'*\') snfValue="${snfValue#?}"; snfValue="${snfValue%?}" ;;
    esac
    printf '%s' "$snfValue"
}

# RFC 1123 host name: 1..253 characters, dot-separated labels of 1..63
# letters, digits and hyphens, none starting or ending with a hyphen. No
# trailing dot. Letters are spelled out: a bracket range is locale-dependent.
validHostname() {
    vhName="${1:-}"
    [ "${#vhName}" -ge 1 ] && [ "${#vhName}" -le 253 ] || return 1
    case "$vhName" in
        *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-]* | \
        .* | *. | *..* | -* | *- | *.-* | *-.*)
            return 1 ;;
    esac
    vhRest="$vhName"
    while :; do
        vhLabel="${vhRest%%.*}"
        [ "${#vhLabel}" -le 63 ] || return 1
        [ "$vhLabel" != "$vhRest" ] || return 0
        vhRest="${vhRest#*.}"
    done
}

syncHostname() {
    if [ "$SKIP_HOSTNAME" -eq 1 ]; then
        info "hostname sync skipped (--skip-hostname)"
        return 0
    fi

    shEnvFile="$INSTALL_DIR/env/.env.prefix-monitor"
    shName="$(serverNameFromEnv "$shEnvFile" || true)"
    if [ -z "$shName" ]; then
        info "hostname not managed: no nodeConfig.serverName in $shEnvFile yet — the next --upgrade syncs it"
        return 0
    fi
    shCur="$(hostname 2> /dev/null || true)"
    if ! validHostname "$shName"; then
        warn "hostname: nodeConfig.serverName '$shName' is not a valid hostname — left as ${shCur:-(empty)}"
        return 0
    fi

    shInSync=1
    if [ "$shCur" != "$shName" ]; then
        shInSync=0
        shOut=""
        if [ "$DRY_RUN" -eq 1 ]; then
            run hostname "$shName"
        elif shOut="$(run hostname "$shName" 2>&1)" \
            && [ "$(hostname 2> /dev/null || true)" = "$shName" ]; then
            ok "hostname: ${shCur:-(empty)} -> $shName (nodeConfig.serverName)"
            HOSTNAME_CHANGED=1
        else
            shOut="$(printf '%s\n' "$shOut" | head -n 1)"
            shCur="$(hostname 2> /dev/null || true)"
            warn "hostname: could not set the running hostname to $shName${shOut:+ ($shOut)} — still ${shCur:-(empty)} (in a jail, the host sets it)"
        fi
        shOut=""
    fi

    if ! command -v sysrc > /dev/null 2>&1; then
        warn "hostname: sysrc not found — rc.conf not updated, $shName does not survive a reboot"
        return 0
    fi
    shRc="$(sysrc -n hostname 2> /dev/null || true)"
    if [ "$shRc" != "$shName" ]; then
        shInSync=0
        if [ "$DRY_RUN" -eq 1 ]; then
            run sysrc -q hostname="$shName" > /dev/null
        elif run sysrc -q hostname="$shName" > /dev/null \
            && [ "$(sysrc -n hostname 2> /dev/null || true)" = "$shName" ]; then
            ok "hostname: rc.conf hostname=$shName (kept across reboots)"
        else
            warn "hostname: could not persist $shName in rc.conf — the next boot may revert it; set it by hand: sysrc hostname=$shName"
        fi
    fi

    if [ "$shInSync" -eq 1 ]; then
        ok "hostname already matches nodeConfig.serverName ($shName)"
    fi
    return 0
}

# ── Third-party binaries (alloy, nginx-exporter, birdwatcher) ────────────────
# The installed alloy's version (`v1.18.1`), `none` without a binary,
# `unknown` when its --version names none.
alloyVersion() {
    command -v alloy > /dev/null 2>&1 || { echo none; return 0; }
    avOut="$(alloy --version 2> /dev/null \
        | sed -n '1s/.*version \(v\{0,1\}[0-9][^ ,]*\).*/\1/p')"
    echo "${avOut:-unknown}"
    unset avOut
}

# Enabled in rc.conf and running.
alloyRunning() {
    [ -n "$(rcEnabled opencache_alloy)" ] \
        && service opencache_alloy status < /dev/null > /dev/null 2>&1
}

installAlloy() {
    step "Grafana Alloy"

    if command -v alloy > /dev/null 2>&1 \
        && alloy --version 2> /dev/null | grep -q "${ALLOY_VERSION#v}"; then
        ok "alloy ${ALLOY_VERSION} already installed"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} fetch $ALLOY_URL -> /usr/local/bin/alloy (installed: $(alloyVersion))"
        return 0
    fi

    tmpd="$(mktemp -d)"
    if ! netDownload "$tmpd/alloy.zip" "$ALLOY_URL" curl fetch; then
        rm -rf "$tmpd"
        warn "could not download alloy ${ALLOY_VERSION} ($(netFailureText)) — log/metric shipping unavailable until installed manually"
        return 0
    fi
    # bsdtar reads zip archives natively.
    tar -xf "$tmpd/alloy.zip" -C "$tmpd"
    bin="$(find "$tmpd" -type f -name 'alloy-freebsd-amd64' | head -1)"
    if [ -z "$bin" ]; then
        bin="$(find "$tmpd" -type f -name 'alloy*' ! -name '*.zip' | head -1)"
    fi
    if [ -z "$bin" ]; then
        rm -rf "$tmpd"
        warn "alloy archive layout unexpected — skipping"
        return 0
    fi
    ALLOY_PREVIOUS_VERSION="$(alloyVersion)"
    install -m 0755 "$bin" /usr/local/bin/alloy
    rm -rf "$tmpd"
    ALLOY_REINSTALLED=1
    ok "alloy installed: $(alloy --version 2> /dev/null | head -1 || echo '?')"
}

# The version an nginx-prometheus-exporter binary reports, or nothing. 1.x
# prints `nginx_exporter, version 1.4.2 (branch: …` on STDERR, 0.x printed
# `NGINX Prometheus Exporter version=0.11.0 commit=…` on stdout.
nginxExporterVersion() {
    "$1" --version 2>&1 \
        | sed -n 's/^.*[Vv]ersion[ =]v\{0,1\}\([0-9][0-9A-Za-z.+-]*\).*$/\1/p' \
        | head -n 1
}

installNginxExporter() {
    step "nginx-prometheus-exporter"

    # The path rc.d/opencache_nginx_exporter runs (OC_NGINX_EXPORTER_BIN for tests).
    exporterBin="${OC_NGINX_EXPORTER_BIN:-/usr/local/bin/nginx-prometheus-exporter}"
    exporterKeep="nginx metrics pipeline disabled"
    if [ -x "$exporterBin" ]; then
        exporterHave="$(nginxExporterVersion "$exporterBin")"
        if [ "$exporterHave" = "$NGINX_EXPORTER_VERSION" ]; then
            ok "nginx-prometheus-exporter ${NGINX_EXPORTER_VERSION} already installed"
            return 0
        fi
        # Another version, or none readable, is replaced by the pin, as alloy
        # is; a failed download keeps it.
        exporterHave="${exporterHave:-unknown}"
        info "nginx-prometheus-exporter installed: version ${exporterHave}, pinned ${NGINX_EXPORTER_VERSION} — replacing it"
        exporterKeep="keeping the installed one (${exporterHave})"
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} fetch $NGINX_EXPORTER_URL -> $exporterBin"
        return 0
    fi

    tmpd="$(mktemp -d)"
    if ! netDownload "$tmpd/exp.tar.gz" "$NGINX_EXPORTER_URL" curl fetch; then
        rm -rf "$tmpd"
        warn "could not download nginx-prometheus-exporter ${NGINX_EXPORTER_VERSION} ($(netFailureText)) — $exporterKeep"
        return 0
    fi
    bin=""
    tar -xf "$tmpd/exp.tar.gz" -C "$tmpd" \
        && bin="$(find "$tmpd" -type f -name 'nginx-prometheus-exporter' | head -1)"
    if [ -z "$bin" ]; then
        rm -rf "$tmpd"
        warn "exporter archive layout unexpected — skipping ($exporterKeep)"
        return 0
    fi
    # Copied next to the target and renamed over it, never copied onto it: the
    # running exporter keeps its binary until doUpgrade restarts it, and only a
    # binary that reports the pin replaces the installed one.
    exporterNew=""
    if ! exporterNew="$(mktemp "${exporterBin%/*}/.nginx-prometheus-exporter.XXXXXX")" \
        || ! cp "$bin" "$exporterNew" || ! chmod 0755 "$exporterNew"; then
        [ -z "$exporterNew" ] || rm -f "$exporterNew"
        rm -rf "$tmpd"
        warn "could not stage nginx-prometheus-exporter ${NGINX_EXPORTER_VERSION} in ${exporterBin%/*} — $exporterKeep"
        return 0
    fi
    rm -rf "$tmpd"
    exporterGot="$(nginxExporterVersion "$exporterNew")"
    if [ "$exporterGot" != "$NGINX_EXPORTER_VERSION" ]; then
        rm -f "$exporterNew"
        warn "the downloaded nginx-prometheus-exporter reports version ${exporterGot:-(none)}, not ${NGINX_EXPORTER_VERSION} — $exporterKeep"
        return 0
    fi
    if ! mv -f "$exporterNew" "$exporterBin"; then
        rm -f "$exporterNew"
        warn "could not move nginx-prometheus-exporter ${NGINX_EXPORTER_VERSION} into place — $exporterKeep"
        return 0
    fi
    ok "nginx-prometheus-exporter ${NGINX_EXPORTER_VERSION} installed"
}

# ── birdwatcher (pfoundation/opencache#327) ─────────────────────────────────
# Built with go from BIRDWATCHER_COMMIT, and only when the binary is missing or
# the recipe marker birdwatcher-build.info is not this installer's recipe
# (birdwatcherRecipe). So a pin bump, a BIRDWATCHER_BUILD_REV bump or a FreeBSD
# major upgrade rebuilds once, and nothing else does: a newer go package alone
# does not. The source is fetched by its SHA and checked. go runs under nice
# and timeout with HOME, GOPATH, both caches and its temp dir inside one build
# directory under /var/tmp, removed afterwards, so nothing is left in root's
# home. The binary is renamed into place (pfoundation/opencache#232), then the
# marker and birdwatcher.bom (what the inventory reports, #322) are written.
# Any failure keeps the old binary and marker, warns and goes on: birdwatcher
# is only prefix-monitor's fallback, and the next run retries.
#
# Go is there for the build only. A go missing at the build is installed with
# pkg, and the packages that install added are recorded at once, with their
# install times, in birdwatcher-build.pkgs. After every build attempt, failed
# ones too, exactly those are deleted, while no other package requires them
# and their install time is still the recorded one (a package reinstalled
# since is someone else's). A go the installer did not install is never
# touched. A failed removal warns and keeps the record; later runs retry it,
# also when nothing is built. adoptLegacyBuildGo adds the Go that older
# installers left behind.
#
# OC_BIRDWATCHER_BIN, _BUILD_INFO, _BUILD_PKGS, _BOM, _BUILD_ROOT (where the
# build directory is made) and _ROOT_HOME (root's home) are for tests.
birdwatcherBinPath() { echo "${OC_BIRDWATCHER_BIN:-/usr/local/bin/birdwatcher}"; }
birdwatcherBuildInfoPath() { echo "${OC_BIRDWATCHER_BUILD_INFO:-/var/db/opencache/birdwatcher-build.info}"; }
birdwatcherBuildPkgsPath() { echo "${OC_BIRDWATCHER_BUILD_PKGS:-/var/db/opencache/birdwatcher-build.pkgs}"; }
birdwatcherBomPath() { echo "${OC_BIRDWATCHER_BOM:-/var/db/opencache/birdwatcher.bom}"; }

BW_GO_RECORD=""
BW_ADOPTED=0
BW_ROOT=""
BW_BUILD_RC=0
BW_BUILT_VERSION=""
BW_GO_VERSION=""
BW_FETCHED_HEAD=""
BW_LEGACY_GO_WINDOW=600

# The marker's one line, the idempotence key. The os part is derived exactly as
# scripts/build-nginx-freebsd.sh derives it for nginx-build.info.
birdwatcherRecipe() {
    echo "birdwatcher=${BIRDWATCHER_COMMIT} rev=${BIRDWATCHER_BUILD_REV} os=freebsd$(freebsd-version -k 2> /dev/null | cut -d. -f1 || uname -r | cut -d. -f1)-$(uname -m)"
}

# The binary is there and the marker is the recipe given.
birdwatcherBuildCurrent() {
    [ -x "$(birdwatcherBinPath)" ] \
        && [ "$(cat "$(birdwatcherBuildInfoPath)" 2> /dev/null)" = "$1" ]
}

# A file's mtime in epoch seconds, or nothing. FreeBSD stat -f; GNU stat -c
# (tests) — GNU stat -f is file-system status, so only digits count.
fileMtime() {
    fmT=$(stat -f %m "$1" 2> /dev/null) || fmT=""
    case "$fmT" in '' | *[!0-9]*) fmT=$(stat -c %Y "$1" 2> /dev/null) || fmT="" ;; esac
    case "$fmT" in '' | *[!0-9]*) fmT="" ;; esac
    printf '%s' "$fmT"
    unset fmT
}

# pkg for the Go bookkeeping: stdin /dev/null, so an unbootstrapped pkg
# (--dry-run skips the bootstrap) neither prompts nor reads the script a
# `fetch | sh` install runs from.
bwPkg() { pkg "$@" < /dev/null 2> /dev/null; }

# BW_GO_RECORD holds the record, `<package> <install time>` per line.
loadBuildGoRecord() {
    BW_GO_RECORD="$(awk 'NF == 2 && $1 ~ /^[A-Za-z0-9][A-Za-z0-9._+-]*$/ && $2 ~ /^[0-9]+$/' \
        "$(birdwatcherBuildPkgsPath)" 2> /dev/null)" || BW_GO_RECORD=""
}

# BW_GO_RECORD to the file; an empty record removes it. Never on --dry-run.
saveBuildGoRecord() {
    [ "$DRY_RUN" -eq 0 ] || return 0
    sbgFile="$(birdwatcherBuildPkgsPath)"
    if [ -z "$BW_GO_RECORD" ]; then
        rm -f "$sbgFile"
    else
        mkdir -p "$(dirname "$sbgFile")" \
            && printf '%s\n' "$BW_GO_RECORD" | writeAtomic "$sbgFile" 644
    fi
}

# bwRecordAdd NAME TIME — an entry, replacing one of that name.
bwRecordAdd() {
    BW_GO_RECORD="$(printf '%s\n%s %s\n' "$BW_GO_RECORD" "$1" "$2" | awk 'NF == 2 {
        if (!($1 in t)) o[++n] = $1
        t[$1] = $2
    } END { for (i = 1; i <= n; i++) print o[i], t[o[i]] }')"
}

bwRecorded() {
    printf '%s\n' "$BW_GO_RECORD" | awk -v n="$1" '$1 == n { f = 1 } END { exit !f }'
}

# go for the build. A go already installed is used as it is: one in the record
# goes again after the build, any other stays. A missing go is installed, and
# what that install added is recorded straight away, so a failed install, a
# failed build or an interrupted run still removes it (this run or the next).
# go itself is never run here: every go call runs inside the build directory
# (bwGoEnv), or its telemetry would write to root's home.
ensureBuildGo() {
    if command -v go > /dev/null 2>&1; then
        if bwRecorded go; then
            return 0
        fi
        if bwPkg info -e go; then
            ebgDeps="$(bwPkg query %dn go | tr '\n' ' ')" || ebgDeps=""
            ebgVer="$(bwPkg query %v go)" || ebgVer=""
            info "go ${ebgVer} is installed, but not by this installer: used for the build and left installed — if nothing needs it: pkg delete go ${ebgDeps% }"
        else
            info "$(command -v go) is not a package: used for the build and left alone"
        fi
        unset ebgDeps ebgVer
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} pkg install -y go (for the build only: what it adds is recorded in $(birdwatcherBuildPkgsPath) and removed again after the build)"
        return 0
    fi

    info "installing go for the build (removed again once the build is done)"
    ebgBefore="$(bwPkg query -a %n)" || ebgBefore=""
    ebgRc=0
    pkg install -y go < /dev/null > /dev/null 2>&1 || ebgRc=$?
    ebgAfter="$(bwPkg query -a %n)" || ebgAfter=""
    ebgAdded="$({ printf '%s\n' "$ebgBefore"; echo '#after'; printf '%s\n' "$ebgAfter"; } \
        | awk '$0 == "#after" { a = 1; next } !a { had[$0] = 1; next } $0 != "" && !($0 in had)')"
    ebgList=""
    for ebgName in $ebgAdded; do
        ebgT="$(bwPkg query %t "$ebgName")" || ebgT=""
        case "$ebgT" in
            '' | *[!0-9]*)
                warn "could not read when $ebgName was installed — not recorded; after the build: pkg delete $ebgName"
                ;;
            *)
                bwRecordAdd "$ebgName" "$ebgT"
                ebgList="$ebgList $ebgName"
                ;;
        esac
    done
    if [ -n "$ebgList" ]; then
        if saveBuildGoRecord; then
            info "installed for the build:$ebgList (recorded in $(birdwatcherBuildPkgsPath))"
        else
            warn "could not write $(birdwatcherBuildPkgsPath) — installed for the build:$ebgList; removed after this build, but a failed removal is not retried"
        fi
    fi
    unset ebgBefore ebgAfter ebgAdded ebgList ebgName ebgT
    [ "$ebgRc" -eq 0 ] && command -v go > /dev/null 2>&1
}

# The Go that installers before pfoundation/opencache#327 installed for the
# build and never removed (go and go125 on oix1, 191 MiB). Adopted (recorded,
# so removeBuildGo removes it after the rebuild) only while the binary exists
# without a marker, nothing is recorded yet, and go was installed at most
# BW_LEGACY_GO_WINDOW (600 s) before the binary was written: the old build ran
# `pkg install -y go` right before `go build` (14 s on oix1). go's automatic
# dependencies installed in the same window come with it. A go installed
# earlier, or reinstalled or upgraded since (its install time is then after
# the binary's), is someone else's and stays. BW_ADOPTED=1 also removes that
# build's caches in root's home (removeLegacyGoCaches).
adoptLegacyBuildGo() {
    BW_ADOPTED=0
    algBin="$(birdwatcherBinPath)"
    [ -x "$algBin" ] && [ ! -e "$(birdwatcherBuildInfoPath)" ] && [ -z "$BW_GO_RECORD" ] \
        && bwPkg info -e go || return 0
    algBinT="$(fileMtime "$algBin")"
    algGoT="$(bwPkg query %t go)" || algGoT=""
    case "$algBinT:$algGoT" in
        :* | *: | *[!0-9:]*) return 0 ;;
    esac
    algAge=$((algBinT - algGoT))
    [ "$algAge" -ge 0 ] && [ "$algAge" -le "$BW_LEGACY_GO_WINDOW" ] || return 0

    bwRecordAdd go "$algGoT"
    algNames="go"
    for algDep in $(bwPkg query %dn go); do
        algT="$(bwPkg query %t "$algDep")" || algT=""
        algAuto="$(bwPkg query %a "$algDep")" || algAuto=""
        case "$algT" in '' | *[!0-9]*) continue ;; esac
        [ "$algAuto" = 1 ] && [ $((algBinT - algT)) -ge 0 ] \
            && [ $((algBinT - algT)) -le "$BW_LEGACY_GO_WINDOW" ] || continue
        bwRecordAdd "$algDep" "$algT"
        algNames="$algNames $algDep"
    done
    saveBuildGoRecord \
        || warn "could not write $(birdwatcherBuildPkgsPath) — the old Go is removed after this build, but a failed removal is not retried"
    BW_ADOPTED=1
    info "$algNames: installed by an older installer for the birdwatcher build on $(epochUtc "$algGoT") (${algAge} s before the binary) — removed after the rebuild, with that build's Go caches in ${OC_BIRDWATCHER_ROOT_HOME:-/root}"
    unset algBin algBinT algGoT algAge algNames algDep algT algAuto
    return 0
}

# Deletes the recorded packages that are still installed with their recorded
# install time — all of them or none: while a package outside the record
# requires one, nothing is deleted and the record stays for the next run. A
# recorded package that is gone, or was reinstalled since, leaves the record.
removeBuildGo() {
    [ -n "$BW_GO_RECORD" ] || return 0
    rbgFile="$(birdwatcherBuildPkgsPath)"
    rbgDel=""
    rbgKeep=""
    while read -r rbgName rbgT; do
        [ -n "$rbgName" ] || continue
        bwPkg info -e "$rbgName" || continue
        rbgNow="$(bwPkg query %t "$rbgName")" || rbgNow=""
        if [ "$rbgNow" != "$rbgT" ]; then
            info "$rbgName was reinstalled or upgraded since it was installed for the birdwatcher build — left installed, no longer the installer's to remove"
            continue
        fi
        rbgDel="$rbgDel $rbgName"
        rbgKeep="$(printf '%s\n%s %s' "$rbgKeep" "$rbgName" "$rbgT")"
    done << EOF
$BW_GO_RECORD
EOF
    BW_GO_RECORD="$(printf '%s\n' "$rbgKeep" | awk 'NF == 2')"
    rbgDel="${rbgDel# }"
    if [ -z "$rbgDel" ]; then
        saveBuildGoRecord || :
        unset rbgFile rbgDel rbgKeep rbgName rbgT rbgNow
        return 0
    fi

    rbgBlock=""
    for rbgName in $rbgDel; do
        for rbgUser in $(bwPkg query %rn "$rbgName"); do
            case " $rbgDel " in
                *" $rbgUser "*) ;;
                *) rbgBlock="${rbgBlock:+$rbgBlock, }$rbgUser requires $rbgName" ;;
            esac
        done
    done
    if [ -n "$rbgBlock" ]; then
        saveBuildGoRecord || :
        warn "not removing $rbgDel (installed for the birdwatcher build): $rbgBlock — kept in $rbgFile, so the next install-freebsd.sh run retries; delete that file to keep them"
    elif [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} pkg delete -y $rbgDel (installed for the birdwatcher build)"
    else
        # shellcheck disable=SC2086 # a word list on purpose
        pkg delete -y $rbgDel < /dev/null > /dev/null 2>&1 || :
        rbgLeft=""
        for rbgName in $rbgDel; do
            if bwPkg info -e "$rbgName"; then
                rbgLeft="$rbgLeft $rbgName"
            fi
        done
        BW_GO_RECORD="$(printf '%s\n' "$BW_GO_RECORD" | awk -v left="$rbgLeft " 'NF == 2 && index(left, " " $1 " ")')"
        if [ -z "$rbgLeft" ]; then
            saveBuildGoRecord || warn "could not remove $rbgFile"
            ok "removed the Go installed for the birdwatcher build: $rbgDel"
        else
            saveBuildGoRecord || :
            warn "pkg delete -y $rbgDel failed:$rbgLeft still installed — kept in $rbgFile, so the next install-freebsd.sh run retries"
        fi
    fi
    unset rbgFile rbgDel rbgKeep rbgName rbgT rbgNow rbgBlock rbgUser rbgLeft
    return 0
}

# The old build's Go caches in root's home, once its Go is adopted: GOCACHE,
# GOMODCACHE and Go's telemetry directory. Their parents go only when that
# leaves them empty; nothing else in ~/go (src, bin) is touched.
removeLegacyGoCaches() {
    rlgHome="${OC_BIRDWATCHER_ROOT_HOME:-/root}"
    rlgGone=""
    for rlgDir in .cache/go-build go/pkg/mod .config/go/telemetry; do
        [ -e "$rlgHome/$rlgDir" ] || [ -L "$rlgHome/$rlgDir" ] || continue
        if [ "$DRY_RUN" -eq 1 ] || rm -rf "${rlgHome:?}/$rlgDir"; then
            rlgGone="$rlgGone $rlgHome/$rlgDir"
        else
            warn "could not remove $rlgHome/$rlgDir (the old birdwatcher build's Go cache) — remove it by hand"
        fi
    done
    if [ "$DRY_RUN" -eq 1 ]; then
        [ -z "$rlgGone" ] \
            || echo "    ${C_YELLOW}dry-run${C_RESET} rm -rf$rlgGone (the old birdwatcher build's Go caches; their parents too, once empty)"
    else
        for rlgDir in go/pkg go .cache .config/go .config; do
            [ ! -d "$rlgHome/$rlgDir" ] || rmdir "$rlgHome/$rlgDir" 2> /dev/null || :
        done
        [ -z "$rlgGone" ] || ok "removed the old birdwatcher build's Go caches:$rlgGone"
    fi
    unset rlgHome rlgGone rlgDir
    return 0
}

# fetchBirdwatcherSource DIR — BIRDWATCHER_COMMIT fetched by its SHA alone and
# checked out in DIR: what is built is the pin or nothing. 1: the fetch
# failed; 2: HEAD is not the pin (BW_FETCHED_HEAD says what it is).
fetchBirdwatcherSource() {
    BW_FETCHED_HEAD=""
    git init -q "$1" < /dev/null > /dev/null 2>&1 \
        && env GIT_TERMINAL_PROMPT=0 timeout -k 5 120 \
            git -C "$1" fetch -q --depth 1 "$BIRDWATCHER_REPO" "$BIRDWATCHER_COMMIT" < /dev/null > /dev/null 2>&1 \
        && git -C "$1" checkout -q FETCH_HEAD < /dev/null > /dev/null 2>&1 \
        || return 1
    BW_FETCHED_HEAD="$(git -C "$1" rev-parse HEAD 2> /dev/null)" || BW_FETCHED_HEAD=""
    [ "$BW_FETCHED_HEAD" = "$BIRDWATCHER_COMMIT" ] || return 2
}

# Runs a command with every path Go writes to inside the build directory: no
# go.env, module cache, build cache or telemetry in root's home, and only the
# installed toolchain (never one go.mod asks to download).
bwGoEnv() {
    env HOME="$BW_ROOT/home" XDG_CONFIG_HOME="$BW_ROOT/home/.config" \
        XDG_CACHE_HOME="$BW_ROOT/home/.cache" GOPATH="$BW_ROOT/gopath" \
        GOMODCACHE="$BW_ROOT/gopath/pkg/mod" GOCACHE="$BW_ROOT/gocache" \
        GOTMPDIR="$BW_ROOT/tmp" GOENV=off GOTOOLCHAIN=local \
        GOFLAGS="-buildvcs=false -modcacherw" "$@"
}

# buildBirdwatcher SRC — go build of SRC into BW_ROOT/birdwatcher, under nice,
# bounded at 600 s. BW_BUILT_VERSION is what its /version (and every
# response's api.Version) answers: <VERSION file>_<sha12>, as upstream's
# Makefile stamps it (without -X it is a hard-coded 2.0.0). BW_BUILD_RC is
# go's exit status (124: timed out), BW_GO_VERSION the go that built it.
buildBirdwatcher() {
    bbApp="$(sed -n 1p "$1/VERSION" 2> /dev/null | tr -cd '0-9A-Za-z._-')" || bbApp=""
    BW_BUILT_VERSION="${bbApp:-unknown}_$(printf '%s' "$BIRDWATCHER_COMMIT" | cut -c1-12)"
    BW_BUILD_RC=0
    BW_GO_VERSION=""
    unset bbApp
    mkdir -p "$BW_ROOT/home" "$BW_ROOT/tmp" || { BW_BUILD_RC=1; return 1; }
    (cd "$1" && bwGoEnv timeout -k 10 600 nice -n 20 go build -trimpath \
        -ldflags "-X main.VERSION=$BW_BUILT_VERSION" -o "$BW_ROOT/birdwatcher" .) \
        < /dev/null > "$BW_ROOT/build.log" 2>&1 || BW_BUILD_RC=$?
    [ "$BW_BUILD_RC" -eq 0 ] && [ -s "$BW_ROOT/birdwatcher" ] || return 1
    BW_GO_VERSION="$(bwGoEnv go env GOVERSION < /dev/null 2> /dev/null | tr -cd '0-9A-Za-z._+-')" \
        || BW_GO_VERSION=""
}

# installBirdwatcherBinary FILE — copied next to the binary and renamed over
# it, never written over it: the running birdwatcher keeps its binary until
# doUpgrade restarts it.
installBirdwatcherBinary() {
    ibbBin="$(birdwatcherBinPath)"
    ibbNew=""
    if mkdir -p "${ibbBin%/*}" && ibbNew="$(mktemp "${ibbBin%/*}/.birdwatcher.XXXXXX")" \
        && cp "$1" "$ibbNew" && chmod 0755 "$ibbNew" && mv -f "$ibbNew" "$ibbBin"; then
        unset ibbBin ibbNew
        return 0
    fi
    [ -z "$ibbNew" ] || rm -f "$ibbNew"
    unset ibbBin ibbNew
    return 1
}

installBirdwatcher() {
    step "Birdwatcher (best-effort)"

    bwBin="$(birdwatcherBinPath)"
    bwMarker="$(birdwatcherBuildInfoPath)"
    bwRecipe="$(birdwatcherRecipe)"
    bwShort="$(printf '%s' "$BIRDWATCHER_COMMIT" | cut -c1-12)"
    loadBuildGoRecord
    BW_ADOPTED=0

    if birdwatcherBuildCurrent "$bwRecipe"; then
        ok "birdwatcher already built from $bwShort ($bwMarker)"
        removeBuildGo
        unset bwBin bwMarker bwRecipe bwShort
        return 0
    fi
    if [ ! -x "$bwBin" ]; then
        bwWhy="not installed"
        bwKeep="birdwatcher stays absent (prefix-monitor uses birdc directly; only its HTTP fallback is lost)"
    elif [ ! -f "$bwMarker" ]; then
        bwWhy="no build record: built by an older installer from an unknown upstream commit"
        bwKeep="keeping the installed one"
    else
        bwWhy="built from another recipe: $(sed -n 1p "$bwMarker" 2> /dev/null || :)"
        bwKeep="keeping the installed one"
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} build birdwatcher $bwShort ($BIRDWATCHER_REPO) -> $bwBin and record it in $bwMarker — $bwWhy"
    else
        info "building birdwatcher $bwShort ($bwWhy)"
    fi
    adoptLegacyBuildGo
    if [ "$DRY_RUN" -eq 1 ]; then
        ensureBuildGo || :
        removeBuildGo
        [ "$BW_ADOPTED" -ne 1 ] || removeLegacyGoCaches
        unset bwBin bwMarker bwRecipe bwShort bwWhy bwKeep
        return 0
    fi

    bwFail=""
    BW_ROOT="$(mktemp -d "${OC_BIRDWATCHER_BUILD_ROOT:-/var/tmp}/opencache-birdwatcher.XXXXXX" 2> /dev/null)" \
        || BW_ROOT=""
    if [ -z "$BW_ROOT" ]; then
        bwFail="could not create a build directory in ${OC_BIRDWATCHER_BUILD_ROOT:-/var/tmp}"
    else
        bwRc=0
        fetchBirdwatcherSource "$BW_ROOT/src" || bwRc=$?
        if [ "$bwRc" -eq 1 ]; then
            bwFail="could not fetch commit $bwShort from $BIRDWATCHER_REPO"
        elif [ "$bwRc" -ne 0 ]; then
            bwFail="the fetched source is commit ${BW_FETCHED_HEAD:-(none)}, not $BIRDWATCHER_COMMIT"
        elif ! ensureBuildGo; then
            bwFail="go is not available (pkg install -y go failed)"
        elif ! buildBirdwatcher "$BW_ROOT/src"; then
            if [ "$BW_BUILD_RC" -eq 124 ]; then
                bwFail="go build timed out after 600 s"
            else
                bwFail="go build failed (exit $BW_BUILD_RC)"
            fi
        elif ! installBirdwatcherBinary "$BW_ROOT/birdwatcher"; then
            bwFail="could not move the new binary into place ($bwBin)"
        fi
    fi

    if [ -z "$bwFail" ]; then
        { mkdir -p "$(dirname "$bwMarker")" && printf '%s\n' "$bwRecipe" | writeAtomic "$bwMarker" 644; } \
            || warn "could not write $bwMarker — the next run builds birdwatcher again"
        bwBom="$(birdwatcherBomPath)"
        { mkdir -p "$(dirname "$bwBom")" \
            && printf 'commit=%s\nsource=%s\nversion=%s\ngoVersion=%s\nbuiltAt=%s\n' \
                "$BIRDWATCHER_COMMIT" "$BIRDWATCHER_REPO" "$BW_BUILT_VERSION" \
                "${BW_GO_VERSION:-unknown}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            | writeAtomic "$bwBom" 644; } \
            || warn "could not record the birdwatcher build in $bwBom (the inventory reports its commit as unknown)"
        ok "birdwatcher $BW_BUILT_VERSION built from $BIRDWATCHER_COMMIT${BW_GO_VERSION:+ with $BW_GO_VERSION} and installed ($bwBin)"
    else
        warn "birdwatcher $bwShort not built: $bwFail — $bwKeep; the next run retries"
        if [ -n "$BW_ROOT" ] && [ -s "$BW_ROOT/build.log" ]; then
            tail -n 10 "$BW_ROOT/build.log" | sed 's/^/          /' >&2
        fi
    fi
    if [ -n "$BW_ROOT" ] && ! rm -rf "$BW_ROOT"; then
        warn "could not remove the build directory $BW_ROOT"
    fi
    BW_ROOT=""
    removeBuildGo
    [ "$BW_ADOPTED" -ne 1 ] || removeLegacyGoCaches
    unset bwBin bwMarker bwRecipe bwShort bwWhy bwKeep bwFail bwRc bwBom
    return 0
}

# ── Services (rc.d + newsyslog + enables) ────────────────────────────────────
installServices() {
    step "Services (rc.d)"

    for f in "$INSTALL_DIR"/freebsd/rc.d/*; do
        run install -m 0755 "$f" "/usr/local/etc/rc.d/$(basename "$f")"
    done
    ok "rc.d scripts installed"

    run mkdir -p /usr/local/etc/newsyslog.conf.d /var/log/opencache
    run install -m 0644 "$INSTALL_DIR/freebsd/newsyslog-opencache.conf" /usr/local/etc/newsyslog.conf.d/opencache.conf
    ok "newsyslog rotation installed"

    run sysrc -q opencache_root="$INSTALL_DIR" > /dev/null
    run sysrc -q opencache_nginx_enable=YES > /dev/null
    run sysrc -q opencache_watcher_enable=YES > /dev/null
    run sysrc -q opencache_prefix_monitor_enable=YES > /dev/null
    run sysrc -q opencache_bird_enable=YES > /dev/null
    # Re-adds the content-class aliases at boot from the list the watcher
    # writes (/var/db/opencache/class-addresses.list); a no-op without one.
    # The aliases themselves never go into rc.conf.
    run sysrc -q opencache_addresses_enable=YES > /dev/null
    # Local caching resolver for nginx (pfoundation/opencache#102): base
    # local-unbound on 127.0.0.1:5353 with the config the watcher writes
    # (env/unbound.conf). The host's /etc/resolv.conf and FreeBSD's own
    # local_unbound service are never touched. nginx is pointed at it only
    # once the watcher's probe gets answers, so enabling it restarts nothing.
    if [ "$SKIP_LOCAL_RESOLVER" -eq 1 ]; then
        run sysrc -q opencache_resolver_enable=NO > /dev/null
        info "local resolver not enabled (--skip-local-resolver): nginx keeps the public resolvers"
    elif [ -x "${OC_LOCAL_UNBOUND_BIN:-/usr/sbin/local-unbound}" ] || [ "$DRY_RUN" -eq 1 ]; then
        run sysrc -q opencache_resolver_enable=YES > /dev/null
    else
        run sysrc -q opencache_resolver_enable=NO > /dev/null
        warn "${OC_LOCAL_UNBOUND_BIN:-/usr/sbin/local-unbound} missing (world built WITHOUT_UNBOUND?) — local resolver not enabled; nginx keeps the public resolvers"
    fi
    # Filtered resolver for dynamic origins (pfoundation/opencache#467): a
    # second local-unbound on 127.0.0.1:5354 (env/unbound-dyn.conf) that never
    # returns a loopback, private or own address. Dynamic-origin lookups go
    # nowhere else (they fail closed without it), so it is enabled whatever
    # --skip-local-resolver says; on a PoP without a dynamic origin it only
    # idles.
    if [ -x "${OC_LOCAL_UNBOUND_BIN:-/usr/sbin/local-unbound}" ] || [ "$DRY_RUN" -eq 1 ]; then
        run sysrc -q opencache_dynresolver_enable=YES > /dev/null
    else
        run sysrc -q opencache_dynresolver_enable=NO > /dev/null
        warn "${OC_LOCAL_UNBOUND_BIN:-/usr/sbin/local-unbound} missing — the dynamic-origin resolver is not enabled; dynamic origins fail closed on this PoP"
    fi
    # The pkg's own bird rc script must stay OFF — opencache_bird replaces it
    # (it renders bird.conf from the KVS-driven env on every start).
    run sysrc -q bird_enable=NO > /dev/null
    # Defense against muscle memory: an operator who types `service bird
    # onestart` (the pkg script) must not get a DIFFERENT bird — pkg-default
    # config, no BGP session, but the right control socket, so birdc answers
    # and everything LOOKS alive. Point the pkg script's config variable at
    # the SAME rendered file so both entry points agree; opencache_bird
    # remains the enabled, supported one (it is what re-renders on start).
    run sysrc -q bird_config="/usr/local/etc/opencache/bird.conf" > /dev/null

    if command -v birdwatcher > /dev/null 2>&1 || [ "$DRY_RUN" -eq 1 ]; then
        run sysrc -q opencache_birdwatcher_enable=YES > /dev/null
    else
        run sysrc -q opencache_birdwatcher_enable=NO > /dev/null
    fi
    if command -v nginx-prometheus-exporter > /dev/null 2>&1 || [ "$DRY_RUN" -eq 1 ]; then
        run sysrc -q opencache_nginx_exporter_enable=YES > /dev/null
    else
        run sysrc -q opencache_nginx_exporter_enable=NO > /dev/null
    fi
    if command -v alloy > /dev/null 2>&1 || [ "$DRY_RUN" -eq 1 ]; then
        run sysrc -q opencache_alloy_enable=YES > /dev/null
    else
        run sysrc -q opencache_alloy_enable=NO > /dev/null
        markLogShippingOff
    fi
    ok "services enabled in rc.conf"
}

# Start opencache_resolver when it is enabled, not running yet and the
# watcher has written its config. A running one is left alone (a restart
# would empty its cache; the watcher reloads it when the config changes).
# Without the config yet, the watcher starts it after its first cycle.
startLocalResolver() {
    [ -n "$(rcEnabled opencache_resolver)" ] || return 0
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} service opencache_resolver start (when not running)" >&2
        return 0
    fi
    if service opencache_resolver status > /dev/null 2>&1; then
        info "local resolver already running — left alone"
    elif [ -f "$INSTALL_DIR/env/unbound.conf" ]; then
        svc start opencache_resolver
    else
        info "env/unbound.conf not written yet — the watcher starts opencache_resolver after its first cycle"
    fi
}

# Start opencache_dynresolver the same way (pfoundation/opencache#467): when
# enabled, not running and its config (env/unbound-dyn.conf) is written.
startDynResolver() {
    [ -n "$(rcEnabled opencache_dynresolver)" ] || return 0
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} service opencache_dynresolver start (when not running)" >&2
        return 0
    fi
    if service opencache_dynresolver status > /dev/null 2>&1; then
        info "dynamic-origin resolver already running — left alone"
    elif [ -f "$INSTALL_DIR/env/unbound-dyn.conf" ]; then
        svc start opencache_dynresolver
    else
        info "env/unbound-dyn.conf not written yet — the watcher starts opencache_dynresolver after its first cycle"
    fi
}

svc() {
    # service(8) wrapper: tolerant (a failed start must not abort the whole
    # install) but never SILENT — swallowing the error output is how a dead
    # bird on first deploy went undiagnosed.
    #
    # ⚠ Output is captured through a FILE, never a pipe, and that is load
    # bearing. A daemon started here inherits this shell's stdout/stderr and may
    # keep them open for its entire life; command substitution does not wait for
    # the COMMAND to exit, it waits for every writer to close the pipe. So
    # `svcOut="$(service … start 2>&1)"` hangs until the daemon dies — which for
    # a successful start is never. That is exactly what happened with nginx:
    # `error_log stderr` set cycle->log_use_stderr, which suppressed the dup2
    # that would otherwise have repointed fd 2 at the error log, and ngx_daemon()
    # leaves STDERR alone by design. The installer stopped dead at "nginx was
    # down — starting it" with nginx running perfectly.
    #
    # nginx.conf no longer declares that sink, so nginx itself is fixed at the
    # source. This stays because the hazard is generic: any daemon reachable
    # through here can reintroduce it, and an installer that hangs is far worse
    # than one that loses a few lines of service output.
    action="$1"; name="$2"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} service $name $action" >&2
        return 0
    fi
    # mktemp: 0600 at a name nobody can create first — the fixed
    # opencache-svc.<pid>.log could be planted as a symlink for root to write
    # through. Without one the output is not kept.
    if ! svcLog="$(mktemp "${TMPDIR:-/tmp}/opencache-svc.XXXXXX" 2> /dev/null)"; then
        warn "could not create a temp file for the output of service $name $action — it is not shown"
        service "$name" "$action" < /dev/null > /dev/null 2>&1 \
            || warn "service $name $action FAILED"
        return 0
    fi
    # </dev/null too: a service script that reads stdin would otherwise block on
    # the installer's, which under `curl … | sh` is the download stream.
    if service "$name" "$action" < /dev/null > "$svcLog" 2>&1; then
        rm -f "$svcLog"
        return 0
    fi
    warn "service $name $action FAILED:"
    tail -3 "$svcLog" 2> /dev/null | sed 's/^/          /' >&2
    rm -f "$svcLog"
    return 0
}

# The watcher's reload ledger (OC_RELOAD_STATE_FILE, as the watcher reads it).
reloadStatePath() { echo "${OC_RELOAD_STATE_FILE:-/var/db/opencache/reload-state.json}"; }

# deployServices' hold (pfoundation/opencache#296), once the first config set
# is there: wait (60 s at most) for the watcher's first apply — the reload
# ledger moves from $1, its checksum before the watcher (re)started; the
# drain marker made it a `skipped` apply — and for the env/.env.nginx the same
# cycle writes right after it, then mount the memory tier at that size when it
# differs (nothing uses it yet). Exit 1 when nothing is mounted afterwards:
# nginx must not start.
memoryTierBeforeFirstStart() {
    mbfWait=0
    while [ "$mbfWait" -lt 60 ]; do
        [ "$(cksum 2> /dev/null < "$(reloadStatePath)")" = "$1" ] || break
        mbfWait=$((mbfWait + 1)); sleep 1
    done
    if [ "$mbfWait" -ge 60 ]; then
        warn "the watcher's first apply was not recorded within 60s ($(reloadStatePath)) — the memory tier is checked against what is configured now"
    else
        # env/.env.nginx is written right after the apply, in the same cycle.
        sleep 2
    fi
    unset mbfWait
    memoryTierPlan
    case "$MT_ACTION" in
        none) memoryTierDescribe ;;
        refused)
            memoryTierDescribe
            memoryTierNotApplied "it would grow past host RAM ($MTG_TEXT)" "lower nodeConfig.cache.memoryTierTotalSize, the memory zones' maxSize or the keys_zone sizes, then run install-freebsd.sh --upgrade"
            ;;
        remount)
            memoryTierDescribe "remounting before nginx starts (nothing is cached yet)"
            mbfRc=0
            remountMemoryTier || mbfRc=$?
            [ "$mbfRc" -ne 2 ] || return 1
            ;;
    esac
    return 0
}

# A signal while deployServices holds the first nginx start: a tmpfs back on
# the memory tier, the drain marker this run created removed (the watcher then
# starts nginx as it would have), exit.
deployHoldInterrupted() {
    trap - INT TERM HUP
    memoryTierRestoreMount
    if [ "$MEMORY_TIER_HOLD" -eq 1 ]; then
        rm -f "$DRAIN_MARKER"
        MEMORY_TIER_HOLD=0
    fi
    warn "install interrupted while starting services — re-run the installer to finish"
    exit "$1"
}
deployHoldOnInt() { deployHoldInterrupted 130; }
deployHoldOnTerm() { deployHoldInterrupted 143; }
deployHoldOnHup() { deployHoldInterrupted 129; }

deployServices() {
    step "Start"

    if [ "$NO_DEPLOY" -eq 1 ]; then
        syncHostname
        info "skipped (--no-deploy)"
        info "start later with: service opencache_bird start; service opencache_watcher start; …"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        syncHostname
        echo "    ${C_YELLOW}dry-run${C_RESET} start class addresses, bird, watcher (initial config generation), nginx, monitor, exporter, alloy"
        if ! service opencache_nginx status > /dev/null 2>&1; then
            echo "    ${C_YELLOW}dry-run${C_RESET} nginx is not running: hold its first start with $DRAIN_MARKER until the watcher's first cycle wrote MEMORY_CACHE_SIZE_BYTES, remount the memory tier at that size when it differs, then start nginx"
        fi
        return 0
    fi

    # ORDER IS LOAD-BEARING. The watcher's first cycle produces BOTH the
    # initial config set (nginx wants it before first start) AND the
    # nodeConfig-derived env files — env/.env.bird in particular, without
    # which opencache_bird renders an EMPTY bird.conf (envsubst substitutes
    # blanks) and BIRD exits on a parse error. Starting bird before the
    # watcher is exactly the first-deploy bug this ordering fixes.
    #
    # The memory tier's size comes from the watcher's first cycle, which on a
    # node without a running nginx also STARTS nginx — on the 8 GiB fallback
    # configureTmpfs mounted, since the size is written after the apply. The
    # drain marker holds that start: the cycle records a `skipped` apply, the
    # tmpfs is remounted at the generated size while nothing uses it, and the
    # nginx start below removes the marker (pfoundation/opencache#296).
    dsHold=0
    if ! service opencache_nginx status > /dev/null 2>&1; then
        dsHold=1
        if [ ! -e "$DRAIN_MARKER" ] && : > "$DRAIN_MARKER" 2> /dev/null; then
            MEMORY_TIER_HOLD=1
        fi
        dsLedgerBefore="$(cksum 2> /dev/null < "$(reloadStatePath)")" || dsLedgerBefore=""
        trap deployHoldOnInt INT
        trap deployHoldOnTerm TERM
        trap deployHoldOnHup HUP
    fi

    # RESTART, not start: on a re-run the watcher may already be running, and
    # it keeps the .env (BAAS_*, POP_ID) and the code it started with — it
    # retries a failing BaaS instead of exiting. rc.subr's restart ignores a
    # failed stop, so on a fresh install this is a plain start.
    svc restart opencache_watcher
    info "waiting for the first generated config set (up to 180s)…"
    i=0
    while [ "$i" -lt 180 ]; do
        [ -n "$(find "$INSTALL_DIR/nginx/generated" -maxdepth 1 -name '*.conf' 2> /dev/null | head -1)" ] && break
        i=$((i + 5)); sleep 5
    done
    dsGenerated=0
    if [ "$i" -ge 180 ]; then
        warn "no generated configs after 180s — check: tail -50 /var/log/opencache/watcher.log"
        warn "(BAAS_HOST/BAAS_TOKEN/BAAS_VERSION/POP_ID wrong or unreachable is the usual cause)"
        warn "fix $ENV_FILE, then: service opencache_watcher restart"
    else
        ok "config set generated after ${i}s"
        dsGenerated=1
    fi

    dsNoNginx=0
    if [ "$dsGenerated" -eq 1 ]; then
        if [ "$dsHold" -eq 1 ]; then
            memoryTierBeforeFirstStart "$dsLedgerBefore" || dsNoNginx=1
        else
            memoryTierPlan
            case "$MT_ACTION" in
                remount | refused)
                    warn "memory tier: $(memoryTierSizesText) — not remounted: nginx is running; install-freebsd.sh --upgrade applies it (one nginx restart inside its drain)"
                    memoryTierNotApplied "nginx is running and this run does not drain" "run install-freebsd.sh --upgrade"
                    ;;
                none) memoryTierDescribe ;;
            esac
        fi
    fi

    # The watcher's first cycle has just written SERVER_NAME; nginx and Alloy
    # read the hostname when they start, so it must be right before they do.
    syncHostname

    # ...and the first generated set names the cache directories, which did
    # not exist yet when scanCacheDisks ran on a fresh install.
    hardenConfiguredCacheMounts

    # Before bird and nginx, like at boot. Idempotent: it only adds listed
    # class aliases that are missing (the watcher's first cycle has usually
    # added them already); without a list it does nothing.
    svc start opencache_addresses
    startLocalResolver
    startDynResolver

    if [ -f "$INSTALL_DIR/env/.env.bird" ]; then
        svc start opencache_bird
        svc start opencache_birdwatcher
    else
        warn "env/.env.bird not written yet (no nodeConfig for this POP_ID?) — NOT starting bird"
        warn "once the watcher writes it: service opencache_bird start && service opencache_birdwatcher start"
    fi

    # A re-run on a serving node: `start` leaves a running nginx alone, and a
    # master's TZ (or its missing one) survives a reload, so restart it to pin
    # TZ=UTC.
    if [ "$dsNoNginx" -eq 1 ]; then
        warn "nginx is NOT started: nothing is mounted at the memory tier (see above); the drain marker $DRAIN_MARKER stays, so the watcher does not start it either"
    elif service opencache_nginx status > /dev/null 2>&1 && nginxNeedsUtcRestart; then
        info "nginx is not on UTC ($NGINX_TZ_REASON) — restarting it, so it names the access logs by the UTC hour"
        svc restart opencache_nginx
    else
        # Its prestart removes the drain marker the hold created (an install
        # writes no drain hold: that is --upgrade's, holdDrainForUpgrade).
        svc start opencache_nginx
    fi
    if [ "$dsHold" -eq 1 ]; then
        trap - INT TERM HUP
        MEMORY_TIER_HOLD=0
    fi
    unset dsHold dsLedgerBefore dsGenerated dsNoNginx
    svc start opencache_prefix_monitor
    svc start opencache_nginx_exporter
    svc start opencache_alloy
    ok "services started"
}

verifyInstall() {
    step "Verify"

    if [ "$NO_DEPLOY" -eq 1 ] || [ "$DRY_RUN" -eq 1 ]; then
        info "skipped"
        return 0
    fi

    if [ -f /etc/ssl/certs/ca-certificates.crt ]; then
        ok "CA bundle present (generated configs reference it for TLS trust)"
    else
        warn "/etc/ssl/certs/ca-certificates.crt MISSING — staged nginx -t will fail every cycle"
    fi

    sleep 2
    if fetch -qo /dev/null -T 10 "http://127.0.0.1/oc-cgi/health" 2> /dev/null; then
        ok "nginx answers /oc-cgi/health on :80"
    else
        warn "http://127.0.0.1/oc-cgi/health not answering (yet) — check 'service opencache_nginx status' and /var/log/nginx/error.log"
    fi
    if birdc show status > /dev/null 2>&1; then
        ok "BIRD is up ($(birdc show status 2> /dev/null | sed -n '$p' | tr -d '\r'))"
        # birdc answering is NOT proof the right bird is running: the pkg's
        # own rc script (`service bird onestart`) starts BIRD on the same
        # control socket but with a different config and therefore no BGP
        # session. Check the running process actually loaded ours.
        if ! pgrep -qf 'bird .*-c /usr/local/etc/opencache/bird.conf' 2> /dev/null; then
            warn "BIRD is running WITHOUT the opencache-rendered config (started via the pkg 'bird' script?)"
            warn "fix: service bird onestop 2>/dev/null; service opencache_bird restart"
        fi
    else
        warn "birdc cannot reach BIRD — run 'service opencache_bird start' and read its output"
    fi
    for s in opencache_nginx opencache_watcher opencache_prefix_monitor opencache_bird; do
        if service "$s" status > /dev/null 2>&1; then
            ok "$s running"
        else
            warn "$s NOT running"
        fi
    done

    readClockState
    if [ "$CLOCK_SYNCED" = "yes" ]; then
        ok "clock $(describeClock)"
    elif [ "$SKIP_NTP" -eq 1 ] && [ "$CLOCK_DAEMON" = "none" ]; then
        warn "no time daemon running (--skip-ntp) — the clock is not being kept in sync"
    else
        warn "clock $(describeClock) — re-check with scripts/health-check.sh"
    fi
}

# ── Upgrade drain ────────────────────────────────────────────────────────────
# svc with its exit status (svc only warns): service $2 $1. Output through a
# FILE, never a pipe (see svc); shown on failure, and kept in SVC_RESULT_OUT
# (read from the file once the command returned).
svcResult() {
    srAction="$1"; srName="$2"; SVC_RESULT_OUT=""
    if ! srLog="$(mktemp "${TMPDIR:-/tmp}/opencache-svc.XXXXXX" 2> /dev/null)"; then
        service "$srName" "$srAction" < /dev/null > /dev/null 2>&1 || return 1
        return 0
    fi
    if service "$srName" "$srAction" < /dev/null > "$srLog" 2>&1; then
        SVC_RESULT_OUT="$(cat "$srLog" 2> /dev/null)" || SVC_RESULT_OUT=""
        rm -f "$srLog"
        return 0
    fi
    SVC_RESULT_OUT="$(cat "$srLog" 2> /dev/null)" || SVC_RESULT_OUT=""
    warn "service $srName $srAction FAILED:"
    tail -3 "$srLog" 2> /dev/null | sed 's/^/          /' >&2
    rm -f "$srLog"
    return 1
}
nginxDrainVerb() { svcResult "$1" opencache_nginx; }

# The previous release's watcher stops right before the drain
# (pfoundation/opencache#280), and the new one starts once nginx has
# restarted, reloaded or started (startUpgradeWatcher). The old one predates
# #264's apply deferral: during the drain it still regenerated and reloaded
# nginx on a KVS change, loading the new config — and, after a rebuild, the new
# modules — into the master about to be replaced (a version bump fails that
# HUP and records a failed apply). Until the new one runs (the drain and the
# restarts, ~5–6 min) no KVS change is applied — nginx config, BIRD/anycast,
# pf, class addresses, env defaults —; its first cycle applies what changed.
# With --no-drain and with nginx down too: only the drain wait is skipped.
# From here to the end of the restart step INT/TERM/HUP start the watcher
# again (upgradeInterrupted), so an interrupted upgrade never leaves it
# stopped. UPGRADE_WATCHER_STOPPED is set BEFORE the stop: a signal during it
# is acted on once the stop returns.
stopWatcherForUpgrade() {
    step "Config watcher"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} service opencache_watcher stop — started again once nginx has restarted or reloaded"
        return 0
    fi
    UPGRADE_PHASE=drain
    upgradeTraps
    if ! service opencache_watcher status < /dev/null > /dev/null 2>&1; then
        info "not running — nothing to stop (it starts once nginx has restarted or reloaded)"
        return 0
    fi
    UPGRADE_WATCHER_STOPPED=1
    svc stop opencache_watcher
    if service opencache_watcher status < /dev/null > /dev/null 2>&1; then
        UPGRADE_WATCHER_STOPPED=0
        warn "the old watcher is still running — it may reload the outgoing nginx on a KVS change; it is restarted once nginx has restarted or reloaded"
        return 0
    fi
    info "stopped until nginx has restarted or reloaded — KVS changes made meanwhile (nginx config, BIRD/anycast, pf, class addresses, env defaults) land in the new watcher's first cycle"
}

# The new release's watcher, once: started, or restarted when one runs anyway
# (a stop that failed, or one started by hand during the drain), so the old
# code does not stay. Its exit status.
startUpgradeWatcher() {
    if service opencache_watcher status < /dev/null > /dev/null 2>&1; then
        svcResult restart opencache_watcher || return 1
    else
        svcResult start opencache_watcher || return 1
    fi
    UPGRADE_WATCHER_STOPPED=0
}

# An upgrade that ends early (interrupted, or the drain verb failing) starts
# the watcher stopWatcherForUpgrade stopped. The bundle on disk is already the
# new one, so it is the new release's watcher. WATCHER_RESUME_NOTE: what to
# add to the caller's message.
resumeWatcherAfterAbort() {
    WATCHER_RESUME_NOTE=""
    [ "$UPGRADE_WATCHER_STOPPED" -eq 1 ] || return 0
    if startUpgradeWatcher; then
        WATCHER_RESUME_NOTE=" (the config watcher, stopped for the drain, runs again: the new release's)"
    else
        WATCHER_RESUME_NOTE=" and the config watcher, stopped for the drain, did NOT start again: run service opencache_watcher start"
    fi
}

# nginx's "Active connections" from stub_status (this fetch included); nothing
# when it cannot be read.
drainActiveConnections() {
    command -v fetch > /dev/null 2>&1 || return 0
    fetch -qo - -T 2 http://127.0.0.1/nginx_status 2> /dev/null < /dev/null \
        | sed -n 's/^Active connections: *\([0123456789][0123456789]*\).*/\1/p' \
        | head -1 || :
}

# Ctrl-C (or a TERM/HUP) from the watcher stop to the end of the restart step
# (pfoundation/opencache#280): the watcher this run stopped starts again
# first, then the node goes back in rotation, and the run stops with
# 130/143/129. One handler per signal for its status. A signal during a
# command is acted on once that command returns (the drain wait's sleep runs
# in the background, so there at once).
#   * drain phase: no OpenCache service was restarted yet (configureTimezone
#     may have restarted syslogd and cron); the undrain is unconditional once
#     the drain verb ran;
#   * restart phase: some services may run the new release already; the node
#     is undrained only as at the end of a run (undrainAfterUpgrade), and not
#     at all when the signal came during the nginx restart, whose outcome is
#     then unknown (a stop that gave up, or one cut short by the signal).
upgradeInterrupted() {
    trap - INT TERM HUP
    [ -z "$DRAIN_SLEEP_PID" ] || kill "$DRAIN_SLEEP_PID" 2> /dev/null || :
    # First: a memory tier between its umount and its mount gets a tmpfs back
    # before anything can start nginx on the bare directory.
    memoryTierRestoreMount
    # The run ends: a start from now on ends a drain it leaves behind.
    releaseDrainHold
    resumeWatcherAfterAbort
    if [ "$UPGRADE_PHASE" = restart ]; then
        warn "upgrade interrupted while restarting services — some may already run the new release${WATCHER_RESUME_NOTE}; the new bundle is already on disk: re-run --upgrade to finish"
        if [ "$NGINX_RESTARTING" -eq 1 ]; then
            if [ "$UPGRADE_DRAINED" -eq 1 ]; then
                warn "the signal came during the nginx restart — the node is LEFT DRAINED: check service opencache_nginx status, then service opencache_nginx undrain, or service opencache_nginx start while it is down"
            else
                warn "the signal came during the nginx restart — check service opencache_nginx status, and service opencache_nginx start while it is down"
            fi
        else
            undrainAfterUpgrade
        fi
    elif [ "$UPGRADE_DRAIN_BEGUN" -ne 1 ]; then
        warn "upgrade interrupted before the drain — nothing was drained or restarted${WATCHER_RESUME_NOTE}; the new bundle is already on disk: re-run --upgrade to finish"
    elif nginxDrainVerb undrain > /dev/null 2>&1; then
        warn "upgrade interrupted during the drain — node undrained, no service was restarted${WATCHER_RESUME_NOTE}; the new bundle is already on disk: re-run --upgrade to finish"
    else
        warn "upgrade interrupted during the drain — no service was restarted${WATCHER_RESUME_NOTE}, but the undrain FAILED: run service opencache_nginx undrain; the new bundle is already on disk: re-run --upgrade to finish"
    fi
    exit "$1"
}
upgradeOnInt() { upgradeInterrupted 130; }
upgradeOnTerm() { upgradeInterrupted 143; }
upgradeOnHup() { upgradeInterrupted 129; }
upgradeTraps() {
    trap upgradeOnInt INT
    trap upgradeOnTerm TERM
    trap upgradeOnHup HUP
}

# Takes the PoP out of rotation for UPGRADE_DRAIN_SECONDS before the restarts:
# opencache_nginx drain makes health answer 503 draining (load balancers and
# peers steer away) and withdraws anycast, so in-flight clients finish and new
# ones go elsewhere before nginx (on a rebuild) and the rest restart. The
# restart's own stop drain then waits only what is left of DRAIN_SECONDS.
# Never ends early on 0 connections: health checkers and peers need the time.
drainForUpgrade() {
    step "Draining"
    if [ "$UPGRADE_DRAIN_SECONDS" -eq 0 ]; then
        info "drain skipped (--no-drain)"
        return 0
    fi
    if ! service opencache_nginx status < /dev/null > /dev/null 2>&1; then
        info "nginx is not running — nothing to drain"
        return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} service opencache_nginx drain; wait ${UPGRADE_DRAIN_SECONDS}s; restart services; service opencache_nginx undrain"
        return 0
    fi

    # Also when called on its own; stopWatcherForUpgrade set them already.
    UPGRADE_PHASE=drain
    upgradeTraps
    UPGRADE_DRAIN_BEGUN=1
    if ! nginxDrainVerb drain; then
        trap - INT TERM HUP
        resumeWatcherAfterAbort
        nginxDrainVerb undrain > /dev/null 2>&1 || :
        die "could not drain the node (service opencache_nginx drain failed) — nothing was restarted yet${WATCHER_RESUME_NOTE}; the new bundle is already on disk. To upgrade without draining: $(rerunCommand) --no-drain"
    fi
    UPGRADE_DRAINED=1
    holdDrainForUpgrade

    info "draining for ${UPGRADE_DRAIN_SECONDS}s before restarting services (health answers 503 draining, anycast withdrawn) — Ctrl-C undrains and aborts"
    # Elapsed time from the clock, not from the sleeps, in case one returns
    # early. A sleep counts for at most its length (a clock stepped forward;
    # the stub_status read in between is not counted), and a clock stepped
    # backwards counts it as slept in full.
    drainElapsed=0
    while [ "$drainElapsed" -lt "$UPGRADE_DRAIN_SECONDS" ]; do
        drainChunk=$((UPGRADE_DRAIN_SECONDS - drainElapsed))
        [ "$drainChunk" -le 30 ] || drainChunk=30
        drainLast="$(date +%s)"
        # In the background, so a TERM/HUP is acted on at once (wait returns
        # on a trapped signal; a foreground sleep would finish first).
        sleep "$drainChunk" < /dev/null &
        DRAIN_SLEEP_PID=$!
        wait "$DRAIN_SLEEP_PID" || :
        DRAIN_SLEEP_PID=""
        drainNow="$(date +%s)"
        drainStep=$((drainNow - drainLast))
        if [ "$drainStep" -lt 0 ] || [ "$drainStep" -gt "$drainChunk" ]; then
            drainStep="$drainChunk"
        fi
        drainElapsed=$((drainElapsed + drainStep))
        drainLeft=$((UPGRADE_DRAIN_SECONDS - drainElapsed))
        [ "$drainLeft" -ge 0 ] || drainLeft=0
        drainConns="$(drainActiveConnections)"
        if [ -n "$drainConns" ]; then
            info "draining: ${drainLeft}s left, $drainConns active connections"
        else
            info "draining: ${drainLeft}s left"
        fi
    done
    # The handler stays: the restart step follows.
    UPGRADE_DRAIN_ELAPSED="$drainElapsed"
    ok "drained for ${drainElapsed}s"
    unset drainElapsed drainLast drainNow drainChunk drainStep drainLeft drainConns
}

# The drain hold (pfoundation/opencache#370): `<pid> install-freebsd.sh
# --upgrade`, this run's pid, from right after the drain verb to the end of
# the restart step. rc.d/opencache_nginx's start removes the drain marker
# unless a hold names a live process, so an nginx restart (a rebuild, TZ, the
# memory-tier remount) or start inside the drain keeps the node drained:
# /oc-cgi/health answers 503 and anycast stays withdrawn until
# undrainAfterUpgrade, after the BGP wait — not from the moment nginx is back.
# Written through a temp file and a rename, so the rc.d reads a whole line.
# One that cannot be written only warns: the drain then ends at the nginx
# restart, as before. Removed by releaseDrainHold (undrainAfterUpgrade,
# upgradeInterrupted) and by `service opencache_nginx undrain`; one a killed
# run leaves behind names a dead pid, which the next start ignores.
holdDrainForUpgrade() {
    dhTmp=""
    if dhTmp="$(mktemp "$DRAIN_HOLD.XXXXXX" 2> /dev/null)" \
        && printf '%s install-freebsd.sh --upgrade\n' "$$" > "$dhTmp" \
        && mv -f "$dhTmp" "$DRAIN_HOLD"; then
        unset dhTmp
        return 0
    fi
    [ -z "$dhTmp" ] || rm -f "$dhTmp"
    unset dhTmp
    warn "could not write the drain hold $DRAIN_HOLD — an nginx restart inside the drain ends it there, before the undrain"
}

# Only this run's hold: one another process wrote stays.
releaseDrainHold() {
    [ -f "$DRAIN_HOLD" ] || return 0
    rdhPid=""
    { read -r rdhPid _ < "$DRAIN_HOLD"; } 2> /dev/null || :
    [ "$rdhPid" != "$$" ] || rm -f "$DRAIN_HOLD"
    unset rdhPid
}

# After an nginx start or restart inside the drain that failed with nginx
# down (not a stop that gave up on stuck processes, which the callers tell
# apart first): the start kept the drain marker (the drain hold), and a
# stopped nginx WITH the marker is a deliberate stop to the watcher, which
# then never starts it. The marker goes, as it always did on a failed start,
# so the watcher started next starts nginx once its config passes. Always 0.
dropDrainAfterFailedStart() {
    [ "$UPGRADE_DRAINED" -eq 1 ] || return 0
    [ -e "$DRAIN_MARKER" ] || return 0
    if service opencache_nginx status < /dev/null > /dev/null 2>&1; then
        return 0
    fi
    rm -f "$DRAIN_MARKER"
    warn "nginx did not start (see above) — drain marker removed, as after any failed start: the config watcher starts nginx once its config passes"
    return 0
}

# Back in rotation once the restarted services run. svc only warns, so the
# outcome is read from the services' state. A node whose nginx or
# prefix-monitor did not come back stays drained: announcing it would draw
# traffic to a broken PoP.
undrainAfterUpgrade() {
    [ "$UPGRADE_DRAINED" -eq 1 ] || return 0
    # The run ends here: a start from now on ends a drain left in place
    # (`service opencache_nginx start`, as the warnings below advise).
    releaseDrainHold
    # Whatever runs: a master stuck in the kernel still counts as running.
    if [ "$NGINX_RESTART_STUCK" -eq 1 ]; then
        warn "nginx did not restart (see above) — the node is LEFT DRAINED on purpose; once no stuck nginx process is left: service opencache_nginx start"
        return 0
    fi
    if [ "$MEMORY_TIER_LEFT_DOWN" -eq 1 ]; then
        warn "nothing is mounted at the memory tier and nginx was not started (see above) — the node is LEFT DRAINED on purpose; mount it, then: service opencache_nginx start (it undrains the node)"
        return 0
    fi
    if service opencache_nginx status < /dev/null > /dev/null 2>&1 \
        && service opencache_prefix_monitor status < /dev/null > /dev/null 2>&1; then
        # Also after an nginx restart or start: it kept the marker (the
        # drain hold), so the node is drained up to here.
        if nginxDrainVerb undrain; then
            ok "undrained — back in rotation (anycast returns after prefix-monitor's hold-down, ~60 s)"
        else
            warn "the node is still DRAINED — undrain it by hand: service opencache_nginx undrain"
        fi
    elif [ -e "$DRAIN_MARKER" ]; then
        warn "nginx or prefix-monitor is not running after the upgrade — the node is LEFT DRAINED on purpose; fix it, then: service opencache_nginx undrain"
    else
        warn "nginx or prefix-monitor is not running after the upgrade — start it: service opencache_nginx start; service opencache_prefix_monitor start (logs: /var/log/nginx/error.log, /var/log/opencache/prefix-monitor.log)"
    fi
}

# The nginx processes still alive, one `pid state name wchan title` line
# each. Filtered on the name, which comes before wchan: a wait message can
# hold a space (`vm map (`) and shift every field after it.
nginxProcesses() {
    ps -axww -o pid= -o state= -o comm= -o wchan= -o command= 2> /dev/null \
        | awk '$3 == "nginx"' || :
}

# The upgrade's nginx restart, read for its outcome: svc only warns. A restart
# whose stop met a process it could not end (pfoundation/opencache#281) — a
# worker stuck in the kernel, most likely on a cache disk that stopped
# answering, which KILL ends only once its I/O returns — gave up after its
# bounds and started no second nginx next to it. Told by the rc.d's own
# `not starting nginx:` line in the restart's output, and by nginx processes
# still alive (the second signal, e.g. without the output). The stuck process
# may exit between the two: nginx is then down, and the advice is a start.
# Said loudly, with what to do next; NGINX_RESTART_STUCK keeps the node
# drained (undrainAfterUpgrade). A restart that failed otherwise (its start
# failed) gets svc's usual warning, the drain marker its start kept goes
# (dropDrainAfterFailedStart), and the watcher starts nginx once its config
# passes.
restartNginxForUpgrade() {
    NGINX_RESTARTING=1
    if svcResult restart opencache_nginx; then
        NGINX_RESTARTING=0
        return 0
    fi
    rnuGaveUp=0
    case "$SVC_RESULT_OUT" in
        *"ERROR: not starting nginx:"*) rnuGaveUp=1 ;;
    esac
    nginxStuckAfterStop "$rnuGaveUp" || dropDrainAfterFailedStart
    NGINX_RESTARTING=0
    unset rnuGaveUp
    return 1
}

# After an nginx stop or restart that failed: nginx processes still alive, or
# $1=1 (the rc.d said its stop gave up), mean a stop that gave up on processes
# stuck in the kernel (pfoundation/opencache#281). Said loudly with the next
# steps, NGINX_RESTART_STUCK set (the node stays drained); exit 0. Exit 1 when
# neither holds.
nginxStuckAfterStop() {
    nsaLeft="$(nginxProcesses)"
    if [ -n "$nsaLeft" ]; then
        NGINX_RESTART_STUCK=1
        warn "nginx did NOT restart: these nginx processes are still alive after TERM and KILL — stuck in the kernel, most likely waiting on a cache disk that does not answer:"
        printf '%s\n' "$nsaLeft" | sed 's/^/          /' >&2
        warn "the node is LEFT DRAINED on purpose, and no second nginx was started next to them; the watcher starts again but starts no nginx while the node is drained"
        warn "next: check the disks (dmesg | tail, gstat, camcontrol devlist); kill -9 the pids above (a process in disk wait dies only once its I/O returns); once none is left: service opencache_nginx start (it undrains the node); if they never go away: shutdown -r now (never plain reboot)"
    elif [ "$1" -eq 1 ]; then
        NGINX_RESTART_STUCK=1
        warn "nginx did NOT restart: its stop gave up on processes stuck in the kernel (the rc.d output above), and they have exited since — nginx is DOWN"
        warn "the node is LEFT DRAINED on purpose; the watcher starts again but starts no nginx while the node is drained"
        warn "next: check the disks (dmesg | tail, gstat, camcontrol devlist), then: service opencache_nginx start (it undrains the node)"
    else
        unset nsaLeft
        return 1
    fi
    unset nsaLeft
    return 0
}

# The upgrade's nginx restart with the memory-tier remount in the middle
# (pfoundation/opencache#296): stop, remountMemoryTier, start. A stop that
# gave up on stuck processes (#281) remounts and starts nothing — the tmpfs
# stays as it is and the node drained. An umount that fails, or a new size
# that does not mount, keeps the old size and starts nginx on it. With
# nothing mounted at all nginx is not started, and the drain marker stays (or
# is created when nginx was down), so the watcher does not start it either.
# $1=start: nginx was not running — remount and start, no stop. Exit status
# of the start (1 when nothing started).
restartNginxWithRemount() {
    NGINX_RESTARTING=1
    if [ "${1:-}" != start ]; then
        if ! svcResult stop opencache_nginx; then
            rnrGaveUp=0
            case "$SVC_RESULT_OUT" in
                *"Giving up: nginx is NOT stopped"*) rnrGaveUp=1 ;;
            esac
            if nginxStuckAfterStop "$rnrGaveUp"; then
                memoryTierNotApplied "nginx's stop gave up on processes stuck in the kernel" "once they are gone and nginx runs again, run install-freebsd.sh --upgrade again"
                NGINX_RESTARTING=0
                unset rnrGaveUp
                return 1
            fi
            unset rnrGaveUp
        fi
    elif [ -n "$(nginxProcesses)" ]; then
        warn "nginx is not running, but nginx processes are still alive — the memory tier is not remounted (they may hold files on it):"
        nginxProcesses | sed 's/^/          /' >&2
        memoryTierNotApplied "nginx processes are still alive while nginx is not running" "end them, then run install-freebsd.sh --upgrade again"
        rnrRc=0
        svcResult start opencache_nginx || rnrRc=$?
        [ "$rnrRc" -eq 0 ] || dropDrainAfterFailedStart
        NGINX_RESTARTING=0
        return "$rnrRc"
    fi
    rnrRc=0
    remountMemoryTier || rnrRc=$?
    if [ "$rnrRc" -eq 2 ]; then
        [ -e "$DRAIN_MARKER" ] || : > "$DRAIN_MARKER" 2> /dev/null || :
        NGINX_RESTARTING=0
        return 1
    fi
    rnrRc=0
    svcResult start opencache_nginx || rnrRc=$?
    [ "$rnrRc" -eq 0 ] || dropDrainAfterFailedStart
    NGINX_RESTARTING=0
    return "$rnrRc"
}

# The upgrade's memory-tier decision, once the old watcher is gone (it wrote
# the env/.env.nginx read here): memoryTierPlan, and for a size that differs,
# nginxPlan (restart, reload or start, decided by the caller) becomes
#   remount        nginx running: stop, remount, start, inside the drain; a
#                  restart that was due anyway (a rebuild, TZ) is this one,
#                  never a second
#   remount-start  nginx down: remount, then start
# A reload-only upgrade that did not drain (--no-drain) does not restart nginx
# for it: it warns, and the summary says so. --dry-run prints the plan.
memoryTierUpgradePlan() {
    memoryTierPlan
    case "$MT_ACTION" in
        none)
            ok "memory tier $(memoryTierHuman "$MT_MOUNTED"), as configured ($(memoryTierSourceText)) — no remount"
            return 0
            ;;
        unknown)
            warn "no tmpfs is mounted at $MT_MOUNT (or df cannot read it) — its size is not checked"
            return 0
            ;;
        refused)
            memoryTierDescribe
            memoryTierNotApplied "it would grow past host RAM ($MTG_TEXT)" "lower nodeConfig.cache.memoryTierTotalSize, the memory zones' maxSize or the keys_zone sizes, then run install-freebsd.sh --upgrade"
            [ "$DRY_RUN" -eq 0 ] || echo "    ${C_YELLOW}dry-run${C_RESET} memory tier: no remount (refused), nginx not restarted for it"
            return 0
            ;;
    esac
    mtuWhy="memory tier tmpfs $(memoryTierHuman "$MT_MOUNTED") -> $(memoryTierHuman "$MT_WANTED")"
    if [ "$DRY_RUN" -eq 1 ]; then
        memoryTierDescribe "would be remounted"
        if ! service opencache_nginx status > /dev/null 2>&1; then
            echo "    ${C_YELLOW}dry-run${C_RESET} $mtuWhy: umount + mount $MT_MOUNT ($(memoryTierMountOptions "$MT_WANTED")), then service opencache_nginx start (nginx is down)"
        elif [ "$UPGRADE_DRAIN_SECONDS" -gt 0 ] || [ "$NGINX_REBUILT" -eq 1 ]; then
            echo "    ${C_YELLOW}dry-run${C_RESET} $mtuWhy: nginx would be RESTARTED inside the drain — service opencache_nginx stop; umount + mount $MT_MOUNT ($(memoryTierMountOptions "$MT_WANTED")); service opencache_nginx start (the memory tier is emptied)"
        else
            echo "    ${C_YELLOW}dry-run${C_RESET} $mtuWhy: NOT applied — --no-drain and no nginx restart due; run --upgrade without --no-drain"
        fi
        unset mtuWhy
        return 0
    fi
    case "$nginxPlan" in
        restart)
            nginxPlan=remount
            nginxWhy="$nginxWhy; the $mtuWhy is applied between the stop and the start (the memory tier is emptied, it refills from the disk tiers)"
            ;;
        start)
            nginxPlan=remount-start
            nginxWhy="nginx was down — $mtuWhy, then starting it"
            ;;
        *)
            if [ "$UPGRADE_DRAINED" -eq 1 ]; then
                nginxPlan=remount
                nginxWhy="$mtuWhy — full restart: nginx is stopped, the tmpfs remounted and nginx started again inside the drain (the memory tier is emptied, it refills from the disk tiers)"
            else
                warn "$mtuWhy is NOT applied: it needs an nginx restart, and this run did not drain the node (--no-drain) — run install-freebsd.sh --upgrade without --no-drain"
                memoryTierNotApplied "the node was not drained (--no-drain), and the remount needs an nginx restart" "run install-freebsd.sh --upgrade without --no-drain"
                unset mtuWhy
                return 0
            fi
            ;;
    esac
    if [ "$MTG_VERDICT" = warn ]; then
        warn "memory tier: $MTG_TEXT — above 75% of RAM; the size is applied anyway"
    elif [ -n "$MTG_TEXT" ]; then
        info "memory tier: $MTG_TEXT"
    fi
    unset mtuWhy
}

# ── BIRD on upgrade ──────────────────────────────────────────────────────────
# birdRestartPending: does the running BIRD run the installed bird2
# (pfoundation/opencache#330)? pkg upgrades bird2 on every installer run, but
# a running BIRD keeps the binary it started from. Two rules, each judged only
# when both of its inputs could be read:
#   version      the running version (the `BIRD 2.19.1 ready.` greeting of
#                `birdc show status`) is not the binary's on disk
#                (`bird --version`);
#   reinstalled  bird2's pkg install time (`pkg query %t bird2`) is later than
#                the start of the BIRD process (the pid in /var/run/bird.pid,
#                `ps -o etimes=`; 1 s of slack for its rounding): a port
#                revision (2.19.2 -> 2.19.2_1) keeps the version string.
# BIRD_PENDING: version or reinstalled (the first rule that fires), no (both
# judged, neither fires) or unknown (neither fires, one could not be judged).
# BIRD_RUNNING_VERSION, BIRD_INSTALLED_VERSION, BIRD_PKG_VERSION,
# BIRD_STARTED_AT and BIRD_PKG_INSTALLED_AT (epoch seconds): each empty when
# unread. Read-only, every command bounded. Byte-identical in
# packaging/install-freebsd.sh and scripts/health-check.sh (test-guarded).
# Overrides: OC_BIRDC_BIN, OC_BIRD_SOCKET, OC_BIRD_BIN, OC_PKG_BIN, OC_PS_BIN,
# OC_BIRD_PIDFILE.
birdRestartPending() {
    BIRD_PENDING=unknown
    BIRD_RUNNING_VERSION=""; BIRD_INSTALLED_VERSION=""; BIRD_PKG_VERSION=""
    BIRD_STARTED_AT=""; BIRD_PKG_INSTALLED_AT=""
    brpBird="${OC_BIRD_BIN:-/usr/local/sbin/bird}"
    [ -x "$brpBird" ] || brpBird="$(command -v bird 2> /dev/null)" || brpBird=""
    BIRD_RUNNING_VERSION="$(timeout -k 2 5 "${OC_BIRDC_BIN:-birdc}" -s "${OC_BIRD_SOCKET:-/var/run/bird.ctl}" show status < /dev/null 2> /dev/null \
        | sed -n 's/^BIRD \([0123456789][^ ]*\).*/\1/p' | head -n 1 | cut -c1-40)" || BIRD_RUNNING_VERSION=""
    if [ -n "$brpBird" ]; then
        BIRD_INSTALLED_VERSION="$(timeout -k 2 5 "$brpBird" --version < /dev/null 2>&1 \
            | sed -n 's/^BIRD version \([0123456789][^ ]*\).*/\1/p' | head -n 1 | cut -c1-40)" || BIRD_INSTALLED_VERSION=""
    fi
    brpLine="$(timeout -k 2 5 "${OC_PKG_BIN:-pkg}" query '%v %t' bird2 < /dev/null 2> /dev/null | head -n 1)" || brpLine=""
    case "$brpLine" in
        *" "*)
            BIRD_PKG_VERSION="$(printf '%s' "${brpLine% *}" | cut -c1-40)"
            BIRD_PKG_INSTALLED_AT="${brpLine##* }" ;;
    esac
    case "$BIRD_PKG_INSTALLED_AT" in '' | *[!0123456789]*) BIRD_PKG_INSTALLED_AT="" ;; esac
    brpPid="$(head -n 1 "${OC_BIRD_PIDFILE:-/var/run/bird.pid}" 2> /dev/null | tr -cd 0123456789)" || brpPid=""
    if [ -n "$brpPid" ]; then
        brpAge="$(timeout -k 2 5 "${OC_PS_BIN:-ps}" -o etimes= -o comm= -p "$brpPid" < /dev/null 2> /dev/null \
            | awk '$2 == "bird" { print $1; exit }')" || brpAge=""
        case "$brpAge" in
            '' | *[!0123456789]*) ;;
            *) BIRD_STARTED_AT=$(($(date +%s) - brpAge)) ;;
        esac
    fi
    brpUnknown=0
    if [ -n "$BIRD_RUNNING_VERSION" ] && [ -n "$BIRD_INSTALLED_VERSION" ]; then
        if [ "$BIRD_RUNNING_VERSION" != "$BIRD_INSTALLED_VERSION" ]; then
            BIRD_PENDING=version
            return 0
        fi
    else
        brpUnknown=1
    fi
    if [ -n "$BIRD_STARTED_AT" ] && [ -n "$BIRD_PKG_INSTALLED_AT" ]; then
        if [ "$BIRD_PKG_INSTALLED_AT" -gt $((BIRD_STARTED_AT + 1)) ]; then
            BIRD_PENDING=reinstalled
            return 0
        fi
    else
        brpUnknown=1
    fi
    [ "$brpUnknown" -eq 1 ] || BIRD_PENDING=no
    return 0
}

# epochUtc EPOCH — `YYYY-MM-DD HH:MM UTC` (BSD date -r, else GNU date -d @).
epochUtc() {
    date -u -r "$1" '+%Y-%m-%d %H:%M UTC' 2> /dev/null \
        || date -u -d "@$1" '+%Y-%m-%d %H:%M UTC' 2> /dev/null \
        || printf '@%s\n' "$1"
}

# What a stale BIRD runs against what is installed (birdRestartPending):
# `2.19.1 -> 2.19.2`, or `2.19.2, bird2 2.19.2_1 reinstalled 2026-10-13 08:00
# UTC after it started 2026-09-23 10:00 UTC`.
birdPendingWhat() {
    case "$BIRD_PENDING" in
        version) printf '%s -> %s' "$BIRD_RUNNING_VERSION" "$BIRD_INSTALLED_VERSION" ;;
        reinstalled)
            printf '%s, bird2 %s reinstalled %s after it started %s' "$BIRD_RUNNING_VERSION" \
                "${BIRD_PKG_VERSION:-?}" "$(epochUtc "$BIRD_PKG_INSTALLED_AT")" "$(epochUtc "$BIRD_STARTED_AT")" ;;
    esac
}

# Why this run must not restart a stale BIRD; nothing when it may: it drained
# the node, or nginx is not running (nothing is announced). A dry run answers
# for the real run, which drains unless --no-drain.
birdRestartBlocker() {
    if [ "$SKIP_BIRD_RESTART" -eq 1 ]; then
        echo "--skip-bird-restart"
    elif [ "$UPGRADE_DRAINED" -ne 1 ] && service opencache_nginx status < /dev/null > /dev/null 2>&1; then
        if [ "$UPGRADE_DRAIN_SECONDS" -eq 0 ]; then
            echo "nginx is serving and this run did not drain the node (--no-drain)"
        elif [ "$DRY_RUN" -ne 1 ]; then
            echo "nginx is serving and this run did not drain the node"
        fi
    fi
    return 0
}

# BIRD in the upgrade's restart step (pfoundation/opencache#330). Down: started,
# as before (its env files exist by now). Running the installed bird2
# (birdRestartPending: no), or unknown: left running; unknown never restarts.
# Stale: restarted, but only when that costs no traffic — this run drained the
# node (anycast withdrawn, the old watcher stopped), or nginx is not running.
# A BIRD restart drops the BGP session at once and has no drain of its own,
# so with --no-drain while nginx serves, and with --skip-bird-restart, the run
# only warns. The rc.d renders and checks with the new binary (bird -p) before
# it stops anything: a refused restart leaves the old BIRD running on its
# config, and the run warns. The outcome is read back, for the summary
# (BIRD_SUMMARY); BIRD_RESTARTED=1 once a restarted BIRD runs.
restartBirdForUpgrade() {
    if ! service opencache_bird status < /dev/null > /dev/null 2>&1; then
        if [ -f "$INSTALL_DIR/env/.env.bird" ]; then
            info "bird was down — starting it"
            svc start opencache_bird
        else
            warn "bird is down and env/.env.bird does not exist — check the watcher log"
        fi
        return 0
    fi
    birdRestartPending
    case "$BIRD_PENDING" in
        no)
            info "bird left running: $BIRD_RUNNING_VERSION is the installed bird2 (the watcher restarts it on env drift)"
            return 0 ;;
        unknown)
            info "bird left running — could not tell whether it runs the installed bird2 (running ${BIRD_RUNNING_VERSION:-?}, installed ${BIRD_INSTALLED_VERSION:-?}); scripts/health-check.sh reports it"
            return 0 ;;
    esac
    rbuWhat="$(birdPendingWhat)"
    rbuOld="$BIRD_RUNNING_VERSION"
    rbuBlocker="$(birdRestartBlocker)"
    if [ -n "$rbuBlocker" ]; then
        warn "BIRD does not run the installed bird2 ($rbuWhat) — NOT restarted: $rbuBlocker. A BIRD restart drops the BGP session at once and has no drain of its own; restart it in a drained window: service opencache_nginx drain, wait, service opencache_bird restart, service opencache_nginx undrain"
        BIRD_SUMMARY="restart pending ($rbuWhat) — $rbuBlocker; in a drained window: service opencache_bird restart"
        unset rbuWhat rbuOld rbuBlocker
        return 0
    fi
    if [ "$UPGRADE_DRAINED" -eq 1 ]; then
        info "BIRD does not run the installed bird2 ($rbuWhat) — restarting it inside the drain (the BGP session drops and comes back before the undrain)"
    else
        info "BIRD does not run the installed bird2 ($rbuWhat) — restarting it (nginx is not running, so nothing is announced)"
    fi
    rbuOut=""
    svcResult restart opencache_bird || rbuOut="$SVC_RESULT_OUT"
    case "$rbuOut" in
        *"NOT restarting; BIRD keeps running"*)
            warn "the new bird2 does not accept the rendered bird.conf (bird -p, above) — BIRD keeps running $rbuOld on its current config, and its next start (a reboot) falls back to the anycast-free or the last good config. Fix the config (see /var/log/opencache/watcher.log), then restart it in a drained window: service opencache_bird restart"
            BIRD_SUMMARY="restart REFUSED — the new bird2 does not accept bird.conf; still running $rbuOld (see the warnings above)"
            unset rbuWhat rbuOld rbuBlocker rbuOut
            return 0 ;;
    esac
    if ! service opencache_bird status < /dev/null > /dev/null 2>&1; then
        warn "BIRD is not running after its restart — no BGP session, nothing announced: service opencache_bird start, and read its output"
        BIRD_SUMMARY="restart FAILED — BIRD is not running (see the warnings above)"
        unset rbuWhat rbuOld rbuBlocker rbuOut
        return 0
    fi
    BIRD_RESTARTED=1
    birdRestartPending
    case "$BIRD_PENDING" in
        version | reinstalled)
            warn "BIRD was restarted but still does not run the installed bird2 ($(birdPendingWhat)) — check: service opencache_bird status; birdc show status"
            BIRD_SUMMARY="restarted, but still not the installed bird2 ($(birdPendingWhat))" ;;
        *)
            ok "BIRD restarted: $rbuOld -> ${BIRD_RUNNING_VERSION:-?}${BIRD_PKG_VERSION:+ (bird2 $BIRD_PKG_VERSION)}"
            BIRD_SUMMARY="restarted $rbuOld -> ${BIRD_RUNNING_VERSION:-?}${BIRD_PKG_VERSION:+ (bird2 $BIRD_PKG_VERSION)}"
            [ "$UPGRADE_DRAINED" -ne 1 ] || BIRD_SUMMARY="$BIRD_SUMMARY inside the drain" ;;
    esac
    unset rbuWhat rbuOld rbuBlocker rbuOut
}

# --dry-run: what restartBirdForUpgrade would do (read-only), as bird2 is
# installed now: this run's pkg install may still upgrade it.
birdUpgradePlan() {
    if ! service opencache_bird status < /dev/null > /dev/null 2>&1; then
        echo "    ${C_YELLOW}dry-run${C_RESET} bird is down — would start it"
        return 0
    fi
    birdRestartPending
    case "$BIRD_PENDING" in
        no)
            echo "    ${C_YELLOW}dry-run${C_RESET} bird left running: $BIRD_RUNNING_VERSION is the installed bird2" ;;
        unknown)
            echo "    ${C_YELLOW}dry-run${C_RESET} bird left running — could not tell whether it runs the installed bird2 (running ${BIRD_RUNNING_VERSION:-?}, installed ${BIRD_INSTALLED_VERSION:-?})" ;;
        *)
            bupBlocker="$(birdRestartBlocker)"
            if [ -n "$bupBlocker" ]; then
                echo "    ${C_YELLOW}dry-run${C_RESET} BIRD does not run the installed bird2 ($(birdPendingWhat)) — would NOT restart it: $bupBlocker"
            elif service opencache_nginx status < /dev/null > /dev/null 2>&1; then
                echo "    ${C_YELLOW}dry-run${C_RESET} BIRD does not run the installed bird2 ($(birdPendingWhat)) — would restart it inside the drain (service opencache_bird restart), then wait up to ${BIRD_BGP_WAIT_SECONDS}s for bgp1 before the undrain"
            else
                echo "    ${C_YELLOW}dry-run${C_RESET} BIRD does not run the installed bird2 ($(birdPendingWhat)) — would restart it (service opencache_bird restart; nginx is not running, so nothing is announced), then wait up to ${BIRD_BGP_WAIT_SECONDS}s for bgp1"
            fi
            unset bupBlocker ;;
    esac
}

# bgp1 from `birdc show protocols all bgp1`: BGP1_STATE (its `BGP state:`,
# e.g. Established, Active, Connect), BGP1_IMPORTED (the sum of its `Routes: N
# imported` lines) and BGP1_ERROR (`Last error:`), each empty when unread.
readBgp1State() {
    rb1Out="$(timeout -k 2 10 "${OC_BIRDC_BIN:-birdc}" -s "${OC_BIRD_SOCKET:-/var/run/bird.ctl}" show protocols all bgp1 < /dev/null 2> /dev/null)" || rb1Out=""
    BGP1_STATE="$(printf '%s\n' "$rb1Out" | awk '$1 == "BGP" && $2 == "state:" { print $3; exit }')"
    BGP1_IMPORTED="$(printf '%s\n' "$rb1Out" | awk '$1 == "Routes:" && $3 ~ /^imported/ { n += $2; f = 1 } END { if (f) print n }')"
    BGP1_ERROR="$(printf '%s\n' "$rb1Out" | sed -n 's/^ *Last error: *//p' | head -n 1 | cut -c1-120)"
    rb1Out=""
}

# After restartBirdForUpgrade restarted BIRD: at most BIRD_BGP_WAIT_SECONDS
# for bgp1 to be Established with the same imported route count in two reads
# 5 s apart, so the node goes back in rotation with its routes. Right before
# the undrain: the nginx restart and the watcher start ran since the BIRD
# restart, so it normally adds little. On a timeout it warns with bgp1's
# state and last error, and the undrain goes ahead: unicast and DNS-steered
# traffic does not need BGP. Not on a PoP without BGP (BIRD_BGP_ENABLED=0 in
# env/.env.bird: there is no bgp1).
BIRD_BGP_WAIT_SECONDS=120
waitForBgpAfterBirdRestart() {
    [ "$BIRD_RESTARTED" -eq 1 ] || return 0
    case "$(sed -n 's/^BIRD_BGP_ENABLED=//p' "$INSTALL_DIR/env/.env.bird" 2> /dev/null | tail -n 1 | tr -d "'\"")" in
        0)
            info "BGP is disabled on this PoP (nodeConfig.bgp.enabled=false) — no bgp1 to wait for"
            return 0 ;;
    esac
    wbStart="$(date +%s)"
    wbLast=""
    wbTries=0
    info "waiting up to ${BIRD_BGP_WAIT_SECONDS}s for bgp1: Established, with a stable route import"
    while :; do
        readBgp1State
        wbNow="$(date +%s)"
        wbElapsed=$((wbNow - wbStart))
        [ "$wbElapsed" -ge 0 ] || wbElapsed=0
        if [ "$BGP1_STATE" = Established ] && [ -n "$BGP1_IMPORTED" ] && [ "$BGP1_IMPORTED" = "$wbLast" ]; then
            ok "bgp1 Established, $BGP1_IMPORTED routes imported and stable, ${wbElapsed}s after the wait began"
            break
        fi
        wbLast=""
        [ "$BGP1_STATE" != Established ] || wbLast="$BGP1_IMPORTED"
        wbTries=$((wbTries + 1))
        if [ "$wbElapsed" -ge "$BIRD_BGP_WAIT_SECONDS" ] || [ "$wbTries" -gt $((BIRD_BGP_WAIT_SECONDS / 5 + 4)) ]; then
            warn "bgp1 is not Established with a stable route import after ${wbElapsed}s (state ${BGP1_STATE:-unknown}${BGP1_IMPORTED:+, $BGP1_IMPORTED routes imported}${BGP1_ERROR:+, last error: $BGP1_ERROR}) — undraining anyway: unicast traffic does not need BGP. Check: birdc show protocols all bgp1"
            BIRD_SUMMARY="${BIRD_SUMMARY:+$BIRD_SUMMARY; }bgp1 not Established with a stable import ${wbElapsed}s after the restart"
            break
        fi
        sleep 5
    done
    unset wbStart wbLast wbTries wbNow wbElapsed
}

# ── Upgrade ──────────────────────────────────────────────────────────────────
doUpgrade() {
    previous="unknown"
    [ -f "$INSTALL_DIR/VERSION" ] && previous="$(cat "$INSTALL_DIR/VERSION")"

    step "Upgrade"
    info "from : $previous"
    info "to   : $VERSION"

    [ -d "$INSTALL_DIR" ] || die "$INSTALL_DIR does not exist — run without --upgrade for a fresh install"
    [ -f "$ENV_FILE" ] || die "$ENV_FILE not found — this does not look like an OpenCache install"
    # An upgrade writes nothing to .env, so a failure only warns.
    secureEnvFile \
        || warn "could not make $ENV_FILE private (owner $(id -un 2> /dev/null || id -u), mode 0600) — it holds BAAS_TOKEN; fix it by hand"
    warnBaasHostProblem

    ALLOY_INPUTS_HASH_BEFORE="$(alloyInputsHash)"

    # FIRST, before anything else mutates the host: a runtime swap that fails
    # aborts here, leaving the install untouched and — critically — leaving the
    # already-running services alone, since the restart step is far below.
    ensureNodeRuntime

    fetchBundle
    installNginx
    installAlloy
    installNginxExporter
    installBirdwatcher
    installServices
    configureTmpfs
    configureSysctl
    configureLoaderConf
    configureIpmi
    configureOssl
    configureTimezone
    configureNtp
    scanCacheDisks
    configureSsh
    configurePf
    # .env (BAAS_*) is the existing install's; rc.d is fresh from installServices.
    configureGeoip
    configureAccessLogCleanup
    syncHostname

    # Everything above runs while the PoP still serves: none of it touches
    # live traffic (configureTimezone restarts only syslogd and cron, and only
    # when the clock moved; the nginx build only compiles and installs, the
    # tmpfs is mounted only when missing, ipmi(4) is at most loaded to probe
    # for a BMC (and unloaded again without one), ossl(4) is loaded (a new
    # crypto driver gets only NEW kTLS sessions; open ones keep theirs, #463),
    # sshd reloads, pf is reloaded only when it runs (atomic, states kept) and
    # never started here (#263), the GeoIP update HUPs nginx only when ending
    # a fallback). The drain covers exactly
    # the restarts below — and a failed fetch or build above never drains.
    # The old watcher stops first, also when no drain follows (#280).
    stopWatcherForUpgrade
    drainForUpgrade

    step "Restarting services"
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "    ${C_YELLOW}dry-run${C_RESET} start class addresses; restart monitor/exporter/birdwatcher; re-check /var/log and /var/run (the old watcher is gone); nginx restart-or-reload; then start the watcher (stopped before the drain); alloy if its config or launcher changed, the hostname did, or a running alloy got a new binary; undrain once nginx and prefix-monitor run"
        birdUpgradePlan
        memoryTierUpgradePlan
    else
        # An INT/TERM/HUP from here to the undrain starts the watcher again
        # and undrains as at the end of a run (upgradeInterrupted).
        UPGRADE_PHASE=restart
        upgradeTraps

        # Only adds listed class aliases that are missing; never removes one.
        svc start opencache_addresses

        # How nginx takes the new bundle. A reload keeps the master's
        # environment (a TZ other than UTC survives it); only a restart pins
        # TZ=UTC.
        if [ "$NGINX_REBUILT" -eq 1 ]; then
            nginxPlan=restart
            nginxWhy="nginx binary changed — full restart (brief blip)"
        elif service opencache_nginx status > /dev/null 2>&1; then
            if nginxNeedsUtcRestart; then
                nginxPlan=restart
                nginxWhy="nginx is not on UTC ($NGINX_TZ_REASON) — full restart, so it names the access logs by the UTC hour"
            else
                nginxPlan=reload
            fi
        else
            nginxPlan=start
        fi
        # A memory-tier tmpfs at another size than configured needs nginx
        # stopped for its remount (pfoundation/opencache#296): the plan
        # becomes remount (or remount-start). Decided here, after the old
        # watcher stopped, from the env/.env.nginx it left.
        memoryTierUpgradePlan

        # No watcher runs here: stopWatcherForUpgrade stopped the old one
        # before the drain, and the new one starts only once nginx has taken
        # the new bundle, below (pfoundation/opencache#264,
        # pfoundation/opencache#280). A watcher running across an nginx
        # restart — the old one, or the new one, whose first cycle always
        # applies — reloads the OUTGOING master: the new generator's config
        # and the bundle's load_module lines go into the binary still in
        # memory (an nginx or module ABI bump fails that HUP; the staged
        # nginx -t runs the new binary from disk and cannot see it), or the
        # HUP lands as the stop QUITs it and is ignored. The new master starts
        # on the set the old watcher left; the new watcher's first cycle then
        # reloads it with its own.
        #
        # Again, now that the OLD watcher is gone: until it stopped it ran the
        # pre-#203 code, and any regeneration since installNginx's repair (a
        # KVS change, or a failing staged nginx -t retried every cycle) handed
        # /var/log and /var/run back to nginx. The new watcher never does.
        repairRootOwnedDirs
        svc restart opencache_prefix_monitor
        svc restart opencache_nginx_exporter
        svc restart opencache_birdwatcher
        startLocalResolver
        startDynResolver

        # BIRD is NOT restarted while it runs the installed bird2: that would
        # drop the BGP session and withdraw this PoP's routes for nothing (the
        # watcher restarts it when its env actually changes). A BIRD that does
        # not (pkg upgraded bird2 under it) is restarted here, inside the
        # drain (pfoundation/opencache#330); one that is DOWN is started, its
        # env files exist by now.
        restartBirdForUpgrade

        # A hostname changed by syncHostname needs nothing extra for nginx:
        # every branch below (reload included) re-reads it for $hostname.
        case "$nginxPlan" in
            restart)
                info "$nginxWhy"
                restartNginxForUpgrade || :
                ;;
            reload)
                svc reload opencache_nginx
                info "nginx reloaded (binary unchanged)"
                ;;
            remount)
                info "$nginxWhy"
                restartNginxWithRemount || :
                ;;
            remount-start)
                info "$nginxWhy"
                restartNginxWithRemount start || :
                ;;
            *)
                info "nginx was down — starting it"
                svc start opencache_nginx
                # nginx stopped during the drain: this start kept the drain
                # marker too, and one that failed drops it.
                dropDrainAfterFailedStart || :
                ;;
        esac
        unset nginxPlan nginxWhy
        # Once, whatever nginx did — also after a restart that gave up on
        # stuck processes: it starts no nginx while the drain marker is there.
        startUpgradeWatcher || :

        # A new alloy binary runs only once Alloy restarts: the running one
        # keeps the file it started from (pfoundation/opencache#325). One that
        # is stopped or disabled starts on the new binary.
        alloyBump=""
        [ "$ALLOY_REINSTALLED" -ne 1 ] \
            || alloyBump="alloy binary updated from $ALLOY_PREVIOUS_VERSION to $ALLOY_VERSION"
        if [ "$ALLOY_INPUTS_HASH_BEFORE" != "$(alloyInputsHash)" ]; then
            info "config.alloy or the alloy launcher changed${alloyBump:+, $alloyBump} — restarting alloy"
            svc restart opencache_alloy
            [ -z "$alloyBump" ] || ALLOY_SUMMARY="$alloyBump, restarted"
        elif [ "$HOSTNAME_CHANGED" -eq 1 ]; then
            info "hostname changed${alloyBump:+, $alloyBump} — restarting alloy so its instance label picks up the new hostname"
            svc restart opencache_alloy
            [ -z "$alloyBump" ] || ALLOY_SUMMARY="$alloyBump, restarted"
        elif [ -n "$alloyBump" ] && alloyRunning; then
            info "$alloyBump — restarting alloy so the new binary runs"
            svc restart opencache_alloy
            ALLOY_SUMMARY="$alloyBump, restarted"
        elif [ -n "$alloyBump" ]; then
            info "$alloyBump — alloy is not running, not restarted; it starts on the new binary"
            ALLOY_SUMMARY="$alloyBump, not running (it starts on the new binary)"
        else
            info "alloy unchanged (binary, config.alloy, launcher, env-defaults helper) — not restarted (a restart costs a log catch-up window)"
        fi
        unset alloyBump

        # Log shipping targets the ClickHouse warehouse; a pre-migration .env
        # only has the retired GCLOUD_HOSTED_LOGS_* keys, and without the new
        # ones the alloy launcher idles (no logs OR metrics ship). The fleet /
        # per-PoP env defaults count too.
        loadEffectiveEnvValue OC_LOGS_PUSH_URL; pushUrl="$EEV_VALUE"
        loadEffectiveEnvValue OC_LOGS_PUSH_PASSWORD; pushPassword="$EEV_VALUE"
        EEV_VALUE=""
        if [ -z "$pushUrl" ] || [ -z "$pushPassword" ]; then
            warn "OC_LOGS_PUSH_URL / OC_LOGS_PUSH_PASSWORD not set in $ENV_FILE or the fleet/per-PoP env defaults — log/metric shipping is DISABLED"
            warn "set them (ClickHouse warehouse ingest credentials) in $ENV_FILE or the fleet/per-PoP env defaults; the config watcher restarts Alloy within a minute"
            [ -f "$INSTALL_DIR/env/.env.defaults" ] \
                || info "(env/.env.defaults is not written yet — the config watcher writes the fleet/per-PoP defaults on its next cycle)"
        fi
        unset pushUrl pushPassword

        # A restarted BIRD gets its session back before the node returns.
        waitForBgpAfterBirdRestart
        # Last, before verifyInstall: health answers 503 while drained.
        undrainAfterUpgrade
        trap - INT TERM HUP
        UPGRADE_PHASE=""
    fi

    # After the restarts (the running versions are the new ones) and the
    # undrain: it touches no service.
    configureInventory
    verifyInstall
    summary
}

summary() {
    echo
    echo "${C_BOLD}${C_GREEN}OpenCache ${VERSION} (FreeBSD native) — ${MODE} complete${C_RESET}"
    echo
    echo "  install dir : $INSTALL_DIR"
    echo "  config      : $ENV_FILE"
    [ -z "$BUNDLE_CHECK" ] || echo "  Bundle      : $BUNDLE_CHECK"
    [ -z "$NODE_SUMMARY" ] || echo "  Node        : $NODE_SUMMARY"
    [ "$UPGRADE_DRAINED" -ne 1 ] || echo "  Drain       : ${UPGRADE_DRAIN_ELAPSED}s before the restarts"
    [ "$NGINX_RESTART_STUCK" -ne 1 ] || echo "  nginx       : NOT restarted — processes stuck in the kernel (see the warnings above); the node is LEFT DRAINED"
    [ -z "$ALLOY_SUMMARY" ] || echo "  Alloy       : $ALLOY_SUMMARY"
    [ -z "$BIRD_SUMMARY" ] || echo "  BIRD        : $BIRD_SUMMARY"
    [ -z "$MEMORY_TIER_RESULT" ] || echo "  Memory tier : $MEMORY_TIER_RESULT"
    [ "$PF_LEFT_OFF" -ne 1 ] || echo "  Firewall    : pf is NOT running, $PF_ENABLE_NOTE — start it in a maintenance window, a start can drop every established TCP connection: service pf start && service pflog start"
    echo
    echo "  Services    : for s in opencache_nginx opencache_watcher opencache_prefix_monitor opencache_bird; do service \$s status; done"
    echo "  Logs        : /var/log/opencache/*.log  /var/log/nginx/error.log"
    echo "  Trace       : fetch -qo - http://127.0.0.1/oc-cgi/trace"
    echo "  BGP         : birdc show protocols   (service name is opencache_bird — NOT the pkg 'bird' script)"
    echo
    echo "  Upgrade to the newest release:"
    echo "    fetch -qo - $INSTALLER_URL | sh -s -- --upgrade"
    echo
}

main() {
    # Everything this run creates gets a known mode, whatever the operator's
    # umask: under 002 env/ (whose files root launchers read) and the other
    # directories came out group-writable, under 077 /etc/nginx/html, the
    # GeoIP and log directories came out root-only. 022 is also the umask the
    # services this run starts inherit, the one they get at boot. Secrets are
    # created private regardless (.env, certs/, nginx/generated/ — see
    # seedEnv, setEnvKv, ensureNodeLocalDirs); the bundle keeps the archive's
    # modes (tar -xpf, then rename). Set here, not at the top level, so
    # sourcing the script (OPENCACHE_INSTALL_LIB=1) leaves the caller's umask.
    umask 022
    echo "${C_BOLD}OpenCache installer (FreeBSD native)${C_RESET}"
    [ "$DRY_RUN" -eq 0 ] || warn "DRY RUN — no changes will be made"

    preflight
    installPackages
    resolveVersion

    if [ "$MODE" = "upgrade" ]; then
        doUpgrade
        return
    fi

    ensureNodeRuntime
    fetchBundle
    installNginx
    seedEnv
    configureTmpfs
    configureSysctl
    configureLoaderConf
    configureIpmi
    configureOssl
    configureTimezone
    configureNtp
    scanCacheDisks
    configureSsh
    configurePf
    installAlloy
    installNginxExporter
    installBirdwatcher
    installServices
    # After seedEnv (the updater authenticates with BAAS_HOST/BAAS_TOKEN) and
    # installServices (rc.d geoiptoggle, /var/log/opencache); before the first
    # nginx start, whose start_precmd picks geoip.conf or the fallback.
    configureGeoip
    # After installServices (/var/log/opencache, the shipping marker).
    configureAccessLogCleanup
    deployServices
    # After the first start, so the running versions are recorded.
    configureInventory
    verifyInstall
    summary
}

# Sourceable for testing: `OPENCACHE_INSTALL_LIB=1 . install-freebsd.sh` loads
# the helpers without running an install.
#
# `{ main; exit; }`, never a bare `main`: run from the installed copy
# (/opt/opencache/packaging/install-freebsd.sh --upgrade), fetchBundle
# replaces this very file. Up to pfoundation/opencache#232 it was overwritten
# in place, and once main returned the shell read on from its old byte offset
# into the NEW file and ran whatever it found there. It is now renamed into
# place, so this shell keeps reading the old file; the braces stay as the
# second line of defence. The whole compound command is parsed before it
# runs, so the shell exits (with main's status) without reading any further.
[ "${OPENCACHE_INSTALL_LIB:-0}" = "1" ] || { main; exit; }
