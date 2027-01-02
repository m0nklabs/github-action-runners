# Self-Hosted GitHub Actions Runners (centraal)

Centrale pool van **self-hosted GitHub Actions runners** voor de
`m0nklabs`-organisatie op host **`aikvm3`** (48 CPU, 100.0 GiB RAM, 2× NVIDIA GPU:
RTX 3060 + RTX 5060 Ti).

> **Principe:** runners zijn **org-level** — ze bedienen **álle** projecten in de
> org (en op verzoek ook privé-accounts). Er is dus **nooit één runner per
> project** meer. Project-specifieke omgeving wordt per project aangeleverd via
> een env-bestand (zie hieronder), niet door aparte runners te draaien.

> **Uitzondering — `m0nk111` repo-level runners (PR-Piet).** Het user-account
> `m0nk111` is géén org, en GitHub biedt géén account-level runner-pools — dus
> voor de `m0nk111/<repo>`-repos zijn **repo-level** runners de enige optie.
> Deze staan onder `/home/flip/github-action-runners-m0nk111/run-<repo>` (naam
> `m0nk111-<repo>-runner`, labels `self-hosted, Linux`, systemd-unit
> `actions.runner.m0nk111-<repo>.m0nk111-<repo>-runner.service`), elk met een
> repo-secret `GUARDIAN_API_KEY` (de pr-piet gateway key). Ze draaien PR-Piet
> (single-call review). Dit is de enige uitzondering op het org-level-principe;
> dit werd bewust gedaan op verzoek (2026-08-27) en moet niet voor andere
> accounts/repos gekopieerd worden zonder expliciete aanleiding.

---

## Doelarchitectuur

```
/home/flip/github-action-runners/
├── README.md                          # dit bestand
├── AGENTS.md                          # instructies voor AI-agents/LLM's in deze repo
├── actions-runner-1/                  # runner-installatie (m0nklabs-runner-1)
├── actions-runner-2/                  # runner-installatie (m0nklabs-runner-2)
├── actions-runner-3/                  # runner-installatie (m0nklabs-runner-3)
├── actions-runner-4/                  # runner-installatie (m0nklabs-runner-4)
├── bin/
│   └── gpu-run.sh                     # centrale GPU-lock wrapper (1 GPU-job tegelijk)
├── env/
│   ├── common.github-action-runner.env      # gedeelde basis-omgeving (wordt .env in elke runner)
│   └── <project>.github-action-runner.env   # VOORBEELD per-project omgeving
├── provision/
│   ├── install-runner.sh              # registreer één runner bij GitHub (org-level)
│   └── install-all.sh                 # installeer + configureer alles (runner + services)
└── deploy/
    ├── install-services.sh            # systemd-units genereren + starten + GPU drop-ins
    └── uninstall-all.sh               # services stoppen + runners de-registreren
```

## De 4 runners

| Runner | GitHub-naam | Labels | GPU | Launcher service |
|--------|-------------|--------|-----|------------------|
| 1 | `m0nklabs-runner-1` | `self-hosted, Linux, X64, gpu` | ✅ GPU 0+1 | `actions.runner.m0nklabs.m0nklabs-runner-1.service` |
| 2 | `m0nklabs-runner-2` | `self-hosted, Linux, X64, gpu` | ✅ GPU 0+1 | `actions.runner.m0nklabs.m0nklabs-runner-2.service` |
| 3 | `m0nklabs-runner-3` | `self-hosted, Linux, X64, gpu` | ✅ GPU 0+1 | `actions.runner.m0nklabs.m0nklabs-runner-3.service` |
| 4 | `m0nklabs-runner-4` | `self-hosted, Linux, X64, gpu` | ✅ GPU 0+1 | `actions.runner.m0nklabs.m0nklabs-runner-4.service` |

> **Alle 4 runners zijn GPU-capabel.** Het zijn 4 processen op dezelfde machine
> (`aikvm3`) met dezelfde 2 GPU's (RTX 3060 + RTX 5060 Ti) en dezelfde tools —
> GPU-capabel maken kost dus géén extra schijf/hardware. Elke runner heeft het
> `gpu`-label én een systemd-drop-in met GPU-omgeving (`CUDA_VISIBLE_DEVICES=0,1`,
> `venvs/gpu`). **Of** een job de GPU-ability inzet, bepaalt het project via zijn
> per-project env/workflow — niet via aparte runners.

---

## Hoe projecten de runners gebruiken

Elk project (zoals `m0nklabs/oelala`) kan deze pool gewoon gebruiken met
`runs-on`. Alle 4 runners draaien voor de hele org, dus er hoeft niets per
project geconfigureerd te worden.

**Generieke jobs (geen GPU):**
```yaml
jobs:
  build:
    runs-on: [self-hosted, Linux]
    steps:
      - uses: actions/checkout@v4
```

**GPU-jobs (serieel, met centrale lock):**
```yaml
jobs:
  train:
    runs-on: [self-hosted, Linux, gpu]
    steps:
      - uses: actions/checkout@v4
      - name: Train
        run: |
          /home/flip/github-action-runners/bin/gpu-run.sh python train.py ...
```

