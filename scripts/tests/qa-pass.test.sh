#!/usr/bin/env bash
# Prueba de scripts/qa-pass.sh (pasos 7–8 de /speckit-qa-roadmap-register) sin red: repositorios git temporales con
# un «origin» desnudo local y roadmaps temporales.
#   qa-ok-ready     solo con la fila Done (no Blocked, In progress, Not started, casi-iguales como «Doneish») y sin
#                   reflejo pendiente; si no, sale 1 y dice por qué (Codex T060 r2).
#   branch-state    unused (local, sin commits sobre la base, nunca publicada) | work (commits o publicada, sin
#                   informe) | report (tiene qa/reports/<slug>-first-pass-*.md).
#   discard-branch  borra solo una rama unused; con commits, publicada o con upstream la deja y sale 1.
#   mirror-pending / restore-done  una fila Done con reflejo pendiente guarda el veredicto y lo recupera al terminar el
#                   reflejo; nunca promueve Blocked ni una fila sin veredicto Done registrado (Codex pre-push).
# Uso: bash scripts/tests/qa-pass.test.sh   (CI: scripts/tests/run-all.sh en el job «infra»)
# shellcheck disable=SC2016
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/qa-pass.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
cases=0
export GIT_AUTHOR_NAME=qa GIT_AUTHOR_EMAIL=qa@example.test GIT_COMMITTER_NAME=qa GIT_COMMITTER_EMAIL=qa@example.test
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

