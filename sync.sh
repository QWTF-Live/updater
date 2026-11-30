#!/usr/bin/env bash
# No errexit: one failed step (an unreachable host, an S3 hiccup) is logged
# and the rest of the pass still runs; the exit status says something failed.
set -o pipefail

# Every shard's writable tree, one directory each. See tf-shard(1) in qwtfsv.
SHARDS=/srv/shards

STATS_URL=https://logs.qwtf.live/api/upload_stats

url_encode() {
    local encoded=""
    local char=""
    for (( i = 0; i < ${#1}; i++ )); do
        char="${1:$i:1}"
        if [[ "$char" =~ [a-zA-Z0-9.~_-] ]]; then
            encoded+="$char"
        else
            printf -v hex '%02X' "'$char"
            encoded+="%$hex"
        fi
    done
    echo "$encoded"
}

sync_stats() {
  echo sync stats

  for subdir in "$SHARDS"/*; do
    if [[ -d "$subdir/fortress/data" ]]; then
      for file in "$subdir"/fortress/data/*.json; do
        [ -e "$file" ] || continue

        echo Posting: $file
        # A failed transfer or a refused secret keeps the file for the next
        # pass; anything else the site answered is done, as before.  The
        # secret goes on stdin (-H @-), never in argv, and only over TLS.
        local code rc
        code=$(curl -s --connect-timeout 20 --max-time 120 -o /dev/null -w '%{http_code}' \
          -X POST -H @- -d @"$file" "$STATS_URL" <<<"X-TFL-Secret: ${TFL_SECRET}")
        rc=$?
        if [ $rc -ne 0 ] || [ "$code" = 000 ]; then
          echo "Upload failed (curl exit $rc, http ${code:-none}): $file"
          failed=1
        elif [ "$code" = 401 ]; then
          echo "Refused (bad TFL_SECRET): $file"
          failed=1
        else
          mv "$file" "$file.done"
        fi
      done
    fi
  done
  find "$SHARDS" -type f -mtime +20 -name '*.done' -delete 2> /dev/null
}

sync_demos() {
  echo sync demos
  # TFL_DOMAIN rather than a region variable of its own: the short name is
  # already on every host in tfl_host.env, and the old one was only ever a
  # copy of it. Same value, so the S3 keys are unchanged.
  if [ -n "${AWS_SECRET_ACCESS_KEY}" ] && [ -n "${AWS_ACCESS_KEY_ID}" ] && [ -n "${TFL_DOMAIN}" ]; then
    if [ -n "${S3_DEMO_URI}" ]; then
      # One sync per shard rather than one over a demos/ tree: the demos now sit
      # under each shard's homedir, and syncing them individually keeps the S3
      # keys at <region>/<shard>/<file> exactly as they were.
      for subdir in "$SHARDS"/*; do
        shard=$(basename "$subdir")
        [ -d "$subdir/fortress/demos" ] || continue
        [ "$shard" = duel ] && continue   # duel demos are not published
        # A demo is never rewritten under its name, so the web player and
        # browsers may keep it forever.
        /usr/local/bin/aws s3 sync \
          --cache-control "public, max-age=31536000, immutable" \
          "$subdir/fortress/demos/" "${S3_DEMO_URI}/${TFL_DOMAIN}/${shard}/" \
          && find "$subdir/fortress/demos/" \( -name "*.mvd" -o -name "*.gz" \) -type f -mtime +6 -delete 2>/dev/null
      done
    fi
  fi
}

sync_progs() {
  echo sync progs
  /usr/local/bin/aws s3 sync \
    --no-sign-request \
    --exact-timestamps \
    --cli-read-timeout 600 \
    --cli-connect-timeout 600 \
    s3://qwtflive-dats \
    /srv/dats/
  local status=$?
  note_csprogs
  return $status
}

# The checksum the engine advertises as *csprogs for a csprogs.dat: MD4 of
# the file, its 16-byte digest folded to 32 bits by XORing the four
# little-endian words (CalcHashInt), printed as 0x%x.
csprogs_checksum() {
  local hex r=0 i w
  hex=$(openssl dgst -provider legacy -provider default -md4 -r "$1" 2>/dev/null) || return 1
  hex=${hex%% *}
  [ ${#hex} -eq 32 ] || return 1
  for i in 0 8 16 24; do
    w=${hex:$i:8}
    r=$(( r ^ 16#${w:6:2}${w:4:2}${w:2:2}${w:0:2} ))
  done
  printf '0x%x\n' "$r"
}

# Tell each shard the checksum of the csprogs it will load at its next map,
# following its csprogs.dat link to whichever dats tier it runs. The admin
# menu's Update Server (ssqc/admin.qc) compares it with the running *csprogs
# to say whether a newer csqc arrived.
note_csprogs() {
  local link data sum
  for link in "$SHARDS"/*/fortress/csprogs.dat; do
    [ -e "$link" ] || continue
    data=${link%/csprogs.dat}/data
    [ -d "$data" ] || continue
    sum=$(csprogs_checksum "$(readlink -f "$link")") || continue
    printf '%s\n' "$sum" > "$data/.csprogs_available" \
      && mv -f "$data/.csprogs_available" "$data/csprogs_available"
  done
}

sync_maps() {
  echo sync maps
  # QWTF-Live/map-repo publishes here, and the web demo player reads the same
  # prefix. Not anonymously listable - the rest of the bucket is the demo
  # archive - so this is signed with the same credentials sync_demos uses.
  if [ -z "${AWS_SECRET_ACCESS_KEY}" ] || [ -z "${AWS_ACCESS_KEY_ID}" ]; then
    echo "sync maps: no AWS credentials, skipping"
    return 0
  fi
  # Not fatal: under set -e a failed map sync would end the run before the
  # demos are synced, and the entrypoint sources this file.
  /usr/local/bin/aws s3 sync \
    --size-only \
    --cli-read-timeout 600 \
    --cli-connect-timeout 600 \
    "${S3_MAP_URI:-s3://qwtflive-demos/maps}/" \
    /srv/assets/maps/ \
    || echo "sync maps: failed, keeping the maps already on disk"
}

sync_dns() {
  echo sync dns
  ./cf-ddns.sh
}

# Run one step; a failure is logged and remembered, never fatal.
step() {
  "$@" || { echo "$* failed"; failed=1; }
}

failed=0
echo Start $(date) [$@]
aws configure set s3.max_concurrent_requests 1
while getopts "psmda" option; do
  case $option in
    s)
      step sync_stats;;
    p)
      step sync_progs;;
    m)
      step sync_maps;;
    d)
      step sync_demos;;
    a)
      step sync_dns;
      step sync_progs;
      step sync_stats;
      step sync_maps;
      step sync_demos;;
  esac
done
echo Finish $(date)
exit $failed
