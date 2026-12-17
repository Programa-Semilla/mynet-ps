#!/usr/bin/env bash
# Files a red nightly run of develop as Jira bugs (job `verify-push` of .github/workflows/verify.yml, only on `schedule`
# and only when the verdict is red; constitution 8.0.0). One Bug per failing test, deduplicated: an open bug for the same
# test gets a comment («sigue fallando») instead of a second bug, so a test that stays red does not file one a night.
# Ported from bds-ps scripts/ci-nightly-jira.sh, reading Playwright's JSON report instead of TRX.
#
#   scripts/ci-nightly-jira.sh <results dir> <run url> <sha> [<failed jobs>] [--dry-run]
#   scripts/ci-nightly-jira.sh --missing <detail> <run url> <sha> [--dry-run]
#
#   --missing      the watchdog (scripts/ci-nightly-watchdog.sh, .github/workflows/nightly-watchdog.yml on a develop
#                  push): no nightly finished in the allowed window. One Bug «E2E nocturno: no corrió en las últimas
#                  horas», deduplicated like the others (a nightly that stays missing gets a comment per develop push,
#                  not a new bug); <detail> says when the last one finished and <run url> is the run that noticed.
#
#   <results dir>  the run's `*-results` artifacts (test-e2e and test-accessibility upload e2e-results/results.json, the
#                  json reporter of playwright.config.ts). Every *.json under it is read. A test is failing when its
#                  status is «unexpected» in any browser project; «flaky» (passed on the retry CI allows) is not filed.
#                  One identity per test across projects: «<file> › <describe…> › <title>»; the projects go in the
#                  description. A report that is not valid JSON is ignored with a ::warning::.
#   <failed jobs>  names of the red jobs, one per line, for the description and the fallback below.
#   No failing test (a red non-E2E job, a job that broke before its tests, a missing report) → one Bug «E2E nocturno: el
#   run de develop falló sin pruebas E2E fallidas», deduplicated the same way. More than NIGHTLY_JIRA_MAX (default 10)
#   failing tests is a broken environment, not ten bugs: one Bug «E2E nocturno: N pruebas fallan» listing them.
#
# Bug (conventions of scripts/qa-jira-bug.sh): project RS, type Bug (10010), Product «MyNet» (customfield_10044),
# Product Version «develop+<short sha>» (customfield_10045, text, REQUIRED on RS bugs: without it Jira answers HTTP 400;
# bds-ps #1165), no priority (not on RS's Bug create screen; createmeta read 2026-12-16), labels `e2e-nightly` and `mynet`; summary «E2E nocturno: <identity>» cut at 250 characters and right-trimmed (Jira's cap is
# 255; two identities equal in their first 250 characters become one bug listing both). Dedupe: every open
# (statusCategory != Done) RS bug labelled e2e-nightly AND mynet (RS is shared with other products, which use
# e2e-nightly too), all pages, then the exact summary here (never Jira's ~, which is tokenized and fuzzy).
# Credentials: JIRA_BASE_URL, JIRA_EMAIL (repository variables), JIRA_API_TOKEN (secret). Without them it prints a
# ::warning:: and exits 0: the run stays red, nothing is filed. --dry-run prints the planned issues (JSON lines) and
# never uses the network or credentials. Exit: 0 done (or no credentials), 1 a Jira error, 2 arguments.
set -euo pipefail

PROJECT_KEY="RS"
BUG_TYPE_ID="10010"
PRODUCT_FIELD="customfield_10044"
PRODUCT_VALUE="MyNet"
VERSION_FIELD="customfield_10045"
LABEL="e2e-nightly"
REPO_LABEL="mynet"

dry=false missing=false args=()
for a in "$@"; do
  case "$a" in --dry-run) dry=true ;; --missing) missing=true ;; *) args+=("$a") ;; esac
done
if $missing; then
  [ "${#args[@]}" -ge 3 ] || { echo "usage: ci-nightly-jira.sh --missing <detail> <run url> <sha> [--dry-run]" >&2; exit 2; }
  # No reports to read: an empty results dir, and the detail stands where the failed jobs go.
  args=("$(mktemp -d)" "${args[1]}" "${args[2]}" "${args[0]}")
fi
[ "${#args[@]}" -ge 3 ] || { echo "usage: ci-nightly-jira.sh <results dir> <run url> <sha> [<failed jobs>] [--dry-run]" >&2; exit 2; }
dir="${args[0]}" run_url="${args[1]}" sha="${args[2]}" failed_jobs="${args[3]:-}"
max="${NIGHTLY_JIRA_MAX:-10}"

