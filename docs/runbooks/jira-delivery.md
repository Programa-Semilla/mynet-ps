# Reflejo de la entrega en Jira (proyecto RS)

Cómo se mantiene el espejo de la entrega en Jira (`programasemilla.atlassian.net`, proyecto RS) y qué hacer a mano cuando
algo no se disparó. La convención corta vive en `CLAUDE.md` («Feature workflow» y «Jira (proyecto RS)»); aquí está el detalle.

## Qué se refleja y cómo

| Qué                                                        | Ticket                                                                      | Quién lo crea                               | Dónde queda la clave                                                                 |
| ---------------------------------------------------------- | --------------------------------------------------------------------------- | ------------------------------------------- | ------------------------------------------------------------------------------------ |
| El spec                                                    | Epic `<NNN> <nombre>`                                                       | `scripts/jira-plan.sh` (hook `after_tasks`) | `**Jira**: RS-n` bajo `**Feature Branch**` de `spec.md` y en `## Jira` de `tasks.md` |
| Cada historia de usuario                                   | Story (título del spec, en español)                                         | ídem                                        | ` [RS-n]` al final de su encabezado `### User Story N - …`                           |
| Fases transversales (Phase 0, Setup, Foundational, Polish) | Story extra «Fundaciones y cierre»                                          | ídem                                        | `**Fundaciones y cierre**: RS-n` en `## Jira` de `tasks.md`                          |
| Cada fase de `tasks.md`                                    | Subtask `Fase N: <título>` bajo su historia (o bajo «Fundaciones y cierre») | ídem                                        | ` [RS-n]` al final de su encabezado `## Phase N: …`                                  |
| Defecto de QA                                              | Bug                                                                         | `scripts/qa-jira-bug.sh`                    | `jira_issue` del defecto                                                             |

Nunca un ticket por tarea `T###` ni por chore. Etiquetas de cada ticket: `spec-<NNN>`, el directorio del spec y `mynet`;
la prioridad P1/P2/P3 va en la descripción y en la etiqueta `p1`/`p2`/`p3` (RS no tiene el campo Priority en sus pantallas).
Tipos y campos reales de RS (Epic 10006, Story 10009, Subtask 10007, campo estándar `parent`, Product y Product Version):
cabecera de `scripts/jira-plan.sh`.

Las etapas avanzan con `scripts/jira-sync.sh stage <etapa> RS-n…` (solo hacia delante, con rollup a historia y épica):

