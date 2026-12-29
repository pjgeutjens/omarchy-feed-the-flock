#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d)
server=''
browser=''
trap '[[ -z $browser ]] || kill "$browser" 2>/dev/null || true; [[ -z $server ]] || kill "$server" 2>/dev/null || true; rm -rf "$tmp"' EXIT
export FEED_THE_FLOCK_STATE_DIR="$tmp/state" FEED_THE_FLOCK_EXPORT_DIR="$tmp/exports"
export FEED_THE_FLOCK_WORKSPACE_PORT=47832
export FEED_THE_FLOCK_DISABLE_WORKER=1 FEED_THE_FLOCK_HERDR="$tmp/herdr"
export FAKE_WEBAPP_LOG="$tmp/webapp.log"
export PATH="$tmp:$PATH"
cat >"$tmp/omarchy-launch-webapp" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$FAKE_WEBAPP_LOG"
EOF
chmod +x "$tmp/omarchy-launch-webapp"
cat >"$tmp/herdr" <<'EOF'
#!/usr/bin/env bash
if [[ ${1:-} == api && ${2:-} == snapshot ]]; then
  printf '%s\n' '{"id":"test","result":{"type":"session_snapshot","tabs":[{"tab_id":"w1:t2","label":"review"}],"agents":[{"agent":"pi","agent_status":"idle","cwd":"/tmp/project","pane_id":"w1:p2","tab_id":"w1:t2","terminal_title_stripped":"project"}]}}'
fi
EOF
chmod +x "$tmp/herdr"
cli="$root/bin/feed-the-flock"

# Test credentials are synthetic; production bootstraps through a private file
# and HttpOnly cookie without putting the session secret in argv.
curl() {
  if [[ -f $FEED_THE_FLOCK_STATE_DIR/workspace-token ]]; then
    command curl -H "Authorization: Bearer $(cat "$FEED_THE_FLOCK_STATE_DIR/workspace-token")" "$@"
  else
    command curl "$@"
  fi
}


# Workspace selection is runtime behavior even though development sync tooling is not.
config_dir="$tmp/config"
mkdir -p "$config_dir/workspace"
printf '%s\n' 'custom workspace' > "$config_dir/workspace/index.html"
FEED_THE_FLOCK_CONFIG_DIR="$config_dir" PYTHONPATH="$root/bin" \
  python3 - "$config_dir/workspace/index.html" <<'PY'
import sys
from pathlib import Path

from feed_the_flock.common import WORKSPACE_HTML

assert WORKSPACE_HTML == Path(sys.argv[1])
PY
FEED_THE_FLOCK_CONFIG_DIR="$tmp/empty-config" PYTHONPATH="$root/bin" \
  python3 - "$root/workspace/index.html" <<'PY'
import sys
from pathlib import Path

from feed_the_flock.common import WORKSPACE_HTML

assert WORKSPACE_HTML == Path(sys.argv[1])
PY

mkdir -p "$FEED_THE_FLOCK_STATE_DIR"
python3 - "$FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db" <<'PY'
import sqlite3
import sys
with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("PRAGMA journal_mode=WAL").fetchone()[0] == "wal"
    db.execute("CREATE TABLE migration_probe(value TEXT)")
    db.execute("INSERT INTO migration_probe(value) VALUES ('preserved')")
PY
"$cli" init
python3 - "$FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db" <<'PY'
import sqlite3
import sys
with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("PRAGMA journal_mode").fetchone()[0] == "delete"
    assert db.execute("SELECT value FROM migration_probe").fetchone()[0] == "preserved"
PY
[[ ! -e $FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db-wal ]]
[[ ! -e $FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db-shm ]]
"$cli" note add 'Viewer feed control test'
"$cli" bucket select ideas
"$cli" target select herdr:w1:p2
"$cli" _workspace-serve >"$tmp/workspace.log" 2>&1 & server=$!
for _ in {1..30}; do
  curl -fsS http://127.0.0.1:47832/js/app.js >/dev/null 2>&1 && break
  sleep 0.1
done

"$cli" bucket workspace inbox >/dev/null
grep -Fq 'workspace-login.html?bucket=inbox' "$FAKE_WEBAPP_LOG"
[[ $(command curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:47832/api/buckets) == 403 ]]
grep -Fxq -- "--user-data-dir=$FEED_THE_FLOCK_STATE_DIR/workspace-browser" "$FAKE_WEBAPP_LOG"
grep -Fxq -- '--disable-extensions' "$FAKE_WEBAPP_LOG"
grep -Fxq -- '--no-first-run' "$FAKE_WEBAPP_LOG"
grep -Fxq -- '--no-default-browser-check' "$FAKE_WEBAPP_LOG"
[[ $(stat -c '%a' "$FEED_THE_FLOCK_STATE_DIR/workspace-browser") == 700 ]]

