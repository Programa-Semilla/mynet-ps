#!/usr/bin/env bash
# Prueba de scripts/qa-tester-folder.sh contra un repositorio temporal: prepare copia solo qa/, los spec.md pedidos, el
# skill qa-blackbox y qa-roadmap.sh, sin CLAUDE.md raíz ni código ni .git; rechaza una carpeta dentro de un repositorio
# o bajo un CLAUDE.md, una carpeta existente, una ruta relativa y un spec que falta; collect devuelve solo qa/.
# Uso: bash scripts/tests/qa-tester-folder.test.sh   (CI: job «infra» de .github/workflows/ci.yml)
# The checks are eval-ed strings and the markdown quotes backticks literally.
# shellcheck disable=SC2016,SC2034
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/qa-tester-folder.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
cases=0
ok() { cases=$((cases + 1)); echo "ok   $1"; }
fail() { cases=$((cases + 1)); failures=$((failures + 1)); echo "FAIL $1"; }
check() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }

# A fake repository: root CLAUDE.md, code, two specs (one with a plan), qa/, the skill and the roadmap script.
repo="$work/repo"
mkdir -p "$repo/qa/defects" "$repo/src" "$repo/specs/018-uno" "$repo/specs/019-dos" "$repo/.claude/skills/qa-blackbox" "$repo/scripts"
echo "secreto de implementación" > "$repo/CLAUDE.md"
echo "codigo" > "$repo/src/App.cs"
echo "spec uno" > "$repo/specs/018-uno/spec.md"
echo "plan uno" > "$repo/specs/018-uno/plan.md"
echo "spec dos" > "$repo/specs/019-dos/spec.md"
echo "reglas" > "$repo/qa/CLAUDE.md"
echo "| # | Feature |" > "$repo/qa/execution-roadmap.md"
echo "persona" > "$repo/.claude/skills/qa-blackbox/SKILL.md"
echo "#!/usr/bin/env bash" > "$repo/scripts/qa-roadmap.sh"
cat > "$repo/.claude/settings.json" <<'JSON'
{"permissions":{"allow":["Bash"]},
 "enabledPlugins":{"chrome-devtools-mcp@chrome-devtools-plugins":true,"spex@spex-plugin-development":true,"superpowers@claude-plugins-official":true},
 "extraKnownMarketplaces":{"chrome-devtools-plugins":{"source":{"source":"github","repo":"ChromeDevTools/chrome-devtools-mcp"}},"chrome-devtools-plugins-otro":{"source":{"source":"github","repo":"x/y"}},"spex-plugin-development":{"source":{"source":"github","repo":"rhuss/cc-spex"}}},
 "hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"bash scripts/guard-direct-merge.sh"}]}]}}
JSON
git -C "$repo" init -q && git -C "$repo" add -A && git -C "$repo" -c user.email=t@t -c user.name=t commit -qm init

outside="$work/fuera/qa-pass-018"
printed="$(bash "$script" prepare "$repo" "$outside" 018-uno)"
check "prepare imprime la carpeta" '[ "$printed" = "$outside" ]'
check "copia qa/" '[ -f "$outside/qa/CLAUDE.md" ] && [ -f "$outside/qa/execution-roadmap.md" ]'
check "copia el spec pedido" '[ "$(cat "$outside/specs/018-uno/spec.md")" = "spec uno" ]'
check "no copia el plan ni otro spec" '[ ! -e "$outside/specs/018-uno/plan.md" ] && [ ! -e "$outside/specs/019-dos" ]'
check "no copia código ni .git" '[ ! -e "$outside/src" ] && [ ! -e "$outside/.git" ]'
check "su CLAUDE.md no es el del repositorio" '! grep -q secreto "$outside/CLAUDE.md" && grep -q DISPATCH.md "$outside/CLAUDE.md"'
check "copia el skill y la herramienta del roadmap" '[ -f "$outside/.claude/skills/qa-blackbox/SKILL.md" ] && [ -f "$outside/tools/qa-roadmap.sh" ]'
s="$outside/.claude/settings.json"
check "settings del tester: solo el navegador (plugin y su marketplace, no uno de nombre parecido)" '[ "$(jq -c ".enabledPlugins" "$s")" = "{\"chrome-devtools-mcp@chrome-devtools-plugins\":true}" ] && [ "$(jq -c ".extraKnownMarketplaces | keys" "$s")" = "[\"chrome-devtools-plugins\"]" ]'
check "settings del tester: sin hooks ni permisos del repositorio" '[ "$(jq -c "keys" "$s")" = "[\"enabledPlugins\",\"extraKnownMarketplaces\"]" ]'
check "start-target.sh arranca pnpm qa:up en el worktree" 'grep -q "pnpm qa:up" "$outside/start-target.sh" && grep -qF "$repo" "$outside/start-target.sh" && [ -x "$outside/start-target.sh" ]'

two="$work/fuera/regresion"
bash "$script" prepare "$repo" "$two" 018-uno 019-dos >/dev/null
check "varios specs" '[ -f "$two/specs/018-uno/spec.md" ] && [ -f "$two/specs/019-dos/spec.md" ]'

check "rechaza una carpeta existente" '! bash "$script" prepare "$repo" "$outside" 018-uno 2>/dev/null'
check "rechaza una carpeta dentro del repositorio" '! bash "$script" prepare "$repo" "$repo/.claude/worktrees/qa" 018-uno 2>/dev/null && [ ! -e "$repo/.claude/worktrees" ]'
mkdir -p "$work/con-claude/sub" && echo x > "$work/con-claude/CLAUDE.md"
check "rechaza una carpeta bajo un CLAUDE.md" '! bash "$script" prepare "$repo" "$work/con-claude/sub/qa" 018-uno 2>/dev/null'
ln -s "$repo/.claude" "$work/alias"
check "rechaza una carpeta bajo un enlace simbólico al repositorio" '! bash "$script" prepare "$repo" "$work/alias/tester" 018-uno 2>/dev/null && [ ! -e "$repo/.claude/tester" ]'
mkdir -p "$work/seguro"
check "rechaza una ruta con .. que vuelve al repositorio" '! bash "$script" prepare "$repo" "$work/seguro/nuevo/../../repo/tester" 018-uno 2>/dev/null && [ ! -e "$repo/tester" ]'
check "rechaza una ruta relativa" '! bash "$script" prepare "$repo" "relativa/qa" 018-uno 2>/dev/null'
check "rechaza un spec que falta" '! bash "$script" prepare "$repo" "$work/fuera/falta" 099-nada 2>/dev/null && [ ! -e "$work/fuera/falta" ]'

# collect: the tester's new and changed qa/ files come back; nothing outside qa/.
echo "defecto" > "$outside/qa/defects/BUG-X-001.md"
echo "| 1 | 018-uno | Done |" >> "$outside/qa/execution-roadmap.md"
echo "intruso" > "$outside/fuera-de-qa.md"
changed="$(bash "$script" collect "$outside" "$repo")"
check "collect trae el defecto nuevo" 'grep -q "qa/defects/BUG-X-001.md" <<< "$changed"'
check "collect trae el roadmap cambiado" 'grep -q "qa/execution-roadmap.md" <<< "$changed"'
check "collect no copia nada fuera de qa/" '[ ! -e "$repo/fuera-de-qa.md" ]'

echo "$cases casos, $failures fallos"
[ "$failures" -eq 0 ]
