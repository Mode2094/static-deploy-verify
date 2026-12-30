#!/usr/bin/env bash
#
# deploy-verify.sh — deploy changed static files over SSH with safety gates.
#
# Why this exists
# ---------------
# Hand-copying files to a web host is the classic way to take a site down: a
# half-finished upload, a truncated file, or a change nobody notices until a
# page breaks. This script makes the risky part boring by gating every step:
#
#   1. write a timestamped remote backup (tar.gz) and keep a rollback copy
#   2. upload only the files whose md5 actually differs on the remote
#   3. replace them and compare md5(local) == md5(remote)        -> parity gate
#   4. verify the live result over HTTP (status + <title>/<meta description>)
#   5. if any gate fails, roll the changed files back from the backup
#
# It changes ONLY the files you list, and refuses to run if a protected file
# (CSS/JS/robots/.htaccess by default) appears in the deploy set.
#
# Usage
#   FILES="index.html about/index.html sitemap.xml" \
#   SSH_HOST=user@host WWW_DIR=domains/example.com/public_html SITE=https://example.com/ \
#   ./deploy-verify.sh
#
# Environment
#   FILES        space separated relative paths to deploy              (required)
#   SSH_HOST     user@host                                             (required)
#   WWW_DIR      remote directory that holds the public web root       (required)
#   SITE         public base URL, with trailing slash                  (required)
#   SSH_PORT     ssh port                                (default: 22)
#   SSH_KEY      private key path                        (default: ssh agent/config)
#   CHECK_PATHS  extra paths under SITE expected to return 200 (default: none)
#   PROTECT_RE   extended regex of paths that must never be deployed
#                (default: \.(css|js)$|robots\.txt$|\.htaccess$)
#   WORK         where logs/backups are kept             (default: /tmp/deploy-verify)
#
# Requirements: bash 3.2+, ssh, scp, tar, md5sum on the remote (Linux hosts),
#               curl and python3 locally.
#
# Exit codes: 0 success, 1 a gate failed (rollback ran) or a required variable is
#             missing, 2 the deploy set contained a protected or missing file.
#
set -euo pipefail

: "${FILES:?FILES is required (space separated relative paths)}"
: "${SSH_HOST:?SSH_HOST is required (user@host)}"
: "${WWW_DIR:?WWW_DIR is required (remote public root)}"
: "${SITE:?SITE is required (https://host/ with trailing slash)}"
SSH_PORT="${SSH_PORT:-22}"
PROTECT_RE="${PROTECT_RE:-\.(css|js)$|robots\.txt$|\.htaccess$}"
WORK="${WORK:-/tmp/deploy-verify}"
STAMP="$(date +%Y%m%d-%H%M%S)"
RUN="$WORK/$STAMP"
LOG="$RUN/deploy.log"
mkdir -p "$RUN"

md5_file() {
  if command -v md5sum >/dev/null 2>&1; then md5sum "$1" | cut -d' ' -f1
  else md5 -q "$1"; fi
}

# shellcheck disable=SC2206
read -r -a FILE_ARR <<< "$FILES"

# --- guard: nothing protected may be in the set -----------------------------
for f in "${FILE_ARR[@]}"; do
  if printf '%s' "$f" | grep -Eq "$PROTECT_RE"; then
    echo "PROTECTED FILE IN SET: $f -> abort" >&2; exit 2
  fi
  [ -f "$f" ] || { echo "missing local file: $f -> abort" >&2; exit 2; }
done

SSH_AUTH=()
[ -n "${SSH_KEY:-}" ] && SSH_AUTH=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
# ${arr[@]+...} keeps an empty array safe under `set -u` on bash 3.2.
SSH=(ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 ${SSH_AUTH[@]+"${SSH_AUTH[@]}"} -p "$SSH_PORT" "$SSH_HOST")
SCP=(scp -o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 ${SSH_AUTH[@]+"${SSH_AUTH[@]}"} -P "$SSH_PORT")

log() { printf '%s\n' "$*" | tee -a "$LOG"; }
body() { curl -fsS -m 25 "$1" 2>/dev/null || true; }
code() { curl -sS -m 25 -o /dev/null -w '%{http_code}' "$1" || true; }
td() {
  python3 -c '
import sys,re,html
s=sys.stdin.read()
t=re.search(r"<title>(.*?)</title>",s,re.S)
d=re.search(r"<meta name=\"description\" content=\"(.*?)\"",s,re.S)
print(html.unescape(t.group(1).strip()) if t else "")
print(html.unescape(d.group(1).strip()) if d else "")'
}

