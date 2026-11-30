#!/usr/bin/env bash
# Race mode: push runs to S3 and claims to the web app, pull the mirror.
#
#   race.sh <data> push   one pass over out/ (and a pull, if a claim went up)
#   race.sh <data> pull   one pull of qc/v1/ and the ghost traces it names
#   race.sh <data> sync   both
#
# <data> is a race shard's fortress/data.  Nothing here runs on a timer: the
# entrypoint runs push when the QC writes a run's .key, and sync when it
# rewrites race/server at a map start.  A failed upload waits for the next.
#
# The files are race-design.md 9.1; the S3 keys 9.3; the claim 9.5.  The QC
# writes all of a run's files in one frame, after the trace is closed, and
# never writes them again; everything here is driven by the .key.
#
# The server's id is the one the QC wrote to race/server.  Needs TFL_SECRET
# (the hosts' shared secret, sent with every claim) and the AWS_* credentials
# sync_demos uses; RACE_S3_URI and RACE_API_URL only to point elsewhere.
set -o pipefail
shopt -s nullglob

RACE_DATA=${1:?usage: race.sh <shard>/fortress/data push|pull|sync}
SHARD=$(basename "$(dirname "$(dirname "$RACE_DATA")")")
RACE_S3_URI=${RACE_S3_URI:-s3://qwtflive-demos/race}
RACE_API_URL=${RACE_API_URL:-https://logs.qwtf.live}
OUT=$RACE_DATA/race/out
IN=$RACE_DATA/race/in
STATE=$RACE_DATA/race/updater

SETTLE_S=2           # newest file of a run at least this old before it is read
QUIET_S=60           # a run with nothing to post is dropped once this old
ORPHAN_MIN=10        # a trace with no .key: a run open at a map change (7.2)
RETRY_BASE_S=${RACE_RETRY_BASE_S:-15}
RETRY_MAX_S=900
UNNAMED_MIN=60       # a ghost no traces.txt names is kept this long (9.1)
FAILED_DAYS=14
ACK_MIN=60
CLAIM_PATH=/api/race/claims

log() {
  echo "race[$SHARD]: $*"
}

config() {
  RACE_SERVER_ID=$(head -n 1 "$RACE_DATA/race/server" 2>/dev/null)
  if ! [[ $RACE_SERVER_ID =~ ^[a-z0-9-]{1,24}$ ]]; then
    log "no server id in race/server"
    exit 2
  fi
  if [ -z "${TFL_SECRET}" ]; then
    log "TFL_SECRET is needed"
    exit 2
  fi
  # The claim carries the secret: a bare host gets https, as 9.5 says.
  [[ $RACE_API_URL == *://* ]] || RACE_API_URL=https://$RACE_API_URL
  local uri=${RACE_S3_URI#s3://}
  uri=${uri%/}
  BUCKET=${uri%%/*}
  PREFIX=${uri#"$BUCKET"}
  PREFIX=${PREFIX#/}
  BASE_URL="https://${BUCKET}.s3.amazonaws.com${PREFIX:+/$PREFIX}"
  KEY_PREFIX=${PREFIX:+$PREFIX/}
  mkdir -p "$OUT/failed" "$IN/ack" "$STATE/retry" "$STATE/etag" \
    "$STATE/gen" "$STATE/work" "$STATE/unnamed" "$STATE/dropped"
}

# s3api needs a region; the bucket names its own.
region() {
  if [ -z "${REGION}" ]; then
    REGION=${AWS_REGION:-${AWS_DEFAULT_REGION:-}}
  fi
  if [ -z "${REGION}" ]; then
    REGION=$(curl -sSI --max-time 20 "https://${BUCKET}.s3.amazonaws.com/" | tr -d '\r' |
      awk -F': ' 'tolower($1) == "x-amz-bucket-region" { print $2 }')
    REGION=${REGION:-us-east-1}
  fi
  echo "$REGION"
}

# One process at a time touches out/ and in/: a .key and a map start can
# overlap.
locked() {
  (
    flock -w 600 9 || { log "lock busy"; exit 1; }
    "$@"
  ) 9>"$STATE/lock"
}

# The names given that exist: a name with no wildcard survives nullglob.
have() {
  local f
  for f in "$@"; do
    [ -e "$f" ] && printf '%s\n' "$f"
  done
}

mtime() {
  stat -c %Y "$@" 2>/dev/null | sort -n | tail -n 1
}

hex_to_b64() {
  printf '%b' "$(sed 's/../\\x&/g' <<<"$1")" | base64
}

b64_to_hex() {
  base64 -d <<<"$1" 2>/dev/null | od -An -v -tx1 | tr -d ' \n'
}

# A run key is <server>/<map>/<course>.r<rev>/c<class>/<utc>_<stem>_p<id>_<ms>
# (9.3), and only this server's are ours to upload.
valid_run_key() {
  [[ $1 =~ ^[a-z0-9-]+/[a-z0-9_+-]+/[a-z0-9-]+\.r[0-9]+/c[0-9]+/[0-9]{8}T[0-9]{6}Z_[0-9a-f]{8}-[0-9]+_p[A-Za-z0-9_-]+_[0-9]+$ ]] &&
    [[ $1 == "${RACE_SERVER_ID}/"* ]]
}

# ---------------------------------------------------------------- retries

retry_due() {
  local f="$STATE/retry/$1"
  [ -e "$f" ] || return 0
  local n next
  read -r n next <"$f"
  [ "$(date +%s)" -ge "${next:-0}" ]
}

retry_fail() {
  local f="$STATE/retry/$1" n=0 next
  [ -e "$f" ] && read -r n next <"$f"
  n=$((n + 1))
  local delay=$((RETRY_BASE_S << (n - 1)))
  if [ "$n" -gt 16 ] || [ "$delay" -gt "$RETRY_MAX_S" ]; then
    delay=$RETRY_MAX_S
  fi
  echo "$n $(($(date +%s) + delay))" >"$f"
  log "$1: attempt $n failed, retry in ${delay}s"
}

retry_clear() {
  rm -f "$STATE/retry/$1"
}

# ---------------------------------------------------------------- push

# Upload a trace gzipped under its run key; never overwrite.  Sets OBJ_SHA to
# the hex SHA-256 of the stored object.
upload() {
  local stem=$1 run_key=$2 rtl="$OUT/$1.rtl"
  local gz="$STATE/work/$stem.rtl.gz" key="${KEY_PREFIX}runs/v1/$run_key.rtl"
  gzip -n -c "$rtl" >"$gz" || return 1
  OBJ_SHA=$(sha256sum "$gz" | cut -d' ' -f1)

  local ver tfl_id time_us meta
  ver=$(awk 'NR == 1 && $1 == "rtl" { print $2 }' "$rtl")
  tfl_id=$(awk '$1 == "k" && $2 == "tfl_id" { print $3; exit }' "$rtl")
  time_us=$(awk '$1 == "k" && $2 == "time_us" { print $3; exit }' "$rtl")
  meta="{\"run-key\":\"$run_key\",\"rtl-version\":\"${ver:-1}\",\"tfl-id\":\"$tfl_id\""
  [ -n "$time_us" ] && meta="$meta,\"time-us\":\"$time_us\""
  meta="$meta}"

  local out
  out=$(aws s3api put-object --region "$(region)" \
    --bucket "$BUCKET" --key "$key" --body "$gz" \
    --if-none-match '*' \
    --content-type 'text/plain; charset=utf-8' \
    --content-encoding gzip \
    --cache-control 'public, max-age=31536000, immutable' \
    --checksum-algorithm SHA256 --checksum-sha256 "$(hex_to_b64 "$OBJ_SHA")" \
    --metadata "$meta" 2>&1)
  local rc=$?
  rm -f "$gz"
  if [ $rc -eq 0 ]; then
    log "uploaded s3://$BUCKET/$key"
    return 0
  fi
  if [[ $out == *PreconditionFailed* ]]; then
    # Already there: an earlier attempt got as far as the PUT.  The claim
    # carries the stored object's hash, which is ours unless gzip changed.
    local stored
    stored=$(aws s3api head-object --region "$(region)" --bucket "$BUCKET" --key "$key" \
      --checksum-mode ENABLED --query ChecksumSHA256 --output text 2>/dev/null)
    stored=$(b64_to_hex "$stored")
    [ ${#stored} -eq 64 ] && OBJ_SHA=$stored
    log "already uploaded s3://$BUCKET/$key"
    return 0
  fi
  log "upload of $key failed: $out"
  return 1
}

# Post one claim body as QC wrote it.  2xx of any status is final (9.5); the
# reply goes to in/ack/ for the QC.
post() {
  local body=$1 sha=$2 name
  name=$(basename "$body")
  name=${name%.*}
  local resp="$STATE/work/$name.resp"
  local hdr=(-H 'Content-Type: application/json' -H "X-TFL-Server: ${RACE_SERVER_ID}")
  [ -n "$sha" ] && hdr+=(-H "X-TFL-Object-SHA256: $sha")
  # The secret goes on stdin (-H @-), never in argv.
  local code rc
  code=$(curl -s --max-time 30 -o "$resp" -w '%{http_code}' -X POST "${hdr[@]}" -H @- \
    --data-binary @"$body" "${RACE_API_URL%/}$CLAIM_PATH" <<<"X-TFL-Secret: ${TFL_SECRET}")
  rc=$?
  if [ $rc -ne 0 ] || [[ $code != 2?? ]]; then
    log "post $(basename "$body"): curl exit $rc, http ${code:-none}"
    rm -f "$resp"
    return 1
  fi
  log "posted $(basename "$body"): $(awk '$1 == "status" { print $2 }' "$resp")"
  if grep -q '^status rejected' "$resp"; then
    cp "$body" "$OUT/failed/"
  fi
  mv "$resp" "$IN/ack/.$name.txt.tmp" && mv "$IN/ack/.$name.txt.tmp" "$IN/ack/$name.txt"
  POSTED=1
  return 0
}

# A trace claim must point at its run's own trace, a nested one (6.7) at the
# primary's: either way the object this group uploads.
points_at() {
  grep -q "\"s3_key\":\"runs/v1/$2.rtl\"" "$1"
}

# One run: <stem>.{rtl,key,claim,activity,abort} and its nested courses'
# <stem>-<course>.{key,claim,activity}.  The trace goes up when a claim
# needs it: the primary's own, or a nested one's (the reason an aborted run
# keeps its .key and trace).  An activity body is posted without one.
push_group() {
  local stem=$1 p="$OUT/$1"
  local files=("$p".* "$p"-*.*)
  [ ${#files[@]} -gt 0 ] || return 0
  local now newest
  now=$(date +%s)
  newest=$(mtime "${files[@]}")
  [ $((now - newest)) -ge "$SETTLE_S" ] || return 0

  if [ ! -e "$p.key" ]; then
    # An abort with nothing kept; a trace on its own is left to orphans().
    rm -f "$p.abort"
    # A body is written after its run's .key and a nested run's files after
    # the primary's (Race_NestWrite), so any of them here lost that .key.
    # Once quiet, an activity is posted (it needs no trace) and a claim,
    # whose trace has no run key to go up under, is set aside.
    local lost
    mapfile -t lost < <(have "$p".claim "$p".activity "$p"-*.*)
    [ ${#lost[@]} -gt 0 ] || return 0
    [ $((now - newest)) -ge $((ORPHAN_MIN * 60)) ] || return 0
    retry_due "$stem" || return 0
    local b
    for b in "${lost[@]}"; do
      [[ $b == *.claim ]] || continue
      log "$(basename "$b"): its run's .key is gone, set aside"
      [ "$b" != "$p.claim" ] && [ -e "${b%.claim}.key" ] && mv "${b%.claim}.key" "$OUT/failed/"
      mv "$b" "$OUT/failed/"
    done
    for b in "${lost[@]}"; do
      [[ $b == *.activity ]] || continue
      post "$b" "" || { retry_fail "$stem"; return 1; }
      rm -f "$b"
    done
    log "$stem: files without the run's .key cleared"
    rm -f "$p"-*.key
    retry_clear "$stem"
    return 0
  fi
  local claims bodies
  mapfile -t claims < <(have "$p".claim "$p"-*.claim)
  mapfile -t bodies < <(have "$p".claim "$p".activity "$p"-*.claim "$p"-*.activity)
  if [ ${#bodies[@]} -eq 0 ]; then
    # Unranked, or an abort whose nested courses were unranked.
    [ $((now - newest)) -ge "$QUIET_S" ] || return 0
    log "$stem: nothing to post"
    rm -f "$p".rtl "$p".key "$p".abort "$p"-*.key
    retry_clear "$stem"
    return 0
  fi
  retry_due "$stem" || return 0

  local run_key
  run_key=$(head -n 1 "$p.key")
  if ! valid_run_key "$run_key"; then
    log "$stem: refusing run key '$run_key'"
    mv "${files[@]}" "$OUT/failed/"
    return 0
  fi

  OBJ_SHA=
  if [ ${#claims[@]} -gt 0 ]; then
    local c
    for c in "${claims[@]}"; do
      if ! points_at "$c" "$run_key"; then
        log "$(basename "$c"): s3_key is not runs/v1/$run_key.rtl, set aside"
        mv "$c" "$OUT/failed/"
      fi
    done
    mapfile -t claims < <(have "$p".claim "$p"-*.claim)
  fi
  if [ ${#claims[@]} -gt 0 ]; then
    if [ ! -e "$p.rtl" ]; then
      log "$stem: claim without a trace"
      retry_fail "$stem"
      return 1
    fi
    upload "$stem" "$run_key" || { retry_fail "$stem"; return 1; }
  fi

  # Primary first, then nested: each is removed once posted, so a retry
  # sends only what is left.
  local b
  mapfile -t bodies < <(have "$p".claim "$p".activity "$p"-*.claim "$p"-*.activity)
  for b in "${bodies[@]}"; do
    local sha=
    [[ $b == *.claim ]] && sha=$OBJ_SHA
    post "$b" "$sha" || { retry_fail "$stem"; return 1; }
    rm -f "$b"
  done
  rm -f "$p".rtl "$p".key "$p".abort "$p"-*.key
  retry_clear "$stem"
}

primary_stems() {
  find "$OUT" -maxdepth 1 -type f -printf '%f\n' |
    sed -nE 's/^([0-9a-f]{8}-[0-9]+)(-[a-z0-9-]+)?\.(rtl|key|claim|activity|abort)$/\1/p' |
    sort -u
}

orphans() {
  local rtl
  while read -r rtl; do
    [ -e "${rtl%.rtl}.key" ] && continue
    log "orphan $(basename "$rtl")"
    rm -f "$rtl"
  done < <(find "$OUT" -maxdepth 1 -type f -name '*.rtl' -mmin +"$ORPHAN_MIN")
  find "$OUT/failed" -type f -mtime +"$FAILED_DAYS" -delete 2>/dev/null
  find "$IN/ack" -type f -mmin +"$ACK_MIN" -delete 2>/dev/null
  local r
  for r in "$STATE"/retry/*; do
    local s=${r##*/}
    local left=("$OUT/$s".* "$OUT/$s"-*.*)
    [ ${#left[@]} -eq 0 ] && rm -f "$r"
  done
}

push() {
  POSTED=0
  local stem
  for stem in $(primary_stems); do
    push_group "$stem"
  done
  orphans
  # An accepted claim changes the boards: pull at once (9.5 step 4).
  if [ "$POSTED" -eq 1 ]; then
    pull
  fi
}

# ---------------------------------------------------------------- pull

# GET url into tmp, conditional on the ETag (kept in tag) of the copy that is
# already in place at live.  Prints new, same or absent; fails on anything
# else.  The new ETag waits in tag.new until the caller has renamed tmp.
# A transfer curl did not finish (a cut connection, a short body: exit 18)
# is a failure whatever the status line said, so a truncated file is never
# installed or pinned by its ETag.  Callers capture stdout, so the log of a
# failure goes to stderr.
fetch() {
  local url=$1 tmp=$2 tag=$3 live=$4 hdr="$STATE/work/headers"
  local args=(-s --max-time 120 -o "$tmp" -D "$hdr" -w '%{http_code}')
  if [ -n "$tag" ] && [ -e "$live" ] && [ -s "$tag" ]; then
    args+=(-H "If-None-Match: $(cat "$tag")")
  fi
  rm -f "$tmp"
  [ -n "$tag" ] && rm -f "$tag.new"
  local code rc
  code=$(curl "${args[@]}" "$url")
  rc=$?
  if [ $rc -ne 0 ]; then
    rm -f "$tmp"
    log "get ${url#"$BASE_URL/"}: curl exit $rc, http ${code:-none}" >&2
    return 1
  fi
  case $code in
    200)
      [ -n "$tag" ] && tr -d '\r' <"$hdr" | awk 'tolower($1) == "etag:" { print $2 }' >"$tag.new"
      echo new;;
    304)
      rm -f "$tmp"
      echo same;;
    403|404)
      rm -f "$tmp"
      echo absent;;
    *)
      rm -f "$tmp"
      log "get ${url#"$BASE_URL/"}: curl exit 0, http ${code:-none}" >&2
      return 1;;
  esac
}

# Every trace traces.txt names is mirrored: the podium and every player's PB
# (9.2), so anyone racing here has their PB ghost.  Traces never change: one
# that is local is never fetched again.
ghosts() {
  local map=$1 traces=$2 dir="$IN/$1"
  [ -e "$traces" ] || return 0
  local stem id podium key
  while read -r stem id podium key; do
    [[ $stem =~ ^[A-Za-z0-9_-]+$ ]] || continue
    [[ $id =~ ^[A-Za-z0-9_-]+$ ]] || continue
    [[ $key =~ ^runs/v1/[A-Za-z0-9._+/-]+\.rtl$ && $key != *..* ]] || continue
    [ -e "$dir/g_$stem.rtl" ] && continue
    local tmp="$dir/.g_$stem.rtl"
    local got
    got=$(fetch "$BASE_URL/$key" "$tmp.gz.tmp" "" "") || continue
    [ "$got" = new ] || continue
    if gunzip -c "$tmp.gz.tmp" >"$tmp.tmp" 2>/dev/null &&
      [ "$(head -n 1 "$tmp.tmp")" = "rtl 1" ]; then
      mv "$tmp.tmp" "$dir/g_$stem.rtl"
      log "ghost $map/g_$stem.rtl"
    else
      log "ghost $map/$stem: not an rtl 1 trace"
      rm -f "$tmp.tmp"
    fi
    rm -f "$tmp.gz.tmp"
  done < <(awk '$1 == "trace" { print $2, $3, $4, $5 }' "$traces")

  # Ghosts nothing names any more go an hour later, so a QC holding an older
  # index still finds what it names.
  local names
  names=$(awk '$1 == "trace" { print "g_" $2 ".rtl" }' "$traces")
  local g
  for g in "$dir"/g_*.rtl; do
    local base=${g##*/} mark="$STATE/unnamed/$map/${g##*/}"
    if grep -qxF "$base" <<<"$names"; then
      rm -f "$mark"
    elif [ ! -e "$mark" ]; then
      mkdir -p "$STATE/unnamed/$map"
      touch "$mark"
    elif [ -n "$(find "$mark" -mmin +"$UNNAMED_MIN")" ]; then
      log "unnamed ghost $map/$base removed"
      rm -f "$g" "$mark"
    fi
  done
}

LINE_FILES="index.txt pbs.txt courses.txt hints.txt traces.txt gen"

# One map's qc/v1/<map>/ files, each into .name.tmp and renamed into place:
# ghosts first, then the line forms, gen last (9.1).
pull_map() {
  local map=$1 dir="$IN/$1" tags="$STATE/etag/$1"
  mkdir -p "$dir" "$tags"
  local f got changed=()
  for f in $LINE_FILES; do
    got=$(fetch "$BASE_URL/qc/v1/$map/$f" "$dir/.$f.tmp" "$tags/$f" "$dir/$f") || {
      rm -f "$dir"/.*.tmp "$tags"/*.new
      return 1
    }
    [ "$got" = new ] && changed+=("$f")
  done
  if [ -e "$dir/.traces.txt.tmp" ]; then
    ghosts "$map" "$dir/.traces.txt.tmp"
  else
    ghosts "$map" "$dir/traces.txt"
  fi
  for f in "${changed[@]}"; do
    mv "$dir/.$f.tmp" "$dir/$f"
    mv "$tags/$f.new" "$tags/$f"
  done
  [ ${#changed[@]} -gt 0 ] && log "pulled $map: ${changed[*]}"
  return 0
}

# A mirrored map root.txt no longer lists goes an hour later, as an unnamed
# ghost does, so a QC holding its older index still finds what it names.
dropped() {
  local m d map mark
  for m in "$@"; do
    rm -f "$STATE/dropped/$m"
  done
  for d in "$IN"/*/; do
    map=$(basename "$d")
    [ "$map" = ack ] && continue
    [[ $map =~ ^[a-z0-9_+-]{1,32}$ ]] || continue
    printf '%s\n' "$@" | grep -qxF "$map" && continue
    mark="$STATE/dropped/$map"
    if [ ! -e "$mark" ]; then
      touch "$mark"
      log "$map: not in root.txt, mirror goes in ${UNNAMED_MIN} min"
    elif [ -n "$(find "$mark" -mmin +"$UNNAMED_MIN")" ]; then
      log "$map: not in root.txt, mirror removed"
      rm -rf "$IN/$map" "$STATE/etag/$map" "$STATE/gen/$map" "$STATE/unnamed/$map" "$mark"
    fi
  done
}

pull() {
  rm -f "$IN"/*/.*.tmp
  local got
  got=$(fetch "$BASE_URL/qc/v1/root.txt" "$STATE/root.txt.tmp" "$STATE/etag/root.txt" \
    "$STATE/root.txt") || return 1
  [ "$got" = absent ] && log "get qc/v1/root.txt: not published"
  if [ "$got" = new ]; then
    mv "$STATE/root.txt.tmp" "$STATE/root.txt"
    mv "$STATE/etag/root.txt.new" "$STATE/etag/root.txt"
  fi
  local tag map gen listed=()
  if [ -e "$STATE/root.txt" ]; then
    while read -r tag map gen; do
      [ "$tag" = map ] || continue
      [[ $map =~ ^[a-z0-9_+-]{1,32}$ ]] || continue
      listed+=("$map")
      if [ -e "$IN/$map/gen" ] && [ "$(cat "$STATE/gen/$map" 2>/dev/null)" = "$gen" ]; then
        continue
      fi
      pull_map "$map" && echo "$gen" >"$STATE/gen/$map"
    done <"$STATE/root.txt"
  fi
  # Only a root.txt fetched whole (or the one in place, unchanged) that
  # starts with its gen line and lists maps says which maps are gone.
  if [ "$got" != absent ] && [ ${#listed[@]} -gt 0 ] &&
    [[ $(head -n 1 "$STATE/root.txt") =~ ^gen\ [0-9]+$ ]]; then
    dropped "${listed[@]}"
  fi
  # Every map again for a trace whose fetch failed last time.
  local d
  for d in "$IN"/*/; do
    map=$(basename "$d")
    [ "$map" = ack ] && continue
    ghosts "$map" "$d/traces.txt"
  done
}

# ---------------------------------------------------------------- driver

config
case $2 in
  push) locked push;;
  pull) locked pull;;
  sync) locked push; locked pull;;
  *) echo "usage: $0 <shard>/fortress/data push|pull|sync" >&2; exit 2;;
esac
