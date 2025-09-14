#!/usr/bin/env bash
set -euo pipefail

# ===== Config (override via env) =====
BASE="${BASE:-main}"
FIX="ci-fix/local-$(date +%s)"
OLLAMA_HOST="${OLLAMA_HOST:-http://localhost:11434}"
OLLAMA_MODEL="${OLLAMA_MODEL:-deepseek-coder}"
RUN_LINT_FIX="${RUN_LINT_FIX:-1}"
RUN_FORMAT="${RUN_FORMAT:-1}"

# ===== Preflight checks =====
need() { command -v "$1" >/dev/null 2>&1 || { echo "Missing dependency: $1"; exit 1; }; }
need git; need jq; need curl; need gh; need npm

# Ensure we are at repo root
test -d .git || { echo "Run this from your repository root (where .git lives)."; exit 1; }

# Detect and show origin2
REPO_URL="$(git remote get-url origin2)"
echo "Using origin2: $REPO_URL"

# Create working branch from BASE
git fetch origin2
git checkout -B "$FIX" "origin2/$BASE" || git checkout -B "$FIX"

# Install deps

cd deployment-system/app/backend/
npm ci

# Optional: capture lint JSON for the report, then cheap heuristics
# ( npm run lint -- -f json -o lint.json ) || true
# if [ "$RUN_LINT_FIX" = "1" ]; then npm run lint -- --fix || true; fi
# if [ "$RUN_FORMAT" = "1" ]; then npm run format || true; fi

# Run tests with JUnit enabled (make sure your runner outputs ./junit.xml)
TEST_STATUS=0
JUNIT=1 npm run test:ci | tee build.log || TEST_STATUS=$?

# Collect context for the report
mkdir -p .jenkins/ctx
cp -f build.log .jenkins/ctx/ 2>/dev/null || truef
cp -f lint.json .jenkins/ctx/ 2>/dev/null || true
find . \( -name "junit*.xml" -o -name "junit.xml" -o -path "./*.xml" \) -type f \
  | head -n 20 | xargs -I{} cp {} .jenkins/ctx/ 2>/dev/null || true

if [ "$TEST_STATUS" -eq 0 ]; then
  echo "Tests passed after heuristics."
  if ! git diff --quiet; then
    git add -A
    git commit -m "ci(local): auto-fix (lint/format)"
    git push -u origin2 "$FIX"
    {
      echo "Local CI auto-fix (lint/format) made tests pass."
      echo
      echo "Files were adjusted automatically by linters/formatters."
    } > .jenkins/last_fix_report.md
    gh pr create --base "$BASE" --head "$FIX" \
      --title "Local CI auto-fix" \
      --body-file .jenkins/last_fix_report.md \
      --label "ci:auto-fix" --draft=false
  else
    echo "No changes to commit; not opening PR."
  fi
  exit 0
fi

echo "Tests still failing. Asking LLM at $OLLAMA_HOST ..."
CONTEXT="$(
  { echo "BUILD LOG:"; sed -n '1,2000p' build.log 2>/dev/null || true; \
    echo; echo "LINT JSON:"; head -c 120000 lint.json 2>/dev/null || true; } | sed 's/\"/'"'"'/g'
)"

# Seed request JSON and fill with jq
cat > .jenkins/prompt.json <<'JSON'
{
  "model": "",
  "prompt": "",
  "stream": false
}
JSON

jq -c --arg model "$OLLAMA_MODEL" --arg p "You are a CI agent for a Node.js project. Based on the logs below:
1) Explain the root cause.
2) List EXACT filenames and BEFORE/AFTER code snippets to change.
3) Provide a valid unified diff patch (lines starting with 'diff --git') ONLY if highly confident; otherwise leave the patch section empty.
4) Include local reproduction steps (npm ci; build/test commands).

Logs and context:
$CONTEXT
" '.model=$model | .prompt=$p' .jenkins/prompt.json > .jenkins/prompt_req.json

# Call Ollama
curl -sS -X POST "$OLLAMA_HOST/api/generate" \
  -H "Content-Type: application/json" \
  -d @.jenkins/prompt_req.json \
  | jq -r '.response' > .jenkins/llm_report.md || echo "(LLM request failed)" > .jenkins/llm_report.md

# Extract unified diff, if any, and try to apply
awk '/^diff --git /{flag=1} flag{print}' .jenkins/llm_report.md > .jenkins/llm_patch.diff || true
PATCH_APPLIED=0
if [ -s ".jenkins/llm_patch.diff" ]; then
  echo "Applying LLM patch (best-effort)..."
  set +e
  git apply --index --reject .jenkins/llm_patch.diff
  APPLY_STATUS=$?
  set -e
  if [ $APPLY_STATUS -eq 0 ] && ! git diff --cached --quiet; then
    git commit -m "ci(local): LLM-suggested patch"
    PATCH_APPLIED=1
  fi
fi

git push -u origin2 "$FIX"

# Build PR body
{
  echo "# Local CI Failure Report"
  echo
  echo "Branch: $FIX (base: $BASE)"
  echo
  echo "## LLM Analysis"
  cat .jenkins/llm_report.md
  echo
  echo "## Artifacts"
  for f in .jenkins/ctx/* 2>/dev/null; do echo "- \`$f\`"; done
  if [ -s ".jenkins/llm_patch.diff" ]; then
    echo
    echo "## Suggested patch (excerpt)"
    echo "\\\`\\\`\\\`diff"
    sed -n '1,400p' .jenkins/llm_patch.diff
    echo "\\\`\\\`\\\`"
  fi
} > .jenkins/last_fix_report.md

# Open PR: draft if no patch applied, normal otherwise
if [ "$PATCH_APPLIED" -eq 1 ]; then
  gh pr create --base "$BASE" --head "$FIX" \
    --title "Local CI auto-fix (LLM-assisted)" \
    --body-file .jenkins/last_fix_report.md \
    --label "ci:auto-fix" --draft=false
else
  gh pr create --base "$BASE" --head "$FIX" \
    --title "Local CI investigation (LLM report)" \
    --body-file .jenkins/last_fix_report.md \
    --label "ci:auto-fix" --draft=true
fi