# Event streams and ordinary API requests must release every SQLite descriptor.
baseline_fds=$(find "/proc/$server/fd" -maxdepth 1 -type l | wc -l)
sse_clients=()
for index in {1..4}; do
  timeout 3 curl -H "Authorization: Bearer $(cat "$FEED_THE_FLOCK_STATE_DIR/workspace-token")" -sN http://127.0.0.1:47832/api/events >"$tmp/events-$index" 2>/dev/null &
  sse_clients+=("$!")
done
sleep 0.5
for index in {1..30}; do
  curl -fsS http://127.0.0.1:47832/api/buckets >/dev/null
  curl -fsS http://127.0.0.1:47832/api/targets >/dev/null
  "$cli" state >/dev/null
  "$cli" note add "Connection lifecycle $index"
done
for client in "${sse_clients[@]}"; do wait "$client" || true; done
grep -Fq 'event: change' "$tmp/events-1"
# The server discovers a closed SSE client on its next 15-second keepalive.
sleep 16
curl -fsS http://127.0.0.1:47832/api/buckets >/dev/null
if find "/proc/$server/fd" -maxdepth 1 -type l -lname '*feed-the-flock.db-* (deleted)' | grep -q .; then
  echo "workspace retained deleted SQLite sidecar descriptors" >&2
  find "/proc/$server/fd" -maxdepth 1 -type l -lname '*feed-the-flock.db-* (deleted)' -printf '%f -> %l\n' >&2
  exit 1
fi
after_fds=$(find "/proc/$server/fd" -maxdepth 1 -type l | wc -l)
[[ ! -e $FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db-wal ]]
[[ ! -e $FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db-shm ]]
(( after_fds <= baseline_fds + 4 )) || {
  echo "workspace descriptor count grew from $baseline_fds to $after_fds" >&2
  exit 1
}

# Exercise simultaneous threaded readers and short-lived CLI writers.
stress_workers=()
for worker in {1..4}; do
  (
    for index in {1..12}; do
      curl -fsS http://127.0.0.1:47832/api/buckets >/dev/null
      curl -fsS http://127.0.0.1:47832/api/targets >/dev/null
      "$cli" note add "Concurrent lifecycle $worker.$index"
      "$cli" state >/dev/null
    done
  ) &
  stress_workers+=("$!")
done
for worker in "${stress_workers[@]}"; do wait "$worker"; done
kill -0 "$server"
python3 - "$FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db" <<'PY'
import sqlite3
import sys
with sqlite3.connect(sys.argv[1]) as db:
    assert db.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
    assert db.execute("PRAGMA journal_mode").fetchone()[0] == "delete"
PY
[[ ! -e $FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db-wal ]]
[[ ! -e $FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db-shm ]]

curl -fsS http://127.0.0.1:47832/api/targets \
  | jq -e '.selectedTargetId == "herdr:w1:p2"
    and ([.targets[].id] | index("clipboard")) == null
    and ([.targets[].kind] | all(. == "herdr"))' >/dev/null
curl -fsS http://127.0.0.1:47832/ | grep -Fq 'id="routing-card"'
curl -fsS http://127.0.0.1:47832/ | grep -Fq 'id="reset-all"'
curl -fsS http://127.0.0.1:47832/ | grep -Fq 'id="viewer-search-input"'
curl -fsS http://127.0.0.1:47832/js/app.js | grep -Fq "request('/api/notes/reset-all'"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq "['j', 'k'].includes(key)"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq "['h', 'l'].includes(key)"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq 'function triggerSelectedAction(key, rawKey)'
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq "if (key === 'a' || key === 'o')"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq "p: 'add-image'"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq "key === 'u' || key === 'd'"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq "key === 's'"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq "key === 't'"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq 'function moveSelectedSection'
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq 'event.stopImmediatePropagation();'
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq "event.key === '/'"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq "event.key === '?'"
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq 'if (!container.hidden)'
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq 'function recoverSearchFocus(event)'
curl -fsS http://127.0.0.1:47832/js/viewer-navigation.js | grep -Fq 'input.setRangeText(event.key'
curl -fsS http://127.0.0.1:47832/js/routing.js | grep -Fq "request('/api/routing'"
curl -fsS http://127.0.0.1:47832/js/routing.js | grep -Fq "event.key === 'Enter' && !apply.disabled"
curl -fsS http://127.0.0.1:47832/js/section-view.js | grep -Fq 'createViewportDragScroller'
curl -fsS http://127.0.0.1:47832/js/drag-autoscroll.js | grep -Fq 'window.scrollBy'