log "### deploy-verify  stamp=$STAMP  files=${#FILE_ARR[@]}  site=$SITE"

# --- [1] which files actually differ on the remote? -------------------------
CHANGED=()
for f in "${FILE_ARR[@]}"; do
  r="$("${SSH[@]}" "md5sum '$WWW_DIR/$f' 2>/dev/null | cut -d' ' -f1" || true)"
  [ "$(md5_file "$f")" = "$r" ] || CHANGED+=("$f")
done
if [ "${#CHANGED[@]}" -eq 0 ]; then log "already in sync — nothing to do"; exit 0; fi
log "--- [1] changed (${#CHANGED[@]}) of ${#FILE_ARR[@]}"

# --- [2] remote backup + rollback copy --------------------------------------
ROLLBACK="\$HOME/.deploy_verify_rollback_$STAMP"
log "--- [2] remote backup"
"${SSH[@]}" "set -e; tar czf \$HOME/deploy_verify_$STAMP.tar.gz '$WWW_DIR'; \
  rm -rf $ROLLBACK; mkdir -p $ROLLBACK; \
  tar xzf \$HOME/deploy_verify_$STAMP.tar.gz -C $ROLLBACK; \
  gzip -t \$HOME/deploy_verify_$STAMP.tar.gz && echo backed_up" | tee -a "$LOG"

# --- [3] upload to staging --------------------------------------------------
STAGE="\$HOME/.deploy_stage_$STAMP"
log "--- [3] upload"
"${SSH[@]}" "rm -rf $STAGE; mkdir -p $STAGE"
for f in "${CHANGED[@]}"; do
  d="$(dirname "$f")"; [ "$d" = "." ] || "${SSH[@]}" "mkdir -p $STAGE/$d"
  "${SCP[@]}" "$f" "$SSH_HOST:$STAGE/$f"
done

# --- [4] atomic replace + md5 parity gate -----------------------------------
log "--- [4] replace + parity"
PARITY_OK=1
for f in "${CHANGED[@]}"; do
  d="$(dirname "$f")"; [ "$d" = "." ] || "${SSH[@]}" "mkdir -p '$WWW_DIR/$d'"
  a="$("${SSH[@]}" "cp $STAGE/$f '$WWW_DIR/$f' && md5sum '$WWW_DIR/$f' | cut -d' ' -f1")"
  [ "$(md5_file "$f")" = "$a" ] || PARITY_OK=0
done
[ "$PARITY_OK" = "1" ] && log "MD5_PARITY=OK (${#CHANGED[@]})" || log "MD5_PARITY=FAIL"

# --- [5] live verification --------------------------------------------------
FAIL=0; [ "$PARITY_OK" = "1" ] || FAIL=1
log "--- [5] live checks"
for u in ${CHECK_PATHS:-}; do
  c="$(code "$SITE$u")"; [ "$c" = "200" ] || { log "  !! /$u -> $c"; FAIL=1; }
done
for f in "${CHANGED[@]}"; do
  case "$f" in
    sitemap.xml|*.xml|*.svg|*.mp4|*.vtt|*.jpg|*.jpeg|*.webp|*.png|*.css|*.js) continue ;;
    index.html) u="" ;;
    */index.html) u="${f%/index.html}/" ;;
    *) u="$f" ;;
  esac
  L="$(td < "$f")"; R="$(body "$SITE$u" | td)"
  [ "$(printf '%s' "$L" | sed -n 1p)" = "$(printf '%s' "$R" | sed -n 1p)" ] || { log "  !! title /$u"; FAIL=1; }
  [ "$(printf '%s' "$L" | sed -n 2p)" = "$(printf '%s' "$R" | sed -n 2p)" ] || { log "  !! desc  /$u"; FAIL=1; }
done
[ "$FAIL" = "0" ] && log "live checks OK"

# --- decision ---------------------------------------------------------------
if [ "$FAIL" = "1" ]; then
  log "!! rolling back ${#CHANGED[@]} file(s)"
  for f in "${CHANGED[@]}"; do
    "${SSH[@]}" "cp $ROLLBACK/'$WWW_DIR/$f' '$WWW_DIR/$f' 2>/dev/null || true"
  done
  log "### DEPLOY_ROLLED_BACK stamp=$STAMP"
  exit 1
fi
log "### DEPLOY_DONE stamp=$STAMP files=${#CHANGED[@]}"