indent() { while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$1"; }
# run <args…>: sets $out, $err, $code (in the current directory)
run() {
  code=0
  out="$(bash "$script" "$@" 2> "$work/stderr")" || code=$?
  err="$(cat "$work/stderr")"
}
check() {
  cases=$((cases + 1))
  if eval "$2"; then echo "ok   $1"; else
    echo "FAIL $1: no se cumple: $2"; indent "code: $code
out: $out
err: $err"; failures=$((failures + 1))
  fi
}

# --- qa-ok-ready ------------------------------------------------------------------------------------------------
roadmap() { # <status cell> → a roadmap with a row for 007-x (and a near-miss 007-xy that is Done)
  local f="$work/roadmap-$cases.md"
  printf '# R\n\n| # | Feature | Status | Orchestrator notes |\n|---|---|---|---|\n| 6 | 007-xy | Done — 1 case | |\n| 7 | 007-x | %s | n |\n' "$1" > "$f"
  printf '%s' "$f"
}

f="$(roadmap 'Done — 12 cases, 10 PASS / 2 FAIL, 2 defects (1 High, 1 Low)')"
run qa-ok-ready 007-x --file "$f"
check "qa-ok-ready Done sin pendientes: sale 0" '[ "$code" = 0 ]'
f="$(roadmap '**Done — 3 cases**')"
run qa-ok-ready 007-x --file "$f" --pending ""
check "qa-ok-ready Done en negrita y pendientes vacíos: sale 0" '[ "$code" = 0 ]'
f="$(roadmap 'Done')"
run qa-ok-ready 007-x --file "$f"
check "qa-ok-ready «Done» a secas: sale 0" '[ "$code" = 0 ]'

f="$(roadmap 'Done — 3 cases')"
run qa-ok-ready 007-x --file "$f" --pending "BUG-X-001.md, BUG-X-002.md"
check "qa-ok-ready Done con reflejo pendiente: sale 1 y nombra los defectos" '[ "$code" = 1 ] && grep -qF "BUG-X-001.md, BUG-X-002.md" <<< "$out$err"'

for status in 'Blocked — an instance not started by this pass held http://localhost:5280/health/ready' \
  'In progress — pass finished, mirroring pending (BUG-X-001.md)' 'In progress' 'Not started' 'Doneish' \
  'Skipped (no observable behaviour)' 'Not Done'; do
  f="$(roadmap "$status")"
  run qa-ok-ready 007-x --file "$f"
  check "qa-ok-ready «$status»: sale 1 y cita el estado" '[ "$code" = 1 ] && grep -qF "«$status»" <<< "$out$err"'
done
f="$(roadmap 'Done')"
run qa-ok-ready 007-z --file "$f"
check "qa-ok-ready sin fila: sale 1" '[ "$code" = 1 ] && [ -n "$out$err" ]'
run qa-ok-ready --file "$f"
check "qa-ok-ready sin slug: sale 2" '[ "$code" = 2 ]'

# --- mirror-pending / restore-done (pre-push Codex P2) -----------------------------------------------------------
# A Done row downgraded while Jira mirroring is pending keeps the tester's verdict in its notes; restore-done brings it
# back once nothing is pending, and never promotes a Blocked row or a pending row without a recorded Done verdict.
pending_status='In progress — pass finished, mirroring pending'
verdict='Done — 12 cases, 10 PASS / 2 FAIL, 2 defects (1 High, 1 Low)'
row_status() { bash "$(dirname "$script")/qa-roadmap.sh" --file "$1" status 007-x; }
f="$(roadmap "$verdict")"
run mirror-pending 007-x "BUG-X-001.md, BUG-X-002.md" --file "$f"
check "mirror-pending sobre Done: sale 0 y pasa a In progress con la lista" '[ "$code" = 0 ] && [ "$(row_status "$f")" = "$pending_status (BUG-X-001.md, BUG-X-002.md)" ]'
check "mirror-pending guarda el veredicto del tester en las notas" 'grep -qF "Verdict before mirroring: «$verdict»." "$f"'
check "mirror-pending no toca la fila casi-igual" 'grep -qF "| 6 | 007-xy | Done — 1 case | |" "$f"'
run mirror-pending 007-x "BUG-X-002.md" --file "$f"
check "mirror-pending otra vez: actualiza la lista y no duplica el veredicto" '[ "$code" = 0 ] && [ "$(row_status "$f")" = "$pending_status (BUG-X-002.md)" ] && [ "$(grep -o "Verdict before mirroring" "$f" | wc -l)" = 1 ]'
run restore-done 007-x --pending "BUG-X-002.md" --file "$f"
check "restore-done con reflejo aún pendiente: sale 1 sin cambiar la fila" '[ "$code" = 1 ] && [ "$(row_status "$f")" = "$pending_status (BUG-X-002.md)" ] && grep -qF "BUG-X-002.md" <<< "$out"'
run restore-done 007-x --file "$f"
check "restore-done sin pendientes: vuelve al veredicto Done del tester" '[ "$code" = 0 ] && [ "$(row_status "$f")" = "$verdict" ]'
run qa-ok-ready 007-x --file "$f"
check "tras restore-done qa-ok-ready sale 0" '[ "$code" = 0 ]'
run restore-done 007-x --file "$f"
check "restore-done sobre Done: sale 0 sin cambios" '[ "$code" = 0 ] && [ "$(row_status "$f")" = "$verdict" ]'

f="$(roadmap 'Blocked — the stack did not start')"
run mirror-pending 007-x "BUG-X-001.md" --file "$f"
check "mirror-pending sobre Blocked: lo deja Blocked y anota el pendiente" '[ "$code" = 0 ] && [ "$(row_status "$f")" = "Blocked — the stack did not start" ] && grep -qF "Jira mirroring pending (BUG-X-001.md)." "$f"'
run restore-done 007-x --file "$f"
check "restore-done nunca promueve Blocked" '[ "$code" = 1 ] && [ "$(row_status "$f")" = "Blocked — the stack did not start" ] && grep -qF "«Blocked — the stack did not start»" <<< "$out"'

f="$(roadmap "$pending_status (BUG-X-001.md)")"
run restore-done 007-x --file "$f"
check "restore-done sin veredicto registrado: sale 1 sin promover" '[ "$code" = 1 ] && [ "$(row_status "$f")" = "$pending_status (BUG-X-001.md)" ]'
printf '| 8 | 007-w | %s (B.md) | Verdict before mirroring: «Blocked — x». |\n' "$pending_status" >> "$f"
code=0; out="$(bash "$script" restore-done 007-w --file "$f")" || code=$?
check "restore-done con un veredicto registrado que no es Done: sale 1 sin promover" '[ "$code" = 1 ] && grep -qF "| 8 | 007-w | $pending_status (B.md) |" "$f"'
run mirror-pending 007-x "" --file "$f"
check "mirror-pending sin lista: sale 2" '[ "$code" = 2 ]'

# --- branch-state / discard-branch --------------------------------------------------------------------------------
# A fresh clone of a bare origin with one commit on develop; ROW_BASE = develop.
fresh() {
  local d="$work/repo-$cases"
  git init -q --bare "$d-origin.git"
  git init -q -b develop "$d"
  (cd "$d" && mkdir -p qa/reports && echo r > qa/execution-roadmap.md && git add . && git commit -qm base \
    && git remote add origin "$d-origin.git" && git push -q origin develop)
  cd "$d"
}
B="qa/pass-007-x-2026-11-20"

fresh; git branch "$B" develop
run branch-state "$B" develop 007-x
check "branch-state recién creada sin commits: unused" '[ "$code" = 0 ] && [ "$out" = unused ]'
git commit -q --allow-empty -m "develop avanza"
run branch-state "$B" develop 007-x
check "branch-state detrás de una base que avanzó: unused" '[ "$out" = unused ]'
run discard-branch "$B" develop
check "discard-branch unused: la borra y sale 0" '[ "$code" = 0 ] && [ -z "$(git branch --list "$B")" ]'

fresh; git branch "$B" develop; git checkout -q "$B"; git commit -q --allow-empty -m "en curso"; git checkout -q develop
run branch-state "$B" develop 007-x
check "branch-state con un commit propio sin informe: work" '[ "$out" = work ]'
run discard-branch "$B" develop
check "discard-branch con commits: la deja y sale 1" '[ "$code" = 1 ] && [ -n "$(git branch --list "$B")" ] && grep -q "commit" <<< "$out$err"'

fresh; git branch "$B" develop; git push -q origin "$B"
run branch-state "$B" develop 007-x
check "branch-state publicada sin commits: work" '[ "$out" = work ]'
run discard-branch "$B" develop
check "discard-branch publicada: la deja y sale 1" '[ "$code" = 1 ] && [ -n "$(git branch --list "$B")" ] && grep -q "origin" <<< "$out$err"'

fresh; git branch "$B" develop; git config "branch.$B.remote" origin; git config "branch.$B.merge" "refs/heads/$B"
run discard-branch "$B" develop
check "discard-branch con upstream configurado: la deja y sale 1" '[ "$code" = 1 ] && [ -n "$(git branch --list "$B")" ]'

fresh; git branch "$B" develop; git push -q origin "develop:refs/heads/${B}-bis"
run discard-branch "$B" develop
check "discard-branch: una rama remota casi igual (-bis) no cuenta como publicada" '[ "$code" = 0 ] && [ -z "$(git branch --list "$B")" ]'

fresh; git branch "$B" develop; git checkout -q "$B"
echo informe > "qa/reports/007-x-first-pass-2026-11-20.md"; git add qa/reports; git commit -qm informe; git checkout -q develop
run branch-state "$B" develop 007-x
check "branch-state con informe: report" '[ "$out" = report ]'

fresh; git branch "$B" develop; git checkout -q "$B"
echo informe > "qa/reports/007-xy-first-pass-2026-11-20.md"; git add qa/reports; git commit -qm informe; git checkout -q develop
run branch-state "$B" develop 007-x
check "branch-state con el informe de otro slug (007-xy): work" '[ "$out" = work ]'

fresh; git push -q origin "develop:refs/heads/$B"
run branch-state "$B" develop 007-x
check "branch-state solo en origin: work" '[ "$code" = 0 ] && [ "$out" = work ]'

fresh
run branch-state "$B" develop 007-x
check "branch-state de una rama que no existe: sale 1" '[ "$code" = 1 ]'
run discard-branch "$B" develop
check "discard-branch de una rama que no existe: sale 1" '[ "$code" = 1 ]'
run discard-branch develop
check "discard-branch sin base: sale 2" '[ "$code" = 2 ]'
run rara
check "orden desconocida: sale 2" '[ "$code" = 2 ]'
# --- prepare-pass (paso 7b, revisión profunda I1) ------------------------------------------------------------------
# pnpm y gh falsos en el PATH: el de pnpm imprime un error y sale con $STUB_PNPM_EXIT.
mkdir -p "$work/bin"
cat > "$work/bin/pnpm" <<'STUB'
#!/usr/bin/env bash
echo "stub pnpm $* en $(pwd)"
echo "ERR_PNPM_OUTDATED_LOCKFILE  Cannot install with frozen-lockfile"
exit "${STUB_PNPM_EXIT:-0}"
STUB
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "${STUB_GH_LOG:-/dev/null}"
[ "${STUB_GH_EXIT:-0}" = 0 ] || { echo "error connecting to api.github.com" >&2; exit "$STUB_GH_EXIT"; }
printf '%s\n' "${STUB_GH_OUT-0}"
STUB
chmod +x "$work/bin/pnpm" "$work/bin/gh"
stubbed() { PATH="$work/bin:$PATH" run "$@"; }

fresh; wt="$work/wt-$cases"; log="$work/build-$cases.log"
STUB_PNPM_EXIT=1 stubbed prepare-pass 007-x develop "$B" "$wt" "$log"
check "prepare-pass con pnpm install fallido: sale 1 y lo dice" '[ "$code" = 1 ] && grep -q "pnpm install falló" <<< "$out$err"'
check "prepare-pass con install fallido: conserva el log con la salida de pnpm install" 'grep -q "ERR_PNPM_OUTDATED_LOCKFILE" "$log" && grep -qF "$log" <<< "$out$err"'
check "prepare-pass con install fallido: quita el worktree y borra la rama sin usar" '[ ! -d "$wt" ] && [ -z "$(git branch --list "$B")" ] && ! git worktree list | grep -qF "$wt"'
check "prepare-pass con install fallido: el roadmap de develop no cambia" '[ "$(git show develop:qa/execution-roadmap.md)" = r ]'

fresh; wt="$work/wt-$cases"; log="$work/build-$cases.log"
STUB_PNPM_EXIT=0 stubbed prepare-pass 007-x develop "$B" "$wt" "$log"
check "prepare-pass con install correcto: sale 0, deja worktree y rama" '[ "$code" = 0 ] && [ -d "$wt" ] && [ -n "$(git branch --list "$B")" ]'
check "prepare-pass instala en el worktree con los hooks del repo" 'grep -qF "en $wt" "$log" && [ "$(git -C "$wt" config core.hooksPath)" = .githooks ]'
run prepare-pass 007-x develop "$B"
check "prepare-pass sin worktree ni log: sale 2" '[ "$code" = 2 ]'

# Limpieza a medias (re-revisión hallazgo 3): un git falso en otro PATH falla «worktree remove» o «config
# core.hooksPath» y delega el resto en el git real; la limpieza sigue y el mensaje con el log sale igual.
mkdir -p "$work/gitbin"
cat > "$work/gitbin/git" <<'STUB'
#!/usr/bin/env bash
case "${STUB_GIT_FAIL:-} $*" in
  "worktree-remove worktree remove"*) echo "fatal: cannot remove a locked working tree" >&2; exit 128 ;;
  "hooks -C "*" config core.hooksPath"*) echo "error: could not lock config file" >&2; exit 255 ;;