# «<identity>\t<projects, comma-separated>» per failing test, sorted and unique, from every report.
failing_tests() {
  local f
  [ -d "$dir" ] || return 0
  while IFS= read -r -d '' f; do
    # shellcheck disable=SC2016 # jq program
    jq -r '
      def specs($p): (.specs[]? | {id: (($p + [.title]) | join(" › ")), tests: .tests}),
                     (.suites[]? as $c | $c | specs($p + [$c.title]));
      [.suites[]? as $top | $top | specs([$top.title])]
      | map({id, projects: [.tests[]? | select(.status == "unexpected") | .projectName]}) | map(select(.projects | length > 0))
      | .[] | "\(.id)\t\(.projects | unique | join(", "))"' "$f" 2>/dev/null ||
      echo "::warning title=Nightly::${f} is not a Playwright JSON report: ignored" >&2
  done < <(find "$dir" -type f -name '*.json' -print0)
}
mapfile -t failing < <(failing_tests | sort -u | awk -F'\t' '{ if ($1 in p) p[$1] = p[$1] ", " $2; else { p[$1] = $2; o[++n] = $1 } }
  END { for (i = 1; i <= n; i++) print o[i] "\t" p[o[i]] }')

plan=() # «summary<TAB>tests, \n-escaped»
if $missing; then
  plan+=("E2E nocturno: no corrió en las últimas horas"$'\t'"")
elif [ "${#failing[@]}" -eq 0 ]; then
  plan+=("E2E nocturno: el run de develop falló sin pruebas E2E fallidas"$'\t'"")
elif [ "${#failing[@]}" -gt "$max" ]; then
  plan+=("E2E nocturno: ${#failing[@]} pruebas fallan (entorno o fallo masivo)"$'\t'"$(printf '%s\\n' "${failing[@]/$'\t'/ — }")")
else
  declare -A by_summary=() order=()
  n=0
  for t in "${failing[@]}"; do
    s="E2E nocturno: ${t%%$'\t'*}"; s="${s:0:250}"
    s="${s%"${s##*[![:space:]]}"}" # Jira trims a summary: a cut that ends in a space must not differ from the stored one
    line="${t%%$'\t'*} — ${t#*$'\t'}"
    if [ -n "${by_summary[$s]+x}" ]; then by_summary[$s]+="\\n$line"; else by_summary[$s]="$line"; order[$n]="$s"; n=$((n + 1)); fi
  done
  for ((i = 0; i < n; i++)); do s="${order[$i]}"; plan+=("$s"$'\t'"${by_summary[$s]}"); done
fi

description() { # <tests \n-escaped> -> ADF JSON
  jq -nc --arg run "$run_url" --arg sha "$sha" --arg jobs "$failed_jobs" --arg tests "$1" --argjson missing "$missing" '
    def para($t): {type: "paragraph", content: [{type: "text", text: $t}]};
    def items($xs): {type: "bulletList", content: [$xs[] | {type: "listItem", content: [para(.)]}]};
    ($tests | gsub("\\\\n"; "\n") | split("\n") | map(select(length > 0))) as $ts
    | ($jobs | split("\n") | map(select(length > 0))) as $js
    | {type: "doc", version: 1, content: ([
        (if $missing then para("Ningún nocturno de develop terminó en la ventana permitida (scripts/ci-nightly-watchdog.sh): el schedule de GitHub y su respaldo no produjeron un run. Correrlo a mano: gh workflow run verify.yml --ref develop -f motivo=nightly -f e2e=true -f nightly=true")
         else para("La corrida nocturna de develop está roja (job verify-push de .github/workflows/verify.yml).") end),
        {type: "paragraph", content: [{type: "text", text: "Run: "}, {type: "text", text: $run, marks: [{type: "link", attrs: {href: $run}}]}]},
        para("Commit de develop: " + $sha)]
      + (if ($ts | length) > 0 then [para("Pruebas que fallan (también tras el reintento; navegadores):"), items($ts)] else [] end)
      + (if $missing then [para($jobs)] else (if ($js | length) > 0 then [para("Jobs rojos:"), items($js)] else [] end) end)
      + (if $missing then [] else [para("Arreglar la prueba o el producto antes de la próxima release a main: un nocturno rojo la bloquea (constitución VII.10, scripts/ci-nightly-gate.sh).")] end))}'
}

if $dry; then
  for p in "${plan[@]}"; do
    IFS=$'\t' read -r summary tests <<<"$p"
    jq -nc --arg s "$summary" --argjson d "$(description "$tests")" --arg l1 "$LABEL" --arg l2 "$REPO_LABEL" \
      '{summary: $s, labels: [$l1, $l2], description: $d}'
  done
  exit 0
fi

if [ -z "${JIRA_BASE_URL:-}" ] || [ -z "${JIRA_EMAIL:-}" ] || [ -z "${JIRA_API_TOKEN:-}" ]; then
  echo "::warning title=Jira::Sin JIRA_BASE_URL, JIRA_EMAIL o JIRA_API_TOKEN en el repositorio: el nocturno rojo no se reflejó en Jira (${#plan[@]} bug(s) pendientes)."
  exit 0
fi
command -v curl >/dev/null 2>&1 || { echo "ci-nightly-jira: falta curl" >&2; exit 1; }
base_url="${JIRA_BASE_URL%/}"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT; chmod 700 "$tmp"
# Credentials go to curl in a private config file, never on its command line or in any output.
printf 'header = "Authorization: Basic %s"\n' "$(printf '%s:%s' "$JIRA_EMAIL" "$JIRA_API_TOKEN" | base64 | tr -d '\n')" > "$tmp/auth"
chmod 600 "$tmp/auth"; unset JIRA_API_TOKEN
http_code=""
jira() { # <method> <path> [<json body file>]
  local a=(-sS --connect-timeout 10 --max-time 30 -K "$tmp/auth" -o "$tmp/resp" -w '%{http_code}' -X "$1" -H 'Accept: application/json')
  if [ -n "${3:-}" ]; then a+=(-H 'Content-Type: application/json' --data-binary "@$3"); fi
  http_code="$(curl "${a[@]}" "${base_url}$2")" || { echo "ci-nightly-jira: sin conexión con Jira ($1 $2)" >&2; exit 1; }
}
jira_error() { jq -r '[(.errorMessages // [])[], ((.errors // {}) | to_entries[] | "\(.key): \(.value)")] | join("; ")' "$tmp/resp" 2>/dev/null || true; }

# Every open MyNet e2e-nightly bug, all pages (/search/jql pages with nextPageToken until isLast).
jql="project = ${PROJECT_KEY} AND issuetype = ${BUG_TYPE_ID} AND labels = \"${LABEL}\" AND labels = \"${REPO_LABEL}\" AND statusCategory != Done ORDER BY created ASC"
: > "$tmp/open.jsonl"; token=""
for _ in $(seq 1 50); do
  q="jql=$(jq -rn --arg q "$jql" '$q | @uri')&fields=summary&maxResults=100"
  [ -z "$token" ] || q+="&nextPageToken=$(jq -rn --arg t "$token" '$t | @uri')"
  jira GET "/rest/api/3/search/jql?$q"
  [ "$http_code" = 200 ] || { echo "ci-nightly-jira: búsqueda en Jira falló (HTTP $http_code): $(jira_error)" >&2; exit 1; }
  # Raw JSON objects, compared in jq below: no @tsv/awk escaping of a backslash or a tab in a summary.
  jq -c '.issues[]? | {key, summary: .fields.summary}' "$tmp/resp" >> "$tmp/open.jsonl"
  token="$(jq -r 'if .isLast == false then (.nextPageToken // "") else "" end' "$tmp/resp")"
  [ -n "$token" ] || break
done

for p in "${plan[@]}"; do
  IFS=$'\t' read -r summary tests <<<"$p"
  key="$(jq -rs --arg s "$summary" 'map(select(.summary == $s)) | .[0].key // empty' "$tmp/open.jsonl")"
  if [ -n "$key" ]; then
    jq -nc --arg run "$run_url" --arg sha "$sha" --argjson missing "$missing" '{body: {type: "doc", version: 1, content: [{type: "paragraph", content: [
      {type: "text", text: (if $missing then "Sigue sin correr el nocturno (visto en el commit \($sha)): " else "Sigue fallando en el nocturno (commit \($sha)): " end)}, {type: "text", text: $run, marks: [{type: "link", attrs: {href: $run}}]}]}]}}' > "$tmp/comment.json"
    jira POST "/rest/api/3/issue/${key}/comment" "$tmp/comment.json"
    [ "$http_code" = 201 ] || { echo "ci-nightly-jira: no se pudo comentar ${key} (HTTP $http_code): $(jira_error)" >&2; exit 1; }
    echo "comentado ${key} ${summary}"
  else
    jq -nc --arg project "$PROJECT_KEY" --arg itype "$BUG_TYPE_ID" --arg summary "$summary" --arg pf "$PRODUCT_FIELD" \
      --arg pv "$PRODUCT_VALUE" --arg l1 "$LABEL" --arg l2 "$REPO_LABEL" --argjson d "$(description "$tests")" \
      --arg vf "$VERSION_FIELD" --arg vv "develop+${sha:0:7}" \
      '{fields: ({project: {key: $project}, issuetype: {id: $itype}, summary: $summary,
        labels: [$l1, $l2], description: $d} + {($pf): {value: $pv}} + {($vf): $vv})}' > "$tmp/issue.json"
    jira POST "/rest/api/3/issue" "$tmp/issue.json"
    [ "$http_code" = 201 ] || { echo "ci-nightly-jira: no se pudo crear el bug (HTTP $http_code): $(jira_error)" >&2; exit 1; }
    k="$(jq -r '.key' "$tmp/resp")"
    echo "creado ${k} ${summary}"
    echo "::warning title=Jira::Nocturno rojo: ${k} ${base_url}/browse/${k}"
    jq -nc --arg k "$k" --arg s "$summary" '{key: $k, summary: $s}' >> "$tmp/open.jsonl"
  fi
done
