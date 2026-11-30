#!/usr/bin/env bash
# The host's updater, in a container of its own beside the game servers: the
# same /srv volume, so it sees every shard's homedir under /srv/shards.
#
# Idle-class CPU and IO for this and everything it starts: a quota would
# throttle the sync even on an idle box, while an idle-class task never
# preempts a running server, and iowait is the likelier source of a hitch.
chrt --idle -p 0 $$ >/dev/null
ionice -c3 -p $$

SHARDS=/srv/shards
mkdir -p "$SHARDS"

# Nothing here runs on a timer. A shard says when it has something:
#   data/upload_ready         a match or map ended: stats, demos, progs, maps
#   data/race/out/<run>.key   a race run finished: push it
#   data/race/server          a race map started: push what is left, pull the boards
# The watch is recursive, so a shard that starts after this one is still seen;
# a file written into a directory before the watch reaches it is not, which
# is why a new race/ directory counts as a map start too. A run's other files
# land just after its .key, hence the pause before a push; race.sh locks, so
# overlapping passes queue rather than collide.
race() {
  ( sleep 3; ./race.sh "$1" "$2" ) &
}

inotifywait -m -r -q -e close_write -e moved_to -e create --format '%e %w%f' "$SHARDS" |
  while read -r event path; do
    case $event in
      CREATE,ISDIR)
        [[ $path == */fortress/data/race ]] && race "${path%/race}" sync
        continue;;
      CREATE*) continue;;
    esac
    case $path in
      */fortress/data/upload_ready) ./sync.sh -s -p -m -d;;
      */fortress/data/race/out/*/*) ;;
      */fortress/data/race/out/*.key) race "${path%/race/out/*}" push;;
      */fortress/data/race/server) race "${path%/race/server}" sync;;
    esac
  done &

# Once at start, for whatever arrived while nothing was watching.
./sync.sh -a
for dir in "$SHARDS"/*/fortress/data; do
  [ -e "$dir/race/server" ] && ./race.sh "$dir" sync
done

wait