esac
exec "$REAL_GIT" "$@"
STUB
chmod +x "$work/gitbin/git"
REAL_GIT="$(command -v git)"; export REAL_GIT
gitstubbed() { PATH="$work/gitbin:$work/bin:$PATH" run "$@"; }

fresh; wt="$work/wt-$cases"; log="$work/build-$cases.log"
STUB_PNPM_EXIT=1 STUB_GIT_FAIL=worktree-remove gitstubbed prepare-pass 007-x develop "$B" "$wt" "$log"
check "prepare-pass, install fallido y worktree remove fallido: sale 1 con la línea del log" '[ "$code" = 1 ] && grep -q "pnpm install falló" <<< "$out$err" && grep -qF "$log" <<< "$out$err"'
check "prepare-pass, worktree remove fallido: lo dice y nombra el worktree" 'grep -qF "no se pudo quitar el worktree $wt" <<< "$out$err"'
git worktree remove --force "$wt" 2> /dev/null || true; git branch -q -D "$B" 2> /dev/null || true

fresh; wt="$work/wt-$cases"; log="$work/build-$cases.log"
STUB_PNPM_EXIT=0 STUB_GIT_FAIL=hooks gitstubbed prepare-pass 007-x develop "$B" "$wt" "$log"
check "prepare-pass con hooksPath fallido: sale 1 y lo dice" '[ "$code" = 1 ] && grep -q "no se pudieron configurar los hooks" <<< "$out$err"'
check "prepare-pass con hooksPath fallido: quita el worktree y borra la rama sin usar" '[ ! -d "$wt" ] && [ -z "$(git branch --list "$B")" ] && ! git worktree list | grep -qF "$wt"'