# Corrupted attachment rows must never make workspace deletion unlink files
# outside Feed the Flock's managed attachment directory.
external_file="$tmp/must-survive.txt"
printf 'outside managed attachments' >"$external_file"
"$cli" note add 'Delete route attachment guard'
guard_note_id=$("$cli" state | jq -r '.notes[] | select(.text == "Delete route attachment guard") | .id')
sqlite3 "$FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db" <<SQL
INSERT INTO attachments VALUES (
  'unsafe-note-attachment', '$guard_note_id', 'outside.txt', 'image/png', '$external_file', 0, 1
);
SQL
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data "$(jq -n --arg id "$guard_note_id" '{id: $id}')" \
  http://127.0.0.1:47832/api/note/delete >/dev/null
[[ -f $external_file ]]
[[ $(sqlite3 "$FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db" \
  "SELECT COUNT(*) FROM attachments WHERE id = 'unsafe-note-attachment'") == 0 ]]

"$cli" note add 'Single attachment guard'
guard_note_id=$("$cli" state | jq -r '.notes[] | select(.text == "Single attachment guard") | .id')
sqlite3 "$FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db" <<SQL
INSERT INTO attachments VALUES (
  'unsafe-single-attachment', '$guard_note_id', 'outside.txt', 'image/png', '$external_file', 0, 1
);
SQL
[[ $(curl -sS -o "$tmp/unsafe-attachment.json" -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' --data '{"id":"unsafe-single-attachment"}' \
  http://127.0.0.1:47832/api/attachment/delete) == 400 ]]
grep -Fq 'attachment file path is unsafe' "$tmp/unsafe-attachment.json"
[[ -f $external_file ]]
[[ $(sqlite3 "$FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db" \
  "SELECT COUNT(*) FROM attachments WHERE id = 'unsafe-single-attachment'") == 1 ]]

curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"sectionId":"inbox:unsorted","text":"Viewer move control test"}' \
  http://127.0.0.1:47832/api/note/create >/dev/null
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"bucketId":"inbox","name":"Drag middle"}' \
  http://127.0.0.1:47832/api/section/create >/dev/null
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"bucketId":"inbox","name":"Drag last"}' \
  http://127.0.0.1:47832/api/section/create >/dev/null
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"bucketId":"ideas","name":"Cross bucket queue"}' \
  http://127.0.0.1:47832/api/section/create >/dev/null
cross_bucket_section=$(curl -fsS 'http://127.0.0.1:47832/api/bucket?id=ideas' \
  | jq -r '.sections[] | select(.name == "Cross bucket queue") | .id')
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data "$(jq -n --arg id "$cross_bucket_section" '{id: $id}')" \
  http://127.0.0.1:47832/api/section/queue >/dev/null
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"action":"start","bucketId":"inbox","sectionId":"inbox:unsorted"}' \
  http://127.0.0.1:47832/api/feed | jq -e '.feedEnabled == true' >/dev/null

chromium --headless=new --disable-gpu --no-first-run --no-default-browser-check \
  --remote-debugging-port=0 --user-data-dir="$tmp/chromium" \
  "file://$FEED_THE_FLOCK_STATE_DIR/workspace-login.html?bucket=inbox" >"$tmp/chromium.log" 2>&1 &
browser=$!
for _ in {1..60}; do
  [[ -s $tmp/chromium/DevToolsActivePort ]] && break
  sleep 0.1
done
[[ -s $tmp/chromium/DevToolsActivePort ]] || {
  cat "$tmp/chromium.log" >&2
  exit 1
}
debug_port=$(head -n 1 "$tmp/chromium/DevToolsActivePort")
node "$root/tests/test-viewer-keyboard.mjs" "$debug_port" \
  'http://127.0.0.1:47832/?bucket=inbox'
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"action":"stop"}' http://127.0.0.1:47832/api/feed \
  | jq -e '.feedEnabled == false' >/dev/null
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data "$(jq -n --arg id "$cross_bucket_section" '{id: $id}')" \
  http://127.0.0.1:47832/api/section/dequeue >/dev/null
