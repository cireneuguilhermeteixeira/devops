#!/usr/bin/env bash
set -euo pipefail

# =========================
# Config (override by ENV)
# =========================
REMOTE="${REMOTE:-origin2}"       # default requested by you
BASE="${BASE:-master}"            # default requested by you
FIX="ci-fix/local"

OLLAMA_HOST="${OLLAMA_HOST:-http://localhost:11434}"
OLLAMA_MODEL="${OLLAMA_MODEL:-deepseek-coder}"
TEMPERATURE="${TEMPERATURE:-0}"

RUN_LINT_FIX="${RUN_LINT_FIX:-0}"  # keep off by default; LLM should propose the fix
RUN_FORMAT="${RUN_FORMAT:-0}"

MAX_FILE_BYTES="${MAX_FILE_BYTES:-60000}"   # cap per file in context
MAX_TOTAL_FILES="${MAX_TOTAL_FILES:-60}"    # hard cap to avoid token blow-up

STASH="${STASH:-0}"  # if 1, auto-stash dirty working tree

# =========================
# Helpers
# =========================
log() { printf "\n[%s] %s\n" "$(date -u +%H:%M:%S)" "$*"; }

need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing dependency: $1"; exit 1; }; }

spinner() {
  # usage: spinner PID "Message..."
  local pid="$1"; shift
  local msg="$*"
  local sp='|/-\'
  local i=0
  printf "%s " "$msg"
  while kill -0 "$pid" 2>/dev/null; do
    i=$(( (i+1) %4 ))
    printf "\r%s %s" "$msg" "${sp:$i:1}"
    sleep 0.2
  done
  printf "\r%s ✓\n" "$msg"
}

commits_ahead() {
  # number of commits on HEAD not in $REMOTE/$BASE (0 if ref missing)
  if git rev-parse --verify "$REMOTE/$BASE" >/dev/null 2>&1; then
    git rev-list --left-right --count "$REMOTE/$BASE"...HEAD | awk '{print $2}'
  else
    echo 0
  fi
}

# =========================
# Preflight
# =========================
need git; need jq; need curl; need gh; need npm
test -d .git || { echo "Run from repository root (where .git lives)."; exit 1; }

log "Fetching from remote: $REMOTE"
git fetch "$REMOTE" --prune || { echo "Remote '$REMOTE' not found."; exit 1; }

# If base branch doesn't exist remotely, try to detect automatically
if ! git ls-remote --heads "$REMOTE" "$BASE" | grep -q .; then
  DETECTED="$(git ls-remote --symref "$REMOTE" HEAD | awk '/^ref:/ { sub("refs/heads/","",$2); print $2; exit }')"
  if [ -n "$DETECTED" ]; then BASE="$DETECTED"; fi
fi
log "Using base branch: $BASE"