# --- registered (paso 3, revisión profunda I3) ---------------------------------------------------------------------
reg_repo() { # <status of 007-x on develop or ''>: fresh repo whose origin/develop roadmap has (or lacks) the row
  fresh
  if [ -n "$1" ]; then
    printf '| # | Feature | Status | Orchestrator notes |\n|---|---|---|---|\n| 7 | 007-x | %s | |\n' "$1" > qa/execution-roadmap.md
  else
    printf '| # | Feature | Status | Orchestrator notes |\n|---|---|---|---|\n| 6 | 007-xy | Not started | |\n' > qa/execution-roadmap.md
  fi
  git commit -qam roadmap && git push -q origin develop && git fetch -q origin
}
reg_repo 'Not started'
STUB_GH_EXIT=1 stubbed registered 007-x
check "registered con la fila en origin/develop: sale 0 con base origin/develop (sin consultar gh)" '[ "$code" = 0 ] && [ "$out" = origin/develop ]'

reg_repo ''
STUB_GH_EXIT=0 STUB_GH_OUT=0 stubbed registered 007-x
check "registered sin fila ni PR abierto (007-xy no cuenta): sale 1" '[ "$code" = 1 ] && [ -z "$out" ]'

reg_repo ''
STUB_GH_EXIT=1 stubbed registered 007-x
check "registered con gh fallando: sale 3 y lo dice (nunca «ya registrada»)" '[ "$code" = 3 ] && [ -z "$out" ] && grep -q "gh" <<< "$err"'

reg_repo ''
STUB_GH_EXIT=0 STUB_GH_OUT="" stubbed registered 007-x
check "registered con gh sin número: sale 3" '[ "$code" = 3 ] && [ -z "$out" ]'

reg_repo ''
git push -q origin "develop:refs/heads/qa/register-007-x"
ghlog="$work/gh-$cases.log"
STUB_GH_LOG="$ghlog" STUB_GH_EXIT=0 STUB_GH_OUT=1 stubbed registered 007-x
check "registered con un PR qa/register abierto: sale 0 con su rama remota como base" '[ "$code" = 0 ] && [ "$out" = origin/qa/register-007-x ] && git rev-parse -q --verify origin/qa/register-007-x >/dev/null'
check "registered busca el PR por la rama exacta (--head), no por búsqueda de texto" 'grep -qF -- "--head qa/register-007-x" "$ghlog"'

reg_repo ''
STUB_GH_EXIT=0 STUB_GH_OUT=1 stubbed registered 007-x
check "registered con PR abierto pero la rama no se puede traer: sale 3" '[ "$code" = 3 ] && [ -z "$out" ]'

cd "$work"

echo "${cases} casos, ${failures} fallo(s)"
[ "$failures" -eq 0 ]
