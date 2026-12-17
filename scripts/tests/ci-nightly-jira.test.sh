#!/usr/bin/env bash
# shellcheck disable=SC2015 # «A && ok || ko»: ok never fails
# Proves scripts/ci-nightly-jira.sh without the network: fake Playwright JSON reports (nested describes, three browser
# projects, flaky and skipped tests, an invalid report) and a fake `curl` that answers Jira from files and logs every call.
# Near misses: a summary that only extends an open one (Two vs TwoMore) on another page, two identities equal in their
# first 250 characters, another product's open bug with the same summary (not labelled mynet: never in the search).
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../ci-nightly-jira.sh"
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
fails=0
ok() { echo "ok   $1"; }
ko() { echo "FAIL $1"; fails=$((fails + 1)); }

mkdir -p "$work/r/e2e-results" "$work/r/accessibility-results" "$work/empty" "$work/long"
# test <title> <status per project: chromium firefox webkit>
cat > "$work/r/e2e-results/results.json" <<'JSON'
{"suites":[
 {"title":"agenda.spec.ts","file":"agenda.spec.ts","specs":[
   {"title":"Two","tests":[{"projectName":"chromium","status":"unexpected"},{"projectName":"firefox","status":"expected"},{"projectName":"webkit","status":"unexpected"}]},
   {"title":"Ok","tests":[{"projectName":"chromium","status":"expected"}]},
   {"title":"Flaky","tests":[{"projectName":"chromium","status":"flaky"}]},
   {"title":"Skipped","tests":[{"projectName":"chromium","status":"skipped"}]}],
  "suites":[{"title":"Saved sessions","file":"agenda.spec.ts","specs":[
   {"title":"TwoMore","tests":[{"projectName":"firefox","status":"unexpected"}]}]}]}
]}
JSON
cat > "$work/r/accessibility-results/results.json" <<'JSON'
{"suites":[{"title":"accessibility/identity.spec.ts","file":"accessibility/identity.spec.ts","specs":[
  {"title":"sign-in has no violations","tests":[{"projectName":"chromium","status":"unexpected"}]}]}]}
JSON
echo 'not json' > "$work/r/accessibility-results/broken.json"

out="$(bash "$script" "$work/r" https://example.test/run/1 abc123 $'test-e2e\nverify-push' --dry-run 2>"$work/err")"
sums="$(jq -r .summary <<<"$out")"
[ "$sums" = "$(printf '%s\n' 'E2E nocturno: accessibility/identity.spec.ts › sign-in has no violations' \
  'E2E nocturno: agenda.spec.ts › Saved sessions › TwoMore' 'E2E nocturno: agenda.spec.ts › Two')" ] &&
  ok 'one bug per failing test (nested describes in the identity); flaky, skipped and passing tests are not filed' || ko "summaries: $sums"
grep -q 'agenda.spec.ts › Two — chromium, webkit' <<<"$out" && ok 'one identity across browsers, the failing projects listed' || ko "projects: $out"
grep -q 'https://example.test/run/1' <<<"$out" && grep -q 'test-e2e' <<<"$out" && ok 'description carries the run and the red jobs' || ko 'description'
jq -e '.labels == ["e2e-nightly", "mynet"]' <<<"$(head -1 <<<"$out")" >/dev/null && ok 'labels e2e-nightly and mynet' || ko 'labels'
grep -q 'broken.json is not a Playwright JSON report' "$work/err" && ok 'an invalid report is ignored with a warning' || ko "invalid: $(cat "$work/err")"

out="$(bash "$script" "$work/empty" https://example.test/run/2 abc 'test-integration' --dry-run)"
[ "$(jq -r .summary <<<"$out")" = 'E2E nocturno: el run de develop falló sin pruebas E2E fallidas' ] && ok 'no failing test: one fallback bug' || ko "fallback: $out"
out="$(bash "$script" "$work/missing" u s '' --dry-run)"
[ "$(jq -r .summary <<<"$out")" = 'E2E nocturno: el run de develop falló sin pruebas E2E fallidas' ] && ok 'missing results dir: the fallback bug' || ko "missing: $out"

out="$(bash "$script" --missing 'Último nocturno terminado: nunca.' https://example.test/run/9 abc --dry-run)"
[ "$(wc -l <<<"$out")" = 1 ] && [ "$(jq -r .summary <<<"$out")" = 'E2E nocturno: no corrió en las últimas horas' ] &&
  grep -q 'Último nocturno terminado: nunca.' <<<"$out" && grep -q 'nightly=true' <<<"$out" && ! grep -q 'Jobs rojos' <<<"$out" &&
  ok '--missing (watchdog): one bug with the detail and the command to run it by hand' || ko "missing: $out"
