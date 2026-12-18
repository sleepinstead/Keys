#!/bin/sh
# Builds tests/fixtures/web-vault.sqlite with the Node server from ../web (scratch HOME, port 5199).
# Password: "correct horse battery staple 42". Run from desktop/server.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
web=$(cd "$here/../../../web" && pwd)
scratch=$(mktemp -d)
port=5199
HOME="$scratch" KEYS_PORT=$port node "$web/server/index.ts" --production >/dev/null 2>&1 &
pid=$!
trap 'kill $pid 2>/dev/null; rm -rf "$scratch"' EXIT
for _ in $(seq 50); do curl -s "http://127.0.0.1:$port/api/status" -H 'x-keys-request: 1' >/dev/null && break; sleep 0.2; done
api() { curl -sf -X "$1" "http://127.0.0.1:$port/api$2" -H 'x-keys-request: 1' -H 'content-type: application/json' ${TOKEN:+-H "x-keys-session: $TOKEN"} ${3:+-d "$3"}; }
TOKEN=$(api POST /setup '{"password":"correct horse battery staple 42","type":"password"}' | node -pe 'JSON.parse(require("fs").readFileSync(0)).sessionToken')
cat=$(api GET /categories | node -pe 'JSON.parse(require("fs").readFileSync(0)).find(c=>c.name==="Work").id')
api POST /entries "{\"type\":\"login\",\"title\":\"GitHub\",\"username\":\"octo@example.com\",\"password\":\"hunter2-web\",\"url\":\"github.com\",\"notes\":\"made by node\",\"categoryId\":\"$cat\",\"favorite\":true,\"customFields\":[{\"label\":\"PIN\",\"value\":\"1234\",\"hidden\":true}]}" >/dev/null
id=$(api POST /entries '{"type":"login","title":"Example","username":"me","password":"first","url":"https://example.com"}' | node -pe 'JSON.parse(require("fs").readFileSync(0)).id')
api PUT "/entries/$id" '{"type":"login","title":"Example","username":"me","password":"second","url":"https://example.com"}' >/dev/null
api POST /entries '{"type":"note","title":"Ünïcödé note 🔑","notes":"line one\nline two"}' >/dev/null
gone=$(api POST /entries '{"type":"apiKey","title":"Old key","username":"key-id","password":"sk_test"}' | node -pe 'JSON.parse(require("fs").readFileSync(0)).id')
api DELETE "/entries/$gone" >/dev/null
api PUT /settings '{"autoLockMinutes":15,"appearance":"dark"}' >/dev/null
api PUT "/categories/$cat" '{"color":"blue"}' >/dev/null
api POST /lock >/dev/null
cp "$scratch/Library/Application Support/Keys/Keys.sqlite" "$here/fixtures/web-vault.sqlite"
echo "wrote $here/fixtures/web-vault.sqlite"