> **GPU loopt SERIEEL (1 tegelijk).** Alle 4 runners delen dezelfde 2 GPU's
> (`CUDA_VISIBLE_DEVICES=0,1`) op dezelfde host. Om te voorkomen dat meerdere
> GPU-jobs tegelijk op dezelfde kaarten concurreren, moet **elke GPU-job zijn
> zware commando's wrappen met `bin/gpu-run.sh`**. Dat pakt een centrale lock
> (`flock` op `.gpu.lock`): als er al een GPU-job bezig is, WACHT de volgende
> netjes tot die klaar is — er draait nooit meer dan 1 GPU-job tegelijk.
>
> ⚠️ Ga bij een GPU-job **altijd** langs `gpu-run.sh`. Anders kunnen twee
> GPU-jobs (op verschillende runners) parallel op dezelfde kaarten terechtkomen.
> Wil je één specifieke kaart, gebruik dan `CUDA_VISIBLE_DEVICES` binnenin.

---

## Generieke, taal-specifieke workflows (reusable)

Om wildgroei én kwaliteitsverschil per project tegen te gaan, levert deze repo
**herbruikbare (reusable) workflows** per programmeertaal. Een project draait
**alleen de workflows voor de talen die het werkelijk bevat** — geen overbodige
checks voor andere talen.

> De centrale repo is **publiek**: projecten kunnen de reusable workflows
> cross-repo aanroepen met `uses: m0nklabs/github-action-runners/...@main`
> (cross-repo reusable werkt niet vanuit een privé-repo).

Beschikbare reusable workflows (in `.github/workflows/`):