out="$(bash "$script" --missing only-detail 2>&1)" && rc=0 || rc=$?
[ "$rc" = 2 ] && ok '--missing without run url and sha: usage (exit 2)' || ko "missing usage: rc=$rc"

out="$(NIGHTLY_JIRA_MAX=2 bash "$script" "$work/r" u s '' --dry-run 2>/dev/null)"
[ "$(wc -l <<<"$out")" = 1 ] && jq -r .summary <<<"$out" | grep -q '^E2E nocturno: 3 pruebas fallan' && ok 'over the cap: one aggregated bug' || ko "cap: $out"

long="$(printf 'x%.0s' $(seq 1 300))"
printf '{"suites":[{"title":"a.spec.ts","specs":[{"title":"%sA","tests":[{"projectName":"chromium","status":"unexpected"}]},{"title":"%sB","tests":[{"projectName":"chromium","status":"unexpected"}]}]}]}' "$long" "$long" > "$work/long/results.json"
out="$(bash "$script" "$work/long" u s '' --dry-run)"
[ "$(wc -l <<<"$out")" = 1 ] && [ "$(jq -r '.summary | length' <<<"$out")" = 250 ] && [ "$(grep -o "${long}[AB]" <<<"$out" | sort -u | wc -l)" = 2 ] &&
  ok 'identities equal in their first 250 characters: one bug (summary cut at 250) listing both' || ko "long: $out"

out="$(env -u JIRA_BASE_URL -u JIRA_EMAIL -u JIRA_API_TOKEN bash "$script" "$work/r" u s 2>&1)" && rc=0 || rc=$?
[ "$rc" = 0 ] && grep -q '::warning title=Jira::' <<<"$out" && ok 'without credentials: a warning, exit 0' || ko "no creds: rc=$rc $out"
out="$(bash "$script" "$work/r" u 2>&1)" && rc=0 || rc=$?
[ "$rc" = 2 ] && ok 'missing arguments: exit 2' || ko "args: rc=$rc"

# --- fake curl: page 1 holds the prefix near miss «… › Tw», page 2 the exact match ---
mkdir -p "$work/bin"
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
out="" method="" url="" data=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift 2 ;; -X) method="$2"; shift 2 ;; -K|-H|-w) shift 2 ;; --data-binary) data="${2#@}"; shift 2 ;;
    -*) shift ;; *) url="$1"; shift ;; esac
done
echo "$method $url" >> "$STUB_DIR/calls"
[ -z "$data" ] || cp "$data" "$STUB_DIR/body-$(wc -l < "$STUB_DIR/calls")"
if [ -f "$STUB_DIR/search.json" ] && [[ "$url" == *search/jql* ]]; then cp "$STUB_DIR/search.json" "$out"; printf 200; exit 0; fi
case "$method $url" in
  GET*search/jql*nextPageToken=p2*)
    echo '{"issues":[{"key":"RS-9","fields":{"summary":"E2E nocturno: agenda.spec.ts › Two"}}],"isLast":true}' > "$out"; printf 200 ;;
  GET*search/jql*)
    echo '{"issues":[{"key":"RS-8","fields":{"summary":"E2E nocturno: agenda.spec.ts › Tw"}}],"isLast":false,"nextPageToken":"p2"}' > "$out"; printf 200 ;;
  POST*/issue/RS-[0-9]*/comment) echo '{}' > "$out"; printf 201 ;;
  POST*/rest/api/3/issue) n=$(( $(cat "$STUB_DIR/created" 2>/dev/null || echo 76) + 1 )); echo "$n" > "$STUB_DIR/created"
    echo "{\"key\":\"RS-$n\"}" > "$out"; printf 201 ;;
  *) echo '{}' > "$out"; printf 500 ;;
esac
STUB
chmod +x "$work/bin/curl"
export STUB_DIR="$work"; : > "$work/calls"
rm -f "$work/r/accessibility-results/broken.json"
out="$(PATH="$work/bin:$PATH" JIRA_BASE_URL=https://jira.example.test JIRA_EMAIL=e@x.test JIRA_API_TOKEN=secret-token \
  bash "$script" "$work/r" https://example.test/run/1 abc123 'test-e2e' 2>&1)" && rc=0 || rc=$?