| Etapa                   | Cuándo                                           | Quién                                                                                                                                                   |
| ----------------------- | ------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `in-progress`           | empieza la rama o la fase                        | el agente de fase, a mano (`tasks.md` «## Jira»)                                                                                                        |
| `in-review`             | se abre el PR hacia `develop` (no en borrador)   | `.github/workflows/jira-pr.yml`                                                                                                                         |
| `en-develop`            | se fusiona en `develop`                          | `.github/workflows/jira-pr.yml`                                                                                                                         |
| `qa-ok`                 | la fila de QA de la funcionalidad queda Done     | la sesión que cierra la fila (`/speckit-qa-roadmap-register` Step 8, `/qa-watch-bugfix`)                                                                |
| `en-main`, `produccion` | despliegue a producción en GCP con humo correcto | `.github/workflows/deploy-gcp.yml`, job `jira` (desde el último despliegue vivo: `scripts/jira-deploy-range.sh`; `produccion` solo con maintenance=off) |

`jira-pr.yml` toma las claves del **título** del PR: sin `RS-n` en el título no hay reflejo. Un PR de una fase lleva las
claves de la fase y de su historia; el squash las propaga a `develop` y `main`, y de ahí se toman al desplegar.

## Cómo se dispara solo (y por qué puede no hacerlo)

1. `/speckit-tasks` termina → hook `after_tasks` `speckit.jira.plan` (skill `/speckit-jira-plan`) → `scripts/jira-plan.sh
<spec> --apply` y un commit `docs(jira): claves de Jira del spec <NNN>` en la rama de la funcionalidad (sin push).
2. El hook está registrado en `.specify/extensions.yml`, que está en git pero spec-kit/spex regeneran en cada
   refresco. Por eso existe `scripts/register-project-hooks.sh`:
   - `bash scripts/register-project-hooks.sh --check` al empezar una funcionalidad y en cada worktree nuevo: informa si faltan el
     hook `qa` (`after_finish`) o el `jira` (`after_tasks`) en este checkout y en cada `.claude/worktrees/*/`; sale 1 si falta algo.
   - `bash scripts/register-project-hooks.sh` (sin opciones) tras **cualquier refresco** de spec-kit/spex o en un checkout nuevo:
     añade lo que falte, idempotente.

## Comandos a mano

```bash
# Simular (no escribe nada; lee Jira): qué crearía para un spec
bash scripts/jira-plan.sh specs/<NNN-nombre>
# Crear lo que falte y escribir las claves (idempotente; re-ejecutable tras añadir una fase)
bash scripts/jira-plan.sh specs/<NNN-nombre> --apply
# Etapas
bash scripts/jira-sync.sh stage in-progress RS-n RS-m
bash scripts/jira-sync.sh stage in-review RS-n --dry-run      # simular
bash scripts/jira-sync.sh keys origin/develop..HEAD           # claves RS-n citadas en los commits de un rango
bash scripts/jira-sync.sh stage qa-ok RS-n --comment "QA de caja negra terminada."
```

Las claves de un spec: `grep -hE '^#{2,3} .*\[RS-[0-9]+\]' specs/<NNN-nombre>/spec.md specs/<NNN-nombre>/tasks.md`.

## Si faltan claves

- **El hook no corrió** (no hay `**Jira**:` en `spec.md`): `bash scripts/register-project-hooks.sh --check`; si falla, sin `--check`; luego
  `/speckit-jira-plan` o `bash scripts/jira-plan.sh specs/<NNN-nombre> --apply` y `git commit` de los dos archivos
  (`docs(jira): claves de Jira del spec <NNN>`).
- **Jira no estaba disponible o faltaban credenciales** (el script advirtió y salió 0): repetir `--apply`; solo crea lo que falte.
- **Se borraron las claves de los archivos pero los tickets existen**: `--apply` los reconoce por las etiquetas `spec-<NNN>` y `mynet` (los números de spec se repiten entre productos de RS) y el
  resumen exacto, no crea nada y vuelve a escribir las claves.
- **Se añadió una fase o historia después**: `--apply` crea solo el ticket nuevo bajo el padre que corresponda.
- **Un ticket se creó duplicado a mano o se renombró un título**: el script se guía por la clave escrita en el encabezado; borre o
  cierre el duplicado en Jira y deje la clave buena en el archivo.
- **Una fase de una historia aparece bajo «Fundaciones y cierre»**: su encabezado no cita la historia (`User Story N`/`[USn]`) ni sus
  tareas llevan todas el mismo `[USn]`; añádalo y mueva la subtarea en Jira (el script no reubica tickets existentes).
- **Faltan claves en un PR ya abierto**: añádalas al título (`gh pr edit <n> --title …`); `jira-pr.yml` solo corre al abrir, reabrir,
  sacar de borrador y fusionar, así que tras un cambio de título ejecute la etapa a mano.

## Variables y secreto de GitHub (los pone el usuario)

`jira-pr.yml` usa los mismos nombres. Sin ellos se omiten sin fallar:

| Nombre           | Tipo                     | Valor                                                         |
| ---------------- | ------------------------ | ------------------------------------------------------------- |
| `JIRA_BASE_URL`  | variable del repositorio | `https://programasemilla.atlassian.net`                       |
| `JIRA_EMAIL`     | variable del repositorio | la cuenta de Atlassian dueña del token                        |
| `JIRA_API_TOKEN` | secreto del repositorio  | token de API de esa cuenta (no se imprime en ningún registro) |

```bash
gh variable set JIRA_BASE_URL --body 'https://programasemilla.atlassian.net'
gh variable set JIRA_EMAIL --body '<correo>'
gh secret set JIRA_API_TOKEN   # pega el token cuando lo pida
```

Credenciales locales (sesiones y scripts a mano): `~/.config/jira-programasemilla.env` (modo 600) con `JIRA_BASE_URL`, `JIRA_EMAIL` y
`JIRA_API_TOKEN`; nunca en el repositorio. `scripts/qa-jira-bug.sh` toma antes las variables del entorno; sin credenciales avisa, sale 0 y deja el
defecto pendiente de reflejar (`--mirror-state` lo dice).

## Pruebas

`bash scripts/tests/jira-plan.test.sh`, `bash scripts/tests/jira-sync.test.sh` y `bash scripts/tests/register-project-hooks.test.sh`
(un `curl` falso o árboles temporales; sin red). Se corren a mano con `bash scripts/tests/run-all.sh` (aún no hay job de CI: el agregado `verify` exige exactamente diez comprobaciones por la constitución).