| Workflow | Taal | Doet |
|----------|------|------|
| `python-ci.yml` | Python | ruff lint + pytest (**strict**; `allow-test-failures: true` = fail-open) |
| `frontend-ci.yml` | JavaScript + TypeScript | npm ci + test + build — **één workflow dekt beide** (JS én TS); zet `source-dir` op de map met de `package.json` (default `src/frontend`) |
| `go-ci.yml` | Go | vet + test + build |
| `rust-ci.yml` | Rust | fmt + clippy + test |
| `c-cpp-ci.yml` | C/C++ | CMake build + ctest |
| `csharp-ci.yml` | C#/.NET | dotnet restore + build + test |
| `java-ci.yml` | Java/Kotlin | Gradle/Maven build + test |
| `ruby-ci.yml` | Ruby | bundle install + test |
| `swift-ci.yml` | Swift | swift build + test |
| `gpu-ci.yml` | (GPU) | GPU-tests, serieel via `gpu-run.sh` |
| `codeql-ci.yml` | (CodeQL) | SAST security-scan per taal — **gratis op publieke repos** (`c-cpp`, `csharp`, `go`, `java-kotlin`, `javascript-typescript`, `python`, `ruby`, `swift`) |
| `semgrep-ci.yml` | (SAST) | **Private/public SAST** via one digest-pinned Semgrep OSS scan. Defaults: `config: p/default`, report-only findings; SARIF + coverage JSON as ordinary Actions artifacts, not Code Scanning. See [Semgrep contract](#semgrep-contract-and-rollout). |
| `dod-check.yml` | (proces) | **Definition of Done uit het MoniFuse-registry** uitvoeren (`mode: run`) of de laatste uitslag ophalen (`mode: report`), en die als PR-commentaar plaatsen; rode DoD laat de check falen. Caller moet `permissions: pull-requests: write` zetten. De admin-token komt lokaal van de runner (`~/.secrets/monifuse-admin.token`), nooit uit GitHub. |
| `codeql-detect.yml` | (CodeQL auto) | CodeQL met **automatische taal-detectie** (via GitHub languages API, met percentages) — geen handmatige `languages`-input |

### CodeQL met automatische taal-detectie

De eenvoudigste CodeQL-setup: projecten hoeven de talen niet zelf op te geven.
`codeql-detect.yml` vraagt de **GitHub languages API** op en laat in het
linguist-taalportret (met **percentages**) zien welke talen de repo bevat, en
draait CodeQL alleen voor de talen die het project werkelijk heeft.

```yaml
jobs:
  codeql:
    uses: m0nklabs/github-action-runners/.github/workflows/codeql-detect.yml@main
    with:
      min-percent: 1   # optioneel: sla talen onder 1% over
    secrets: inherit
```

> ⚠️ **Belangrijk:** de caller van een CodeQL-workflow (zowel `codeql-detect.yml`
> als `codeql-ci.yml`) moet zelf `permissions: security-events: write`
> declareren. Zonder die write-permission weigert GitHub de reusable te starten
> met `startup_failure` (0 jobs, geen log). Zet bovenaan de workflow:
>
> ```yaml
> permissions:
>   actions: read
>   contents: read
>   security-events: write
> ```
>
> Dit is nodig op **publieke** repos (gratis code-scanning). Op **privé**-repos
> vereist code-scanning betaald Advanced Security; `codeql-detect.yml` detecteert
> dat en slaat automatisch over (`languages=[]`) wanneer de repo privé is.

Lokaal hetzelfde inzicht per repo:

```bash
./bin/detect-languages.sh m0nklabs/oelala         # alle talen + %
./bin/detect-languages.sh --codeql m0nklabs/oelala # alleen CodeQL-talen
```

**Hoe een project de juiste talen aanroept** (bijv. een Python + Node project):

> **JavaScript + TypeScript** worden door **één** workflow gedekt
> (`frontend-ci.yml`) en door CodeQL als één taal
> (`javascript-typescript`). Stel `source-dir` van `frontend-ci` in op de map
> met de `package.json` — de default is `src/frontend`. Semgrep (`config: auto`)
> scant `.js`- en `.ts`-bestanden automatisch mee.

```yaml
name: CI

on:
  push: { branches: [main] }
  pull_request: { branches: [main] }

jobs:
  python:
    uses: m0nklabs/github-action-runners/.github/workflows/python-ci.yml@main
    secrets: inherit
  frontend:
    uses: m0nklabs/github-action-runners/.github/workflows/frontend-ci.yml@main
    with:
      source-dir: src/frontend
    secrets: inherit
  codeql:
    uses: m0nklabs/github-action-runners/.github/workflows/codeql-ci.yml@main
    with:
      languages: '["python", "javascript-typescript"]'
    secrets: inherit
```

- Alleen de nodige `uses:`-regels opnemen → een puur Rust-project zet enkel
  `rust-ci.yml`, nooit `python-ci.yml`.
- Elke workflow heeft `inputs` (zie het bestand) om paden, versies en
  opties per project te sturen. **Geen** overbodige taal-checks voor projecten
  die die taal niet hebben.
- Voorbeelden in `examples/`: `ci.example.yml` (CI), `ci-all.example.yml`
  (CI voor álle talen), `codeql.example.yml` (CodeQL met handmatige talen) en
  `codeql-detect.example.yml` (CodeQL met automatische taal-detectie).

### Gratis CI voor elke taal — privé en publiek

Alle `*-ci.yml`-workflows (Python, Node, Go, Rust, C/C++, C#, Java/Kotlin,
Ruby, Swift) zijn **vrij te gebruiken op élke repo, publiek én privé** — ze
draaien op de centrale self-hosted pool met open-source tools en hebben geen
GitHub-licentie nodig.

**CodeQL (SAST) verschilt hierin:** voor code-scanning was de CodeQL-software
gratis op **publieke** repos. Op **privé**-repos is CodeQL alleen toegestaan
met betaald Advanced Security (de CodeQL Terms verbieden gebruik op niet-
open-source-codebases zonder die licentie). Daarom:
- Publieke repos → draaien `codeql-detect.yml`/`codeql-ci.yml` (gratis) en/of
  `semgrep-ci.yml`.
- Private repositories can use **`semgrep-ci.yml`** without GitHub Code Scanning
  entitlement. It runs Semgrep OSS and uploads ordinary Actions artifacts; it
  never calls the Code Scanning API. Runner access and any hosted Actions
  minutes are separate requirements, not granted by calling a public workflow.

### Semgrep contract and rollout

See [`examples/semgrep.example.yml`](examples/semgrep.example.yml) for triggers,
weekly scheduling, fork policy and permissions. The reusable workflow declares
only `contents: read`, requires no secrets, disables persisted checkout
credentials, and does not install dependencies or execute target-repository
scripts. Both Python helpers are inline in the reusable workflow and run with
`python3 -I`; they are not loaded from the caller's checkout. The scanner gets a
read-only checkout mount, no Docker socket, no inherited token, and a fresh
runner-owned report directory per run attempt. No GPU is used.

| Input | Default | Contract |
| --- | --- | --- |
| `config` | `p/default` | One or more space-separated Semgrep configs; quote paths with spaces. Each becomes a literal `--config` argument, without shell evaluation. Local paths resolve from `src-dir`. `auto`, registry IDs, URLs and local rule files remain supported by the scanner. |
| `src-dir` | `.` | Existing directory inside the checkout. Absolute paths and symlink/path escapes are rejected. The scan and both reports use this same scope. |
| `fail-on` | `none` | `error` blocks unsuppressed ERROR findings; `warning` blocks WARNING + ERROR; `none` disables **only the finding threshold**. Invalid values and all scanner/config/runtime/report/coverage failures are always red. |
| `runs-on` | `["self-hosted", "Linux", "X64"]` | JSON runner labels evaluated with `fromJSON`. Select only runners accessible to the caller. No runner registration is performed. |
| `timeout-minutes` | `20` | Job timeout; includes image retrieval and scanning. |
| `engine-timeout-seconds` | `30` | Maximum seconds per rule per file (`--timeout`), integer 1–120. Zero/unlimited, fractions and invalid values are rejected before Docker runs. |
| `scan-jobs` | `2` | CPU scanner workers, integer 1–16. |
| `exclude-rules` | *(empty)* | Optional, newline/comma-separated rule ids passed as literal `--exclude-rule` arguments (flag verified inside the pinned image). Each id must match `[a-zA-Z0-9._-]+`; spaces, slashes, shell metacharacters and empty entries (blank lines, CRLF pairs, consecutive/leading/trailing separators) are rejected before Docker runs. Use only for KNOWN-broken registry rules (e.g. `yaml.github-actions.security.curl-eval.curl-eval` re-parsing `run:` blocks as Bash and false-positive on every `${{ }}` expression). This is rule-scoped diagnostic exclusion, not findings suppression: scanner/config/report failures stay red, and excluding every applicable rule still fails the gate (`No rules loaded`). Unknown rule ids are ignored by the scanner without diagnostic, so an unused id is visible only in the scan log, never as a failure. |

**Initial rollout policy (operator decision, 2026-11-18):** report findings
first, then remediate product issues separately. The default remains
`fail-on: none`: findings are visible in the reports and summary, but do not
block scanner installation. Operational failures are always red. Repositories
can explicitly select `error` or `warning` after their findings are triaged.

**Behavior changes:** the default ruleset is explicitly `p/default` rather
than `auto`. The unused `output-format` input has been removed: output is
always SARIF plus JSON. Remove that input from any older caller rather than
expecting it to change output. `config`, `src-dir` and `fail-on` remain
supported. Existing `fail-on: none` callers cannot mask scanner failures.
Initial rollout callers should explicitly use `fail-on: none` and omit
`secrets: inherit`.

The single scan uses Semgrep OSS **1.184.0**, pinned to the same Docker digest as
`m0nklabs/lastsync`. It emits `semgrep.sarif` and `semgrep.json` together, uploaded
as `semgrep-report` (30-day retention). A gate reads **that exact SARIF**, across
all runs, honoring result-level severity before rule defaults and existing
in-source `nosemgrep` suppressions (counted visibly). There is no second scan,
`--error` gate, mutable pip upgrade, or failure-masking step. Strict scanner
diagnostics, missing/malformed reports, unsuccessful invocations, empty rule
sets and zero scanned targets all fail closed, even with `fail-on: none`.

The engine budget is separate from the job timeout: Semgrep 1.184.0 defaults
upstream to 5 seconds per rule per file; this workflow explicitly allows 30
seconds for complex first-party files. A caller can set, for example,
`engine-timeout-seconds: 60` after investigating a timeout. The unchanged
upstream timeout threshold skips a file after 3 timed-out rules. Any remaining
`Timeout` diagnostic still fails both the strict scan and report gate, including
in report-first mode; raising the budget is not a coverage guarantee or an
excuse to suppress diagnostics/exclude source. The job timeout remains the
outer limit for the whole scan.

Coverage is **not** a promise to analyze every language or file. The same-run
JSON must contain scanned targets; zero targets (for example, an unsupported
or fully ignored scope with no applicable rules) is explicitly red, not a clean
scan. Generic/regex rules can count an otherwise unsupported-language file as
scanned; that is not language-specific analysis. In a mixed-language repo, a
scanned file count is not proof that every language was covered. Inspect scanner logs,
`paths.scanned`, errors, ignore rules and applicable OSS rules/parsers before
claiming language coverage. File-size limits and exclusions can reduce coverage.
`--strict` treats scanner warnings as failures. Registry rules are live and may
change independently of the pinned engine; the image digest does not pin
`p/default` or other registry configs. Registry rule licenses are separate from
the OSS engine license.

The host needs Docker, Python 3.9+ and registry connectivity. Org runners do not
automatically serve personal repositories. Do not select GitHub-hosted labels
for private repositories without a separate minutes/billing decision, or install
callers that will queue indefinitely without accessible runners. Untrusted fork
PRs require an isolated runner policy; the example skips them explicitly, not as
successful scans. Never use `pull_request_target` to run this checkout.

Pin rollout callers to the reviewed shared commit and verify in a dedicated
sandbox before activation. Do not create test PRs in production repositories.

Local regression checks (stdlib only; helpers extracted verbatim from YAML).
The same suite also runs automatically via `.github/workflows/tests.yml` on
pull requests to `main` and pushes to `main` (manual dispatch is available too);
fork PRs are skipped explicitly.

```bash
python3 -m unittest discover -s tests -v
# Optional synthetic integration cases using the pinned image, no project code:
SEMGREP_CONTAINER_TESTS=1 python3 -m unittest discover -s tests -v
# If installed:
actionlint .github/workflows/semgrep-ci.yml examples/semgrep.example.yml
```

---

## Per-project omgeving (bij het project)

Project-specifieke tools/omgeving blijven **bij het project** en worden niet
geschaard per runner. Conventie: een bestand `<project>.github-action-runner.env`
in de centrale `env/`-map, maar de *inhoud* wordt toegepast in het project zelf
(bijv. een `env`-blok in de workflow, of door het bestand te sourcen in een
stap).

De `env/`-map bevat:
- `common.github-action-runner.env` — de gedeelde basis die als `.env` in elke
  runner-installatie wordt gelegd.
- `TEMPLATE.github-action-runner.env` — generiek sjabloon om per project te
  kopiëren (venv's, toolchains, GPU, project-variabelen).
- `<project>.github-action-runner.env` — concrete per-project voorbeelden,
  zoals `oelala.github-action-runner.env`.

Voorbeeld: **oelala** (GPU + lokaal venv) zou in zijn workflow zetten:
```yaml
jobs:
  train:
    runs-on: [self-hosted, Linux, gpu]
    steps:
      - uses: actions/checkout@v4
      - name: Train
        env:
          CUDA_VISIBLE_DEVICES: "0"
          PATH: /home/flip/venvs/gpu/bin:${{ runner.os == 'Linux' && env.PATH || env.PATH }}
        run: |
          /home/flip/github-action-runners/bin/gpu-run.sh python train.py ...
```

> Het `gpu`-label staat op **alle** 4 runners, dus een GPU-job kan op elke runner
> landen. Het per-project env-bestand (of workflow-`env`-blok) bepaalt vervolgens
> wát er met de GPU-ability gebeurt.

Geen wildgroei aan runners — alleen project-specificke config wordt per project
meegenomen.

---

## Runner-PATH (belangrijk)

De runner leest het PATH voor job-stappen uit het `.path`-bestand in elke
runner-installatie (`actions-runner-{1..4}/.path`). `config.sh` schrijft daar
standaard alleen `~/.npm-global/bin:...:/usr/bin:/bin` in, waardoor **system-wide
tools in `/usr/local/bin` onzichtbaar zijn** in job-stappen (bv. `gitleaks`,
`go`).

De centrale pool corrigeert dit naar een compleet generiek PATH:

```
/home/flip/.npm-global/bin:/home/linuxbrew/.linuxbrew/bin:/usr/local/go/bin:
/usr/local/bin:/home/flip/.local/bin:/home/flip/.cargo/bin:
/home/flip/.local/share/pnpm:/usr/bin:/bin
```

`deploy/install-services.sh` zet dit PATH automatisch in elke runner.
Als een project een tool heeft die buiten dit PATH staat, voeg die dan toe in
het project (via `env/<project>.github-action-runner.env` of de workflow), niet
door runner-specifieke ad-hoc-installaties.

---

## Installatie / herinstallatie (deploy)

```bash
cd /home/flip/github-action-runners

# 1) runner-bundel in de actie dirs uitpakken (zie "Runner-update" hieronder)
# 2) registreer alle runners + start services:
GH_TOKEN=... ./provision/install-all.sh        # (draait sudo intern)
```

Of handmatig:
```bash
# één runner registreren (org-level, standaard gpu-capabel):
./provision/install-runner.sh 1

# services aanmaken + starten:
sudo ./deploy/install-services.sh
sudo systemctl start actions.runner.m0nklabs.m0nklabs-runner-{1..4}.service
```

Verwijderen:
```bash
sudo ./deploy/uninstall-all.sh
```

### Pool verifiëren — `provision/verify-pool.sh`

Na een rebuild is "de runners staan online" niet genoeg. Op 2026-12-05 kwam de pool
terug met 4/4 org-runners `online` terwijl **geen** ervan het `gpu`-label droeg;
`gpu-ci.yml` scheduled op `runs-on: [self-hosted, Linux, gpu]`, dus al het GPU-werk
zou eindeloos in de wachtrij hebben gestaan terwijl de pool groen meldde. Daarom is
de handmatige checklist uit de post-rebuild runbook nu één commando:

```bash
./provision/verify-pool.sh            # rapport; exit 1 bij een FAIL
./provision/verify-pool.sh --strict   # WARN telt ook als fout; drift nooit
```

Het controleert: gh-scopes (`admin:org`, `workflow`, `repo`), per org-runner **online én
de scheduling-labels `self-hosted`, `Linux`, `gpu`**, de vier units en hun mappen, de personal runners uit het manifest
(geregistreerd + unit actief), de drie user-timers **met een volgende elapse**, en
rapporteert drift tussen de gedocumenteerde `PATH`/GPU-omgeving en wat deze host
werkelijk heeft. Het raakt niets aan; `--strict` is voor CI of een strakke handmatige
check (drift blijft informatief en telt nooit mee). Draai het uit de echte checkout, of
zet `BASE_DIR` als je vanuit een worktree werkt (de runner-mappen zijn gitignored en
staan daar niet).

### Personal (repo-scoped) runners — `provision/install-personal-runners.sh`

Naast de org-pool draait er een set **repo-scoped** runners voor het persoonlijke
account (`m0nk111`): één per repository, in
`/home/flip/github-action-runners-m0nk111/run-<repo>`, met de naam
`m0nk111-<repo>-runner`. Die zijn bewust **niet** `gpu`-gelabeld — dat label hoort
bij de centrale pool (AGENTS.md regel 2) — en hebben daarom ook geen systemd
drop-in.

Ze bestonden alleen als map op deze host, dus een rebuild zou de wetenschap
wegvagen wélke repositories een runner hadden. Daarom staan ze nu in
[`provision/personal-runners.manifest`](provision/personal-runners.manifest) (één
repo per regel; een uitgecommentarieerde regel is een genomen beslissing om die
runner *niet* terug te zetten) en zet dit script ze terug:

```bash
./provision/install-personal-runners.sh                     # rapport, niets doen
./provision/install-personal-runners.sh --apply             # registreer wat ontbreekt
./provision/install-personal-runners.sh --only vllm         # één repository
./provision/install-personal-runners.sh --apply --services  # ... en de units erbij
```

**Draai dit als `flip`, niet met `sudo`.** `gh` leest zijn credentials uit
`~/.config/gh/hosts.yml` van de aanroepende gebruiker; onder `sudo` krijgt `gh`
een root-omgeving zonder die auth, en dan faalt élke registratie-token-aanvraag.
`--services` verhoogt daarom alleen de `svc.sh`-commando's zelf (`sudo -n`, met de
kale `sudo`-regel als fallback).

Droog draaien is de default; een repository die al geregistreerd staat wordt
overgeslagen (tweemaal draaien is ongevaarlijk); een bestaande map wordt nooit
aangeraakt — de runner-bundel moet er eerst zijn uitgepakt. Na `config.sh` zet het
script `.path` op het volledige PATH, om dezelfde reden als
`deploy/install-services.sh`: `config.sh` schrijft een minimaal PATH waarin
`/usr/local/bin` en vrienden ontbreken.

`--services` installeert de units **en start ze** (`svc.sh install` zet de unit
alleen klaar; zonder `start` staan de herstelde runners offline). Het heeft root
nodig en werkt daarom via `sudo -n`; zonder root print het de volledige regel
(`cd <dir> && sudo ./svc.sh install flip && sudo ./svc.sh start`) in plaats van te
doen alsof — inclusief de `start`, want `install` alleen laat de runner offline. Zonder `--apply`
raakt het systemd niet aan, ook niet als sudo zonder wachtwoord werkt — het zegt
alleen wat het zou doen.

---

## Management van de draaiende runners

```bash
# status
sudo systemctl status actions.runner.m0nklabs.m0nklabs-runner-1.service

# logs
journalctl -u actions.runner.m0nklabs.m0nklabs-runner-1.service -f

# herstart
sudo systemctl restart actions.runner.m0nklabs.m0nklabs-runner-1.service
```

Bij GitHub (via `gh CLI`):
```bash
gh api /orgs/m0nklabs/actions/runners --jq '.runners[] | "\(.name) \(.status) \(.version) [\([.labels[].name]|join(","))]"'
```


## Periodieke opruiming (`bin/runner-gc.sh`)

Runners groeien: na elke self-update blijft de **vorige runner-versie** staan
(±683 MB per runner), `_work/_update` houdt de staging van een update bij, en
`_diag` loopt vol worker-logs. Zonder opruimen loopt dat op tot tientallen GB.

```bash
bin/runner-gc.sh                 # dry run: laat zien wat weg zou kunnen
bin/runner-gc.sh --apply         # echt opruimen
bin/runner-gc.sh --apply --tools # óók de tool-cache (kost re-download)
```

**Wat het opruimt, en waarom dat veilig is:**

| Klasse | Wat | Veilig omdat |
|---|---|---|
| oude runner-versies (`bin.*`, `externals.*`) | alles behalve de draaiende versie | `bin`/`externals` zijn symlinks naar de draaiende versie; al het andere is per definitie ongerefereerd. Leeftijdsdrempel 1 dag, zodat een net gestagede update niet sneuvelt. |
| `_work/_update` | staging van een eerdere update | ouder dan 1 dag |
| `_diag/*.log` | worker-logs | ouder dan 3 dagen; het nieuwste logbestand blijft altijd staan |
| `_work/<repo>` | checkouts die een crash/cancel liet liggen | ouder dan 6 uur |
| docker | dangling images + build-cache > 24 u | getagde images blijven staan, ook ongebruikte |

**Harde poort:** per runner wordt eerst de GitHub-API gevraagd (`busy`). Is de
runner bezet, onbekend of faalt de API, dan wordt hij **volledig overgeslagen**.
Samen met de leeftijdsdrempels kan een net gestartte job dus nooit geraakt
worden, ook niet als busy-check en verwijdering elkaar op de hiel zitten.

**Eén uitzondering, en die is bewust:** als de API-call **slaagt** maar de runner
staat niet in de lijst, dan is hij niet geregistreerd — en op een
niet-geregistreerde runner kan geen job lopen. Zo'n map wordt dus niet
overgeslagen maar gewoon gecontroleerd (met dezelfde leeftijdsdrempels). Een
mislukte call blijft `onbekend` en wordt wél overgeslagen: dat verschil is het
verschil tussen een feit en een twijfel.

Staat er ook geen actieve systemd-service achter, dan meldt de pass hem als dode
installatie:

```
run-agent-forge: LET OP — geen systemd-unit én niet geregistreerd: dode installatie; ...
```

De map zelf wordt nooit verwijderd — dat is een operator-beslissing (AGENTS.md
regel 5). De melding maakt hem alleen zichtbaar in plaats van hem elke nacht stil
over te slaan.

**Periodiek:** `deploy/install-gc-timer.sh` installeert een systemd **user**-timer
(geen root nodig: de mappen zijn van `flip`), `Persistent=false`. Terugdraaien:
hetzelfde script met `--uninstall`.

De timer probeert het **drie keer per nacht** (02:17, 04:17 en 06:17 UTC, elk met
een kwartier spreiding) in plaats van één keer. Reden: de opruiming heeft per
runner een busy-poort, en één poging om 04:17 bleek midden in de nachtelijke CI te
vallen — op 2026-12-02 stonden alle vier de org-runners bezet, deed de pass niets
en meldde hij `0B` als succes. Een poging zonder werk kost vier API-calls plus een
scan, dus extra attempts zijn de goedkoopste manier om een vrij venster te raken.

Een pass waarin geen enkele runner vrij was zegt dat nu expliciet:

```
klaar — vrijgemaakt: 0B — 4 runner(s) overgeslagen: bezet
LET OP: geen enkele runner was vrij — deze pass heeft niets opgeruimd; ...
```

Dat is het verschil tussen "niets op te ruimen" en "niets gedaan", wat zonder die
regel niet te zien was.

```bash
./deploy/install-gc-timer.sh
systemctl --user list-timers 'runner-gc*.timer'
./deploy/install-gc-timer.sh --uninstall
```

### Monthly tool-cache pruning (`--tools`)

The nightly pass deliberately leaves `_work/_tool` alone: that is the warm tool
cache (`setup-*` toolchains). Removing it cannot break a job, but the next job
that needs an entry downloads it again.

`deploy/install-gc-timer.sh` therefore also installs `runner-gc-tools.timer`:
**three attempts** on the first of the month (00:47, 02:47 and 06:47 UTC,
`Persistent=false`). It runs the same script with `--tools`, so only entries
older than `TOOL_DAYS` (14) are removed and the same per-runner busy gate
applies. The retries exist for the reason issue [#10] exposed on the nightly
pass: with a single attempt, one busy window costs a whole month. `--no-tools`
installs the nightly timer only; `--uninstall` removes both timers.

[#10]: https://github.com/m0nklabs/github-action-runners/issues/10

Measured on 2026-11-30: **3.8–3.9 GB per org runner (~15.4 GB total)**, but every
entry was fresh that day (`CodeQL/2.27.6`, `Python/3.12.16`, `Python/3.14.10`,
all mtime 2026-11-30), so a 14-day prune reclaimed **0 B** at that moment. That
is the point: the cache is live working data, not accumulating garbage. The
timer is preventive — it removes a superseded toolchain version once it has been
unused for 14 days, instead of letting old versions pile up forever.

Trade-off, stated plainly: after a prune the first job that needs a pruned
toolchain is slower (re-download); the disk wins whatever was stale. The 14-day
threshold keeps anything recently used out of scope, and the busy gate keeps
running jobs out of scope entirely.

### Garbage collection on the GitHub side (`bin/run-gc.sh`)

`bin/runner-gc.sh` keeps this host clean; it does nothing about the GitHub side.
Completed workflow runs carry logs, artifacts carry blob storage, both count
toward the org quota and both slow down every `/actions` listing.

Measured 2026-12-01 across the 40 non-archived `m0nklabs` repos: **≥14 239 runs
older than 14 days** and **2 645 artifacts**. That run count is a lower bound —
the per-repo total for a *filtered* listing truncates at 2 500 (see below) and
four repos sat exactly on that cap.

```bash
bin/run-gc.sh                          # dry run over the whole org
bin/run-gc.sh --apply                  # actually clean up (bounded)
bin/run-gc.sh --repo m0nklabs/oelala   # a single repo
bin/run-gc.sh --days 30 --keep-last 5  # stricter
```

**What it removes, and why that is safe:**

| Class | What | Safe because |
|---|---|---|
| artifacts | every artifact **of a run that is being deleted**, whatever its own timestamp | eligibility comes from the owning run, not from artifact age: a re-run can attach fresh artifacts to an old run and deleting that run destroys them anyway. A run's artifacts are deleted immediately before that run, so a rerun cannot attach anything unknown in between. Artifacts of a kept run stay with it, so keep-last protects the whole history; artifacts whose run no longer resolves are left to GitHub |
| runs | `completed` runs before the cutoff, beyond the newest 20 per workflow | two independent gates: a run must be old **and** outside its workflow's keep-last window; `queued`/`in_progress`/`waiting`/`requested` are never touched |

**The keep-last gate is per workflow, not per repo.** It keeps the newest 20 runs
of *each* workflow, so a low-volume workflow never loses its whole history
because a chatty one dominates the repo total. A kept run keeps its artifacts
too — retention means the whole run, not just its logs.

**Scope is enforced, not assumed.** Before a single delete, every resolved repo
(and `ORG`/`PERSONAL`) is checked against a fixed owner allowlist: `m0nklabs`,
plus `m0nk111` only with `--personal`. A foreign `--repo`, a redirected `ORG`, or
an `ORG` override exits `2` without touching anything.

**Two API facts this is built around** (measured 2026-12-01):

- A *filtered* listing (`/actions/runs?created=<date>`) silently truncates at
  2 500: `total_count` reports 2500 and the page past it is empty, even for a
  repo with 6 560 runs. The script therefore pages unfiltered, newest first, and
  filters client-side.
- Offset pagination must not be mutated while paging: deleting an artifact
  shifts the remaining ones onto earlier pages, so later pages silently skip
  records. The artifact inventory is collected in full before the first delete.
  For the same reason runs are deduplicated by id — a run pushed across a page
  boundary by a concurrent insert would otherwise be counted twice and push a
  protected run out of its keep-last window.

Deleting a run also removes its artifacts, but only asynchronously: seconds
later they are still listed, with `workflow_run.id` already nulled. That is why
the artifacts of a doomed run are removed explicitly first, keeping the byte
accounting truthful.

**Failing closed.** A *failed* run or artifact listing, an artifact inventory
that hits the page cap, or a repository discovery failure marks the pass red and
skips that repository instead of deleting from a half picture — so a broken night
is visible in the journal and in the unit's exit status, never a quiet success.

A capped **run** list is handled differently, deliberately: it is a clean prefix
of a newest-first sequence, so candidates found in it are genuinely eligible.
Those are cleaned, the pass is labelled `PARTIAL`, and the next night continues
from there. Failing closed instead would leave a >30k-run repository uncleaned
and red every single night — an alarm that trains everyone to ignore alarms.

The token's `workflow` scope is verified before any work starts, because listing
runs succeeds without it: a missing scope would otherwise only appear as a `403`
halfway through a pass.

**Bounded and resumable, on purpose.** Every delete is one core API call against
a 5 000/hour budget, so a single pass cannot clear a 14k backlog. `--max-deletes`
(default 1000) bounds a pass, the script reports how many candidates are left,
and the next night continues where this one stopped. Repos are handled in
listing order; use `--repo` to target a specific one.

The budget is 1000 rather than 1500 because exact accounting costs calls: each
deletion may spend a status revalidation, an artifact-inventory check before the
run delete, and the delete itself — three calls. 3 × 1000 plus the listing stays
comfortably inside the 5 000/hour allowance; a larger pass would trip it, which
is precisely the failure mode a bound exists to prevent.

A dry run stops *collecting* at that same budget, so the largest repos report a
floor rather than a total — it prints a `NOTE` line when that happens. Raise
`--max-deletes` for a full count.

**Bytes:** artifact sizes are summed exactly. The API exposes no log size for a
run, so runs are reported as counts only — no invented bytes.

**Periodic — reporting only, never deleting.** `deploy/install-run-gc-timer.sh`
installs `run-gc.timer`, a systemd **user** timer (nightly
`OnCalendar=*-*-* 05:07:00 UTC`, 30-minute spread, `Persistent=false`),
deliberately after the 04:17 runner pass and the monthly tool-cache pass. The
timezone is stated explicitly because a bare `OnCalendar` is *local* time — on a
non-UTC host the pass would drift ahead of the runner GC. `--uninstall` removes it.

The unit runs the script **without `--apply`**: every night it writes what it
would remove to the journal, and nothing is deleted. Deleting stays one
deliberate act (`--apply`) by whoever reads that line — the run history of
repositories is not something to throw away unattended, however conservative the
gates are.

```bash
./deploy/install-run-gc-timer.sh
systemctl --user list-timers 'run-gc*.timer'
./deploy/install-run-gc-timer.sh --uninstall
```

Measured on this repo on 2026-12-01: the dry run found 37 of 91 runs removable at
the default thresholds, `--apply` deleted exactly those 37 (91 → 54), and a
second pass found 0 — which is the idempotency check.

---

## Runner-update (naar een nieuwere actions/runner-versie)

```bash
cd /home/flip/github-action-runners
VER=2.336.0   # pas aan naar de nieuwste release
curl -sSL -o actions-runner-linux-x64-${VER}.tar.gz \
  https://github.com/actions/runner/releases/download/v${VER}/actions-runner-linux-x64-${VER}.tar.gz

# verifieer checksum tegen de release-notes van actions/runner
sha256sum actions-runner-linux-x64-${VER}.tar.gz

for i in 1 2 3 4; do
  sudo systemctl stop actions.runner.m0nklabs.m0nklabs-runner-${i}.service
  rm -rf actions-runner-${i}/_work/.runner  # werk dir magistral
  tar xzf actions-runner-linux-x64-${VER}.tar.gz -C actions-runner-${i}
  # .env en .path opnieuw naar deze map kopiëren (ze worden overschreven door de cleanup)
  cp env/common.github-action-runner.env actions-runner-${i}/.env
  sudo systemctl start actions.runner.m0nklabs.m0nklabs-runner-${i}.service
done
```

> Na een herinstallatie in dezelfde map moet de runner opnieuw geregistreerd
> worden (config verwijderd). Gebruik dan `./provision/install-runner.sh`.

---

## Voorwaarden / vereisten

- `gh` CLI geauthenticeerd met een token met `admin:org` scope
  (bewaar het token veilig lokaal, niet in deze repo).
- `sudo`-rechten (wachtwoordloos) om systemd-units te installeren.
- Toegang tot `/home/flip` voor de runner-werkdirs.

## Achtergrond / migratie

Voorheen stonden runners verspreid over project-specifieke `scratch/`-bomen
(org-runners + een repo-runner `oelala-gpu` en een nu verwijderde
`oelala-storage-runner`). Deze centrale pool vervangt die: **4 org-level
runners, één plek, één naamgevingsconventie, GPU optioneel per runner.**

---

## PR-Piet op m0nklabs en m0nk111 (2026-08-27)

Alle **49** repos (27 m0nklabs + 22 m0nk111) draaien PR-Piet via
`m0nklabs/pr-piet/.github/workflows/reusable-pr-piet.yml@main` met
`single_call_review: true` (1 modelcall voor review + suggesties via de
pr-agent fork `m0nklabs/pr-agent`).

- **m0nklabs-repos:** draaien op deze org-pool (runners + org-secret
  `GUARDIAN_API_KEY`, visibility=all).
- **m0nk111-repos:** draaien op de repo-level runners in
  `/home/flip/github-action-runners-m0nk111/` met per-repo secret
  `GUARDIAN_API_KEY` (zelfde pr-piet key).
