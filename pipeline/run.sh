#!/usr/bin/env bash
# =============================================================================
# pipeline/run.sh — 4-agent Claude Code pipeline orchestrator
# Usage: ./run.sh "your task description" [/path/to/project]
# =============================================================================

set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────────
MAX_REVIEW_RETRIES=3
PIPELINE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SHARED_DIR="$PIPELINE_DIR/shared"
LOG_DIR="$PIPELINE_DIR/logs"
TIMESTAMP=$(date +"%Y%m%d_%H%M%S")
LOG_FILE="$LOG_DIR/run_$TIMESTAMP.log"

# Colors
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# ── Helpers ───────────────────────────────────────────────────────────────────
log()   { echo -e "$1" | tee -a "$LOG_FILE"; }
step()  { log "\n${BOLD}${BLUE}▶ $1${NC}"; }
ok()    { log "${GREEN}✓ $1${NC}"; }
warn()  { log "${YELLOW}⚠ $1${NC}"; }
fail()  { log "${RED}✗ $1${NC}"; exit 1; }

# ── Validate input ────────────────────────────────────────────────────────────
if [[ $# -lt 1 ]]; then
  echo "Usage: $0 \"task description\" [/path/to/project]"
  exit 1
fi

TASK="$1"
PROJECT_DIR="${2:-}"

# ── Setup ─────────────────────────────────────────────────────────────────────
mkdir -p "$SHARED_DIR" "$LOG_DIR"
rm -f "$SHARED_DIR"/*.md   # Clean previous run artifacts

log "${BOLD}${CYAN}"
log "╔══════════════════════════════════════════╗"
log "║        Claude Code Agent Pipeline        ║"
log "╚══════════════════════════════════════════╝${NC}"
log "Task:    $TASK"
log "Project: ${PROJECT_DIR:-none}"
log "Log:     $LOG_FILE"
log "Started: $(date)"

# ── Check claude is available ─────────────────────────────────────────────────
if ! command -v claude &>/dev/null; then
  fail "claude CLI not found. Install it with: npm install -g @anthropic-ai/claude-code"
fi

# ── Helper: run an agent ──────────────────────────────────────────────────────
run_agent() {
  local agent_name="$1"
  local agent_dir="$PIPELINE_DIR/$agent_name"
  local prompt="$2"

  log "\n${CYAN}  Running $agent_name agent...${NC}"

  # Read the agent's CLAUDE.md as its system prompt (--system-prompt takes an inline string)
  local system_prompt
  system_prompt="$(cat "$agent_dir/CLAUDE.md")"

  # Run from PROJECT_DIR if provided so agent can read project files directly,
  # otherwise run from PIPELINE_DIR
  local run_dir="${PROJECT_DIR:-$PIPELINE_DIR}"

  # Run and capture output
  local output
  output=$(
    cd "$run_dir"
    claude -p "$prompt" \
      --system-prompt "$system_prompt" \
      --allowedTools "Read,Write,Edit,Bash" \
      --output-format json \
      2>>"$LOG_FILE"
  ) || {
    fail "$agent_name agent failed. Check $LOG_FILE for details."
  }

  # Log raw output
  echo "$output" >> "$LOG_FILE"
  ok "$agent_name agent finished"
}

# ── Stage 1: Architect ────────────────────────────────────────────────────────
step "Stage 1/4 — Architect"

ARCHITECT_PROMPT="Task: $TASK

Your job: analyze the task above, read any existing project files in the current directory if relevant, then write a detailed plan.

Write the plan to this exact absolute path: $SHARED_DIR/plan.md

Do not write any code."

run_agent "architect" "$ARCHITECT_PROMPT"

if [[ ! -f "$SHARED_DIR/plan.md" ]]; then
  fail "Architect did not produce plan.md"
fi
ok "Plan written to shared/plan.md"

# ── Stage 2: Coder ────────────────────────────────────────────────────────────
step "Stage 2/4 — Coder"

CODER_PROMPT="Read the plan at $SHARED_DIR/plan.md and implement everything described in it. Write your implementation notes to $SHARED_DIR/implementation_notes.md when done."

run_agent "coder" "$CODER_PROMPT"

if [[ ! -f "$SHARED_DIR/implementation_notes.md" ]]; then
  fail "Coder did not produce implementation_notes.md"
fi
ok "Implementation complete"

# ── Stage 3: Reviewer (with retry loop) ───────────────────────────────────────
step "Stage 3/4 — Reviewer"

REVIEW_ATTEMPT=0
while true; do
  REVIEW_ATTEMPT=$((REVIEW_ATTEMPT + 1))
  log "  Review attempt $REVIEW_ATTEMPT of $MAX_REVIEW_RETRIES..."

  REVIEWER_PROMPT="Read $SHARED_DIR/plan.md for the original requirements. Read $SHARED_DIR/implementation_notes.md to find the list of files the Coder created or modified, then read each of those files. Write your verdict to $SHARED_DIR/review_result.md."

  run_agent "reviewer" "$REVIEWER_PROMPT"

  if [[ ! -f "$SHARED_DIR/review_result.md" ]]; then
    fail "Reviewer did not produce review_result.md"
  fi

  # Check verdict
  if grep -q "^STATUS: APPROVED" "$SHARED_DIR/review_result.md"; then
    ok "Code approved by Reviewer"
    break
  fi

  warn "Reviewer found issues (attempt $REVIEW_ATTEMPT)"

  if [[ $REVIEW_ATTEMPT -ge $MAX_REVIEW_RETRIES ]]; then
    fail "Code failed review after $MAX_REVIEW_RETRIES attempts. Check shared/review_result.md"
  fi

  log "  Sending back to Coder for fixes..."

  # Clean stale feedback file so Reviewer doesn't accidentally read it as input next cycle
  rm -f "$SHARED_DIR/review_feedback.md"

  CODER_FIX_PROMPT="Read $SHARED_DIR/plan.md to recall the original requirements. Read $SHARED_DIR/review_result.md for the list of issues found by the Reviewer. Fix every issue listed. Update $SHARED_DIR/implementation_notes.md with a 'Review fixes' section describing what you changed."

  run_agent "coder" "$CODER_FIX_PROMPT"

  # Clean previous review result before next attempt
  rm -f "$SHARED_DIR/review_result.md"
done

# ── Stage 4: Tester ───────────────────────────────────────────────────────────
step "Stage 4/4 — Tester"

TESTER_PROMPT="Read $SHARED_DIR/plan.md for the test scenarios. Read $SHARED_DIR/implementation_notes.md to find which files were created or modified and where they are located. Write tests for all the code, run them, and write your test report to $SHARED_DIR/test_report.md."

run_agent "tester" "$TESTER_PROMPT"

if [[ ! -f "$SHARED_DIR/test_report.md" ]]; then
  fail "Tester did not produce test_report.md"
fi

# ── Final summary ─────────────────────────────────────────────────────────────
log "\n${BOLD}${GREEN}"
log "╔══════════════════════════════════════════╗"
log "║            Pipeline Complete             ║"
log "╚══════════════════════════════════════════╝${NC}"
log ""
log "${BOLD}Review verdict:${NC}"
head -1 "$SHARED_DIR/review_result.md"
log ""
log "${BOLD}Test verdict:${NC}"
grep "^Overall verdict:" "$SHARED_DIR/test_report.md" || grep "PASSED\|FAILED" "$SHARED_DIR/test_report.md" | tail -1 || log "(see test_report.md for details)"
log ""
log "${BOLD}Artifacts:${NC}"
log "  Plan:          pipeline/shared/plan.md"
log "  Coder notes:   pipeline/shared/implementation_notes.md"
log "  Review result: pipeline/shared/review_result.md"
log "  Test report:   pipeline/shared/test_report.md"
log "  Full log:      $LOG_FILE"
log ""
log "Finished: $(date)"