[ "$rc" = 0 ] || ko "live: rc=$rc $out"
grep -q '^comentado RS-9 E2E nocturno: agenda.spec.ts › Two$' <<<"$out" && ok 'an open bug with the exact summary, on page 2, gets a comment (the prefix near miss RS-8 is ignored)' || ko "comment: $out"
grep -q '^creado RS-77 E2E nocturno: accessibility/identity.spec.ts › sign-in has no violations$' <<<"$out" &&
  grep -q '^creado RS-78 E2E nocturno: agenda.spec.ts › Saved sessions › TwoMore$' <<<"$out" && ok 'new failing tests create bugs' || ko "create: $out"
grep -q 'statusCategory%20%21%3D%20Done' "$work/calls" && grep -q 'labels%20%3D%20%22e2e-nightly%22' "$work/calls" &&
  grep -q 'labels%20%3D%20%22mynet%22' "$work/calls" && ! grep -q 'summary%20~' "$work/calls" && [ "$(grep -c 'search/jql' "$work/calls")" = 2 ] &&
  ok 'search: open RS bugs labelled e2e-nightly and mynet, every page once, no fuzzy text search' || ko "jql: $(cat "$work/calls")"
body="$(grep -l '"fields"' "$work"/body-* | head -1)"
jq -e '.fields.customfield_10044.value == "MyNet" and .fields.issuetype.id == "10010" and .fields.project.key == "RS"
  and (.fields | has("priority") | not) and .fields.customfield_10045 == "develop+abc123"
  and (.fields.labels | index("e2e-nightly")) and (.fields.labels | index("mynet"))' "$body" >/dev/null &&
  ok 'bug fields: RS, Bug 10010, Product MyNet, Product Version develop+<sha7> (required), no priority (not on the screen), labels' ||
  ko "fields: $(cat "$body")"
! grep -rq 'secret-token' "$work/calls" "$work"/body-* <<<"$out" && ! grep -q 'secret-token' <<<"$out" && ok 'the token is never printed nor sent in a body' || ko 'token leaked'

# --- a backslash in a title: the dedupe compares the raw summary (no awk -v / @tsv escape processing) ---
mkdir -p "$work/bs"
printf '%s' '{"suites":[{"title":"b.spec.ts","specs":[{"title":"path C:\\tmp\\new","tests":[{"projectName":"chromium","status":"unexpected"}]}]}]}' > "$work/bs/results.json"
printf '%s' '{"issues":[{"key":"RS-4","fields":{"summary":"E2E nocturno: b.spec.ts › path C:\\\\tmp\\\\ne"}},{"key":"RS-5","fields":{"summary":"E2E nocturno: b.spec.ts › path C:\\tmp\\new"}}],"isLast":true}' > "$work/search.json"
: > "$work/calls"; rm -f "$work/created"
out="$(PATH="$work/bin:$PATH" JIRA_BASE_URL=https://jira.example.test JIRA_EMAIL=e@x.test JIRA_API_TOKEN=t \
  bash "$script" "$work/bs" u abc 'test-e2e' 2>&1)" && rc=0 || rc=$?
[ "$rc" = 0 ] && grep -qF 'comentado RS-5 E2E nocturno: b.spec.ts › path C:\tmp\new' <<<"$out" && ! grep -q '^creado' <<<"$out" &&
  ok 'a summary with backslashes matches its open bug exactly (the near miss RS-4 does not)' || ko "backslash: $out"
rm -f "$work/search.json"

# --- a space at character 250: the cut is right-trimmed, as Jira stores it ---
mkdir -p "$work/sp"
prefix='E2E nocturno: c.spec.ts › '
pad="$(printf 'y%.0s' $(seq 1 $((249 - ${#prefix}))))"
printf '{"suites":[{"title":"c.spec.ts","specs":[{"title":"%s tail that is cut","tests":[{"projectName":"chromium","status":"unexpected"}]}]}]}' "$pad" > "$work/sp/results.json"
out="$(bash "$script" "$work/sp" u s '' --dry-run)"
sum="$(jq -r .summary <<<"$out")"
[ "$sum" = "${prefix}${pad}" ] && [ "${#sum}" = 249 ] && ok 'a cut ending in a space is trimmed (249 characters, no trailing space)' ||
  ko "trim: «$sum» (${#sum})"

[ "$fails" = 0 ] || { echo "ci-nightly-jira.test: $fails failed"; exit 1; }
echo "ci-nightly-jira.test: all passed"