# Parse owner/repo for gh --repo (supports https and ssh remotes)
REMOTE_URL="$(git config --get remote.$REMOTE.url)"
if [[ "$REMOTE_URL" =~ ^https?://([^/]+)/([^/]+)/([^/.]+)(\.git)?$ ]]; then
  GH_REPO="${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
elif [[ "$REMOTE_URL" =~ ^git@([^:]+):([^/]+)/([^/.]+)(\.git)?$ ]]; then
  GH_REPO="${BASH_REMATCH[2]}/${BASH_REMATCH[3]}"
else
  echo "Cannot parse remote URL: $REMOTE_URL"; exit 1
fi
log "GitHub repo resolved: $GH_REPO"

# Require clean working tree (or auto-stash)
if ! git diff --quiet || ! git diff --cached --quiet; then
  if [ "$STASH" = "1" ]; then
    log "Working tree dirty; auto-stashing (STASH=1)"
    git stash push -u -m "ci-local.sh auto-stash" >/dev/null
  else
    echo "Working tree has uncommitted changes. Commit/stash or run STASH=1 ./ci-local.sh"; exit 1
  fi
fi

# =========================
# Create working branch
# =========================
log "Creating fix branch: $FIX from $REMOTE/$BASE"
git checkout -B "$FIX"

# =========================
# Install deps
# =========================
log "Installing dependencies (npm ci)"
cd deployment-system/app/backend/
npm ci

# Optional basic artifacts path
mkdir -p .jenkins/ctx .jenkins/files

# =========================
# FIRST TEST RUN (gate for PR)
# =========================
log "Running tests (first pass, JSON + JUnit)"
TEST_STATUS=0
( JUNIT=1 npx jest --json --outputFile .jenkins/jest.json --testLocationInResults --runInBand | tee build.log ) || TEST_STATUS=$?

cp -f build.log .jenkins/ctx/ 2>/dev/null || true
cp -f .jenkins/jest.json .jenkins/ctx/ 2>/dev/null || true
find . \( -name "junit*.xml" -o -name "junit.xml" -o -path "./test-results/*.xml" \) -type f \
  | head -n 20 | xargs -I{} cp {} .jenkins/ctx/ 2>/dev/null || true

if [ "$TEST_STATUS" -eq 0 ]; then
  log "✅ Tests PASSED on first run — per your policy, NO PR will be created."
  exit 0
fi

log "❌ Tests FAILED — proceeding to collect context and request LLM patch."

# =========================
# (Optional) Cheap heuristics (off by default)
# =========================
if [ "$RUN_LINT_FIX" = "1" ]; then
  log "Running ESLint --fix (heuristic)"
  npm run lint -- --fix || true
fi
if [ "$RUN_FORMAT" = "1" ]; then
  log "Running formatter (heuristic)"
  npm run format || true
fi
# DO NOT retest here; we want the LLM path to fix the failure in code.

# =========================
# Collect relevant files for context
# =========================
declare -A SEEN
CTX_COUNT=0
: > .jenkins/files/_list.txt

add_file() {
  local f="$1"
  if [ ! -f "$f" ]; then return 0; fi
  local key; key="$(realpath --relative-to=. "$f" 2>/dev/null || echo "$f")"
  if [ -n "${SEEN[$key]:-}" ]; then return 0; fi
  if [ "$CTX_COUNT" -ge "$MAX_TOTAL_FILES" ]; then return 0; fi
  SEEN[$key]=1
  CTX_COUNT=$((CTX_COUNT+1))
  # Copy capped version to .jenkins/files keeping path-friendly name
  local out=".jenkins/files/$(echo "$key" | tr '/' '__')"
  head -c "$MAX_FILE_BYTES" "$f" > "$out"
  echo "$key" >> .jenkins/files/_list.txt
  log "Context +file: $key (capped ${MAX_FILE_BYTES} bytes)"
}

# 1) Failing test files
FAIL_TESTS=$(jq -r '.testResults[] | select(.status=="failed") | .name' .jenkins/jest.json | sort -u)
for f in $FAIL_TESTS; do add_file "$f"; done

# 2) Files mentioned in failure messages (stack traces → project files)
jq -r '
  .testResults[] | select(.status=="failed") |
  (.message // "") + "\n" +
  ([.assertionResults[]?.failureMessages[]?] | join("\n"))
' .jenkins/jest.json \
  | LC_ALL=C grep -Eo '([[:alnum:]_.\/-]+)\.(ts|tsx|js|jsx|mjs|cjs)' \
  | sed 's#^\./##' | sort -u \
  | while read -r p; do
      [ -f "$p" ] && add_file "$p"
    done

# 3) Relative imports from failing tests
for tf in $FAIL_TESTS; do
  LC_ALL=C grep -Eo "from[[:space:]]+['\"][.]{1,2}/[^'\"]+['\"]|require\([[:space:]]*['\"][.]{1,2}/[^'\"]+['\"][[:space:]]*\)" "$tf" 2>/dev/null \
    | sed -E "s/.*from[[:space:]]+['\"]([^'\"]+)['\"].*/\1/; s/.*require\([[:space:]]*['\"]([^'\"]+)['\"][[:space:]]*\).*/\1/" \
    | sort -u \
    | while read -r rel; do
        d="$(dirname "$tf")"
        for ext in ts tsx js jsx mjs cjs; do
          cand="$d/$rel.$ext"
          idx="$d/$rel/index.$ext"
          if [ -f "$cand" ]; then add_file "$cand"; break; fi
          if [ -f "$idx" ]; then add_file "$idx"; break; fi
        done
      done
done

# 4) Non-relative imports (TS path aliases, baseUrl). Resolve via tsconfig.json if present.
if [ -f tsconfig.json ]; then
  log "Resolving non-relative imports via tsconfig.json"
  for tf in $FAIL_TESTS; do
    # capture 'from "x"' and require("x") that do NOT start with '.' or '/'
    LC_ALL=C grep -Eo "from[[:space:]]+['\"][^./][^'\"]*['\"]|require\([[:space:]]*['\"][^./][^'\"]*['\"][[:space:]]*\)" "$tf" 2>/dev/null \
      | sed -E "s/.*from[[:space:]]+['\"]([^'\"]+)['\"].*/\1/; s/.*require\([[:space:]]*['\"]([^'\"]+)['\"][[:space:]]*\).*/\1/" \
      | sort -u \
      | while read -r spec; do
          node -e '
            const fs=require("fs"), path=require("path");
            const spec=process.argv[2];
            const exts=[".ts",".tsx",".js",".jsx",".mjs",".cjs"];
            let baseDir=process.cwd(), baseUrl=".", paths={};
            try {
              const ts=JSON.parse(fs.readFileSync("tsconfig.json","utf8"));
              const co=ts.compilerOptions||{};
              baseUrl=co.baseUrl||".";
              paths=co.paths||{};
            } catch(_){}
            function fromPaths(spec){
              const out=[];
              for (const [k,arr] of Object.entries(paths)) {
                const star=k.indexOf("*");
                if (star>=0){
                  const pre=k.slice(0,star), suf=k.slice(star+1);
                  if (spec.startsWith(pre) && spec.endsWith(suf)){
                    const mid=spec.slice(pre.length, spec.length - suf.length);
                    for (const ptn of arr) out.push(path.resolve(baseDir, baseUrl, ptn.replace("*", mid)));
                  }
                } else if (spec===k) {
                  for (const ptn of arr) out.push(path.resolve(baseDir, baseUrl, ptn));
                }
              }
              return out;
            }
            let cands=fromPaths(spec);
            if (cands.length===0) cands.push(path.resolve(baseDir, baseUrl, spec));
            const found=new Set();
            for (const c of cands){
              if (fs.existsSync(c) && fs.statSync(c).isFile()) found.add(c);
              for (const e of exts){
                const f=c+e; if (fs.existsSync(f) && fs.statSync(f).isFile()) found.add(f);
                const idx=path.join(c, "index"+e); if (fs.existsSync(idx) && fs.statSync(idx).isFile()) found.add(idx);
              }
            }
            for (const f of found) console.log(path.relative(baseDir, f));
          ' "$spec" \
          | while read -r resolved; do [ -f "$resolved" ] && add_file "$resolved"; done
        done
  done
else
  log "No tsconfig.json found; skipping alias resolution."
fi

# 5) Recently edited files vs base (helpful when you just broke the test)
if git rev-parse --verify "$REMOTE/$BASE" >/dev/null 2>&1; then
  git diff --name-only "$REMOTE/$BASE"...HEAD \
    | LC_ALL=C grep -E '\.(ts|tsx|js|jsx|mjs|cjs)$' \
    | head -n 50 \
    | while read -r f; do add_file "$f"; done
fi

log "Collected $CTX_COUNT files for LLM context."

# =========================
# Build CONTEXT.md
# =========================
log "Assembling CONTEXT.md"
{
  echo "# CONTEXT"
  echo
  echo "## Failing test suites (Jest)"
  jq -r '.testResults[] | select(.status=="failed") | "- " + .name' .jenkins/jest.json
  echo
  echo "## Failed test names"
  jq -r '.testResults[] | select(.status=="failed") | .assertionResults[]? | select(.status=="failed") | "- " + (.fullName // .title)' .jenkins/jest.json
  echo
  echo "## Message (truncated)"
  jq -r '.testResults[] | select(.status=="failed") | (.message // "")' .jenkins/jest.json | head -n 160
  echo
  echo "## build.log (last 240 lines)"
  echo '```'
  tail -n 240 build.log || true
  echo '```'
  echo
  echo "## Included files ($CTX_COUNT / max=$MAX_TOTAL_FILES)"
  cat .jenkins/files/_list.txt 2>/dev/null || true
  echo
  for f in $(cat .jenkins/files/_list.txt 2>/dev/null || true); do
    echo "### FILE: $f"
    echo '```'
    cat ".jenkins/files/$(echo "$f" | tr '/' '__')" || true
    echo '```'
    echo
  done
} > .jenkins/CONTEXT.md

# =========================
# LLM prompt (revised)
# =========================
log "Preparing LLM request (DeepSeek-Coder @ $OLLAMA_HOST)"
REQ=$(jq -n \
  --arg model "$OLLAMA_MODEL" \
  --arg prompt "
You are a senior Node.js/TypeScript CI agent acting like a code copilot.
Your job is to FIX the failing unit tests by editing the smallest set of files.
You MUST read the failing TEST FILES and their IMPORTED modules (provided below), plus files referenced by the stacktrace.

STRICT OUTPUT CONTRACT:
1) Start with a short \"ROOT CAUSE\" section (3–6 bullet points).
2) Then output ONLY a VALID unified diff (patch) starting with lines 'diff --git ...' for EVERY file you change.
   - Do not include commentary inside the diff.
   - Keep changes minimal and idiomatic; preserve formatting (assume Prettier/ESLint).
   - Only modify files that appear under 'Included files' in the context below.
3) After the diff, include a 'VERIFY' section with exact local commands to run to confirm the fix (e.g., 'npm ci', 'npm test').

CONTEXT (truncated):
$(cat .jenkins/CONTEXT.md)
" \
  --argjson options "{\"temperature\": $TEMPERATURE, \"num_ctx\": 16384, \"top_p\": 0.9}" \
  '{model: $model, prompt: $prompt, options: $options, stream: false}' \
)
echo "$REQ" > .jenkins/prompt_req.json

# =========================
# Call Ollama (with spinner) → llm_report.md
# =========================
log "Calling LLM (this may take a while)"
( curl -sS -X POST "$OLLAMA_HOST/api/generate" \
    -H "Content-Type: application/json" \
    -d @.jenkins/prompt_req.json \
    | jq -r ".response" > .jenkins/llm_report.md ) &
CURL_PID=$!
spinner "$CURL_PID" "⏳ Waiting LLM response"
wait "$CURL_PID" || echo "(LLM request failed)" > .jenkins/llm_report.md

log "LLM response captured to .jenkins/llm_report.md"
head -n 40 .jenkins/llm_report.md || true

# =========================
# Extract patch & apply
# =========================
log "Extracting unified diff from LLM response"
awk '/^diff --git /{flag=1} flag{print}' .jenkins/llm_report.md > .jenkins/llm_patch.diff || true

PATCH_APPLIED=0
if [ -s ".jenkins/llm_patch.diff" ]; then
  log "Applying LLM patch (best-effort: git apply --index --reject)"
  set +e
  git apply --index --reject .jenkins/llm_patch.diff
  APPLY_STATUS=$?
  set -e
  if [ $APPLY_STATUS -eq 0 ] && ! git diff --cached --quiet; then
    git commit -m "ci(local): LLM-suggested patch to fix failing tests"
    PATCH_APPLIED=1
    log "Patch applied and committed."
  else
    log "Patch did not apply cleanly (status=$APPLY_STATUS) or nothing staged."
  fi
else
  log "LLM did not produce a unified diff."
fi

# =========================
# Re-test if we applied a patch
# =========================
RETEST_STATUS=1
if [ "$PATCH_APPLIED" -eq 1 ]; then
  log "Re-running tests after patch"
  ( JUNIT=1 npx jest --json --outputFile .jenkins/jest.after.json --testLocationInResults --runInBand | tee -a build.log ) || RETEST_STATUS=$?
  cp -f .jenkins/jest.after.json .jenkins/ctx/ 2>/dev/null || true
  log "Re-test exit code: $RETEST_STATUS"
fi

# =========================
# Push & create PR (ONLY if there are commits)
# =========================
AHEAD="$(commits_ahead)"
log "Commits ahead of $REMOTE/$BASE: $AHEAD"

if [ "$AHEAD" -gt 0 ]; then
  log "Pushing branch $FIX to $REMOTE"
  git push -u "$REMOTE" "$FIX"

  # ensure label exists (ignore errors if already there)
  set +e
  gh label create "ci:auto-fix" --color "BFDADC" --description "Auto-fix created by CI agent" --repo "$GH_REPO" 2>/dev/null
  set -e

  # Build PR body
  {
    echo "# Local CI — Failing Tests Report"
    echo
    echo "Branch: $FIX (base: $BASE)"
    echo
    echo "## LLM Analysis (first 120 lines)"
    sed -n '1,120p' .jenkins/llm_report.md
    echo
    if [ -s ".jenkins/llm_patch.diff" ]; then
      echo "## Suggested patch (excerpt)"
      echo "\\\`\\\`\\\`diff"
      sed -n '1,400p' .jenkins/llm_patch.diff
      echo "\\\`\\\`\\\`"
    fi
    echo
    echo "## Verification"
    if [ "$PATCH_APPLIED" -eq 1 ]; then
      if [ "$RETEST_STATUS" -eq 0 ]; then
        echo "- Patch applied and tests now PASS locally."
      else
        echo "- Patch applied but tests STILL FAIL locally."
      fi
    else
      echo "- No patch applied (model did not produce a valid diff)."
    fi
    echo
    echo "## Included files"
    cat .jenkins/files/_list.txt 2>/dev/null || true
  } > .jenkins/last_fix_report.md

  TITLE_PASS="Local CI: tests fixed (LLM-assisted)"
  TITLE_FAIL="Local CI: failing tests (LLM report/patch)"
  if [ "$PATCH_APPLIED" -eq 1 ] && [ "$RETEST_STATUS" -eq 0 ]; then
    log "Opening PR (normal)"
    gh pr create --repo "$GH_REPO" --base "$BASE" --head "$FIX" \
      --title "$TITLE_PASS" \
      --body-file .jenkins/last_fix_report.md \
      --label "ci:auto-fix" --draft=false
  else
    log "Opening PR (draft)"
    gh pr create --repo "$GH_REPO" --base "$BASE" --head "$FIX" \
      --title "$TITLE_FAIL" \
      --body-file .jenkins/last_fix_report.md \
      --label "ci:auto-fix" --draft=true
  fi
else
  log "No commits produced — NOT opening PR. See .jenkins/llm_report.md for the model output."
fi

log "Done."