kill "$browser" 2>/dev/null || true
wait "$browser" 2>/dev/null || true
browser=''

routing=$(curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"targetId":"herdr:w1:p2","deliveryMode":"idle-all-batch","queueOrder":"lifo"}' \
  http://127.0.0.1:47832/api/routing)
jq -e '.targetId == "herdr:w1:p2" and .deliveryMode == "idle-all-batch"
  and .queueOrder == "lifo"' <<<"$routing" >/dev/null
jq -e '.deliveryMode == "idle-all-batch" and .queueOrder == "lifo"' \
  <<<"$("$cli" state)" >/dev/null
[[ $(curl -sS -o "$tmp/invalid-mode.json" -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  --data '{"targetId":"herdr:w1:p2","deliveryMode":"invalid","queueOrder":"fifo"}' \
  http://127.0.0.1:47832/api/routing) == 400 ]]
grep -Fq 'unsupported delivery mode' "$tmp/invalid-mode.json"
[[ $(curl -sS -o "$tmp/invalid-order.json" -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  --data '{"targetId":"herdr:w1:p2","deliveryMode":"idle-active-next","queueOrder":"invalid"}' \
  http://127.0.0.1:47832/api/routing) == 400 ]]
grep -Fq 'unsupported queue order' "$tmp/invalid-order.json"
[[ $(curl -sS -o "$tmp/invalid-target.json" -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  --data '{"targetId":"herdr:missing","deliveryMode":"idle-active-next","queueOrder":"fifo"}' \
  http://127.0.0.1:47832/api/routing) == 400 ]]
grep -Fq 'no longer available' "$tmp/invalid-target.json"
jq -e '.deliveryMode == "idle-all-batch" and .queueOrder == "lifo"' \
  <<<"$("$cli" state)" >/dev/null

[[ $(curl -sS -o /dev/null -w '%{http_code}' -X POST \
  -H 'Origin: https://evil.example' -H 'Content-Type: application/json' \
  --data '{"targetId":"herdr:w1:p2","deliveryMode":"idle-active-next","queueOrder":"fifo"}' \
  http://127.0.0.1:47832/api/routing) == 400 ]]
[[ $(curl -sS -o /dev/null -w '%{http_code}' -H 'Origin: https://evil.example' \
  http://127.0.0.1:47832/api/buckets) == 400 ]]
[[ $(curl -sS -o /dev/null -w '%{http_code}' -H 'Host: evil.example' \
  http://127.0.0.1:47832/api/buckets) == 400 ]]
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"action":"start","bucketId":"inbox","sectionId":"inbox:unsorted"}' \
  http://127.0.0.1:47832/api/feed | jq -e '.feedEnabled == true' >/dev/null
jq -e '.activeBucketId == "ideas" and .feedBucketId == "inbox"
  and .feedSectionId == "inbox:unsorted" and .feedEnabled == true' \
  <<<"$("$cli" state)" >/dev/null
[[ $(curl -sS -o "$tmp/active-routing.json" -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  --data '{"targetId":"herdr:w1:p2","deliveryMode":"idle-active-next","queueOrder":"fifo"}' \
  http://127.0.0.1:47832/api/routing) == 400 ]]
grep -Fq 'stop the feed' "$tmp/active-routing.json"
[[ $(curl -sS -o "$tmp/active-reset.json" -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' --data '{}' \
  http://127.0.0.1:47832/api/notes/reset-all) == 400 ]]
grep -Fq 'stop the feed' "$tmp/active-reset.json"
jq -e '.deliveryMode == "idle-all-batch" and .queueOrder == "lifo" and .feedEnabled == true' \
  <<<"$("$cli" state)" >/dev/null
curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"action":"stop"}' http://127.0.0.1:47832/api/feed \
  | jq -e '.feedEnabled == false' >/dev/null
jq -e '.feedEnabled == false' <<<"$("$cli" state)" >/dev/null

exported=$(curl -fsS 'http://127.0.0.1:47832/api/bucket/export?id=inbox')
grep -Fq '# Inbox' <<<"$exported"
grep -Fq -- '- [ ] Viewer feed control test' <<<"$exported"
saved_export=$(curl -fsS -X POST -H 'Content-Type: application/json' \
  --data '{"id":"inbox"}' http://127.0.0.1:47832/api/bucket/export)
jq -e --arg path "$tmp/exports/Inbox.md" '.path == $path' <<<"$saved_export" >/dev/null
grep -Fq -- '- [ ] Viewer feed control test' "$tmp/exports/Inbox.md"
import_payload=$(jq -n --arg markdown $'# Imported Viewer\n\n## Intake\n\n## Queue\n\n- [ ] Pending import\n- [x] Submitted import\n' \
  '{markdown: $markdown}')
imported=$(curl -fsS -X POST -H 'Content-Type: application/json' \
  --data "$import_payload" http://127.0.0.1:47832/api/bucket/import)
jq -e '.id == "imported-viewer" and .noteCount == 2' <<<"$imported" >/dev/null
imported_document=$(curl -fsS 'http://127.0.0.1:47832/api/bucket?id=imported-viewer')
jq -e '.name == "Imported Viewer" and .noteCount == 2 and .submittedCount == 1
  and .sections[0].name == "Intake" and .sections[0].systemKind == "unsorted"
  and .sections[1].name == "Queue" and .sections[1].systemKind == ""' \
  <<<"$imported_document" >/dev/null
reset_result=$(curl -fsS -X POST -H 'Content-Type: application/json' --data '{}' \
  http://127.0.0.1:47832/api/notes/reset-all)
jq -e '.ok == true and .resetCount >= 1' <<<"$reset_result" >/dev/null
curl -fsS 'http://127.0.0.1:47832/api/bucket?id=imported-viewer' \
  | jq -e '.noteCount == 2 and .submittedCount == 0 and .queuedCount == 2' >/dev/null
sqlite3 "$FEED_THE_FLOCK_STATE_DIR/feed-the-flock.db" \
  "SELECT COUNT(*) FROM feed_queue WHERE delivered_at IS NOT NULL OR delivery_kind IS NOT NULL OR delivery_sequence IS NOT NULL" \
  | grep -Fxq 0
clear_section_id=$(jq -r '.sections[] | select(.name == "Queue") | .id' <<<"$imported_document")
[[ $(curl -sS -o "$tmp/clear-invalid.json" -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  --data "$(jq -n --arg id "$clear_section_id" '{id: $id}')" \
  http://127.0.0.1:47832/api/section/clear) == 400 ]]
grep -Fq 'invalid section note handling' "$tmp/clear-invalid.json"
jq -e '.noteCount == 2' \
  <<<"$(curl -fsS 'http://127.0.0.1:47832/api/bucket?id=imported-viewer')" >/dev/null
moved=$(curl -fsS -X POST -H 'Content-Type: application/json' \
  --data "$(jq -n --arg id "$clear_section_id" '{id: $id, notes: "move"}')" \
  http://127.0.0.1:47832/api/section/clear)
jq -e --arg id "$clear_section_id" \
  '.ok == true and .sectionId == $id and .mode == "move"
   and .movedNotes == 2 and .deletedNotes == 0' <<<"$moved" >/dev/null
moved_document=$(curl -fsS 'http://127.0.0.1:47832/api/bucket?id=imported-viewer')
jq -e --arg id "$clear_section_id" '
  .noteCount == 2
  and ([.sections[] | select(.id == $id) | .notes | length] == [0])
  and ([.sections[] | select(.systemKind == "unsorted") | .notes | length] == [2])
' <<<"$moved_document" >/dev/null
unsorted_id=$(jq -r '.sections[] | select(.systemKind == "unsorted") | .id' <<<"$moved_document")
cleared=$(curl -fsS -X POST -H 'Content-Type: application/json' \
  --data "$(jq -n --arg id "$unsorted_id" '{id: $id, notes: "discard"}')" \
  http://127.0.0.1:47832/api/section/clear)
jq -e --arg id "$unsorted_id" \
  '.ok == true and .sectionId == $id and .mode == "discard"
   and .deletedNotes == 2' <<<"$cleared" >/dev/null
curl -fsS 'http://127.0.0.1:47832/api/bucket?id=imported-viewer' \
  | jq -e --arg id "$clear_section_id" \
    '.noteCount == 0 and ([.sections[] | select(.id == $id) | .notes] == [[]])' >/dev/null
curl -fsS http://127.0.0.1:47832/js/section-view.js | grep -Fq "confirmLabel: 'Move to Unsorted'"
if curl -fsS http://127.0.0.1:47832/js/section-view.js | grep -Fq 'Type “${section.name}” to confirm'; then
  echo 'workspace still uses typed-title section clearing' >&2
  exit 1
fi
curl -fsS http://127.0.0.1:47832/js/section-view.js | grep -Fq "request('/api/section/clear'"
