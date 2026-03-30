#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
AGENTS_DIR="$REPO_ROOT/agents"

# --- colors & symbols ---

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
MAGENTA='\033[0;35m'
DIM='\033[2m'
BOLD='\033[1m'
RESET='\033[0m'

ICON_TASK="▶"
ICON_TOOL="  ⚙"
ICON_DONE="  ✔"
ICON_FAIL="  ✘"
ICON_COST="  $"
ICON_VERIFY="  🔍"
ICON_WARN="  ⚠"
ICON_CLOCK="  ⏱"

# --- helpers ---

get_frontmatter_field() {
  local file="$1" field="$2"
  sed -n '/^---$/,/^---$/p' "$file" | grep "^${field}:" | head -1 | sed "s/^${field}:[[:space:]]*//"
}

find_next_task() {
  local status="$1"
  local best_file="" best_phase=999999
  for f in "$AGENTS_DIR"/tasks/*.md; do
    [ -f "$f" ] || continue
    if [ "$(get_frontmatter_field "$f" status)" = "$status" ]; then
      local phase
      phase=$(get_frontmatter_field "$f" phase)
      phase=${phase:-999999}
      if [ "$phase" -lt "$best_phase" ]; then
        best_phase=$phase
        best_file="$f"
      fi
    fi
  done
  if [ -n "$best_file" ]; then
    echo "$best_file"
    return 0
  fi
  return 1
}

count_tasks() {
  local count=0
  for f in "$AGENTS_DIR"/tasks/*.md; do
    [ -f "$f" ] || continue
    count=$((count + 1))
  done
  echo "$count"
}

format_duration() {
  local secs=$1
  if [ "$secs" -ge 60 ]; then
    printf '%dm %02ds' $((secs / 60)) $((secs % 60))
  else
    printf '%ds' "$secs"
  fi
}

format_duration_ms() {
  local ms=$1
  local secs=$((ms / 1000))
  format_duration "$secs"
}

log() {
  echo ""
  echo -e "${BOLD}${BLUE}════════════════════════════════════════${RESET}"
  echo -e "${BOLD}${BLUE}  $1${RESET}"
  echo -e "${BOLD}${BLUE}════════════════════════════════════════${RESET}"
  echo ""
}

usage() {
  echo "Usage: $0 [--plan]"
  echo ""
  echo "  --plan    Start an interactive planning session to generate tasks"
  echo "  (no args) Execute pending tasks sequentially"
  exit 1
}

# --- stream-json runner ---
# Runs claude with stream-json output and parses events for live progress.
# Captures the result message for cost/duration reporting.
# Returns non-zero if the result subtype indicates an error.

LAST_COST=""
LAST_DURATION=""
LAST_TURNS=""
LAST_SUBTYPE=""

run_claude_with_progress() {
  local label="$1"
  local model="$2"
  local prompt="$3"
  local label_color="$4"

  LAST_COST=""
  LAST_DURATION=""
  LAST_TURNS=""
  LAST_SUBTYPE=""

  local tool_count=0
  local start_ts
  start_ts=$(date +%s)

  # Run claude with stream-json and parse each NDJSON line
  claude --model "$model" \
    --print \
    --verbose \
    --output-format stream-json \
    --dangerously-skip-permissions \
    "$prompt" | while IFS= read -r line; do

    local msg_type
    msg_type=$(echo "$line" | jq -r '.type // empty' 2>/dev/null) || continue

    case "$msg_type" in
      assistant)
        # Extract tool uses from this turn
        local tools
        tools=$(echo "$line" | jq -r '
          .message.content[]?
          | select(.type == "tool_use")
          | "\(.name)|\(.input.command // .input.file_path // .input.regex // "..." | tostring)"
        ' 2>/dev/null) || true

        while IFS= read -r tool_line; do
          [ -z "$tool_line" ] && continue
          local tool_name tool_detail
          tool_name="${tool_line%%|*}"
          tool_detail="${tool_line#*|}"

          # Truncate long details
          if [ ${#tool_detail} -gt 60 ]; then
            tool_detail="${tool_detail:0:57}..."
          fi

          tool_count=$((tool_count + 1))
          local elapsed=$(( $(date +%s) - start_ts ))
          echo -e "${DIM}$(date +%H:%M:%S)${RESET} ${label_color}${ICON_TOOL} ${CYAN}${tool_name}${RESET} ${DIM}${tool_detail}${RESET}"
        done <<< "$tools"
        ;;

      result)
        local cost duration turns subtype
        cost=$(echo "$line" | jq -r '.cost_usd // .total_cost_usd // empty' 2>/dev/null) || true
        duration=$(echo "$line" | jq -r '.duration_ms // empty' 2>/dev/null) || true
        turns=$(echo "$line" | jq -r '.num_turns // empty' 2>/dev/null) || true
        subtype=$(echo "$line" | jq -r '.subtype // empty' 2>/dev/null) || true

        # Write to temp files so the parent shell can read them
        local tmp_dir="/tmp/claude-orchestrator-$$"
        mkdir -p "$tmp_dir"
        echo "${cost:-0}" > "$tmp_dir/cost"
        echo "${duration:-0}" > "$tmp_dir/duration"
        echo "${turns:-0}" > "$tmp_dir/turns"
        echo "${subtype:-unknown}" > "$tmp_dir/subtype"

        local elapsed=$(( $(date +%s) - start_ts ))

        if [ "$subtype" = "error_max_turns" ] || [ "$subtype" = "error_during_execution" ]; then
          echo -e "${DIM}$(date +%H:%M:%S)${RESET} ${RED}${ICON_FAIL} Failed${RESET} ${DIM}(${subtype})${RESET}"
        else
          local dur_fmt=""
          [ -n "$duration" ] && dur_fmt="$(format_duration_ms "$duration")"
          echo -e "${DIM}$(date +%H:%M:%S)${RESET} ${GREEN}${ICON_DONE} Done${RESET}  ${DIM}${dur_fmt} · ${tool_count} tool calls · \$${cost:-?}${RESET}"
        fi
        ;;
    esac
  done

  # Read results from temp files
  local tmp_dir="/tmp/claude-orchestrator-$$"
  if [ -f "$tmp_dir/cost" ]; then
    LAST_COST=$(cat "$tmp_dir/cost")
    LAST_DURATION=$(cat "$tmp_dir/duration")
    LAST_TURNS=$(cat "$tmp_dir/turns")
    LAST_SUBTYPE=$(cat "$tmp_dir/subtype")
    rm -rf "$tmp_dir"
  fi
}

# --- parse args ---

MODE="execute"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --plan) MODE="plan"; shift ;;
    -h|--help) usage ;;
    *) echo "Unknown option: $1"; usage ;;
  esac
done

# --- plan mode ---

if [ "$MODE" = "plan" ]; then
  log "Starting interactive planner session..."
  claude --model claude-opus-4-6 \
    --allowedTools "Read,Glob,Grep,Write,Edit,Bash(read-only:*)" \
    "$(cat "$AGENTS_DIR/prompts/planner.md")"
  log "Planning session complete."
  exit 0
fi

# --- execute mode ---

TOTAL_TASKS=$(count_tasks)
CURRENT_TASK=0
TOTAL_COST=0
GRAND_START=$(date +%s)

log "Starting execution — ${TOTAL_TASKS} tasks found"

while true; do

  # ---- Find next pending task ----
  if ! TASK_FILE=$(find_next_task "pending"); then
    if TASK_FILE=$(find_next_task "needs-fix"); then
      echo -e "${YELLOW}${ICON_WARN} Found task needing fix: $(basename "$TASK_FILE")${RESET}"
    else
      break
    fi
  fi

  CURRENT_TASK=$((CURRENT_TASK + 1))
  TASK_NAME="$(basename "$TASK_FILE")"
  ASSIGNED_TO="$(get_frontmatter_field "$TASK_FILE" assigned-to)"

  echo ""
  echo -e "${BOLD}${ICON_TASK} [${CURRENT_TASK}/${TOTAL_TASKS}] ${TASK_NAME}${RESET}  ${DIM}→ ${ASSIGNED_TO}${RESET}"
  echo -e "${DIM}$(printf '%.0s─' {1..50})${RESET}"

  # ---- Run the assigned agent ----
  AGENT_PROMPT="$AGENTS_DIR/prompts/$ASSIGNED_TO.md"

  if [ ! -f "$AGENT_PROMPT" ]; then
    echo -e "${RED}${ICON_FAIL} No prompt file at ${AGENT_PROMPT}${RESET}"
    exit 1
  fi

  echo -e "${MAGENTA}  ▸ Agent: ${ASSIGNED_TO}${RESET}"
  run_claude_with_progress \
    "$ASSIGNED_TO" \
    "claude-sonnet-4-6" \
    "$(cat "$AGENT_PROMPT")

--- TASK FILE ---
$(cat "$TASK_FILE")" \
    "$MAGENTA"

  AGENT_COST="${LAST_COST:-0}"

  # ---- Verify the task ----
  echo -e "${BLUE}  ▸ Verifier${RESET}"
  run_claude_with_progress \
    "tester" \
    "claude-opus-4-6" \
    "$(cat "$AGENTS_DIR/prompts/tester.md")

--- TASK FILE ---
$(cat "$TASK_FILE")" \
    "$BLUE"

  VERIFY_COST="${LAST_COST:-0}"

  # ---- Accumulate cost ----
  TOTAL_COST=$(echo "$TOTAL_COST + ${AGENT_COST:-0} + ${VERIFY_COST:-0}" | bc 2>/dev/null || echo "$TOTAL_COST")

  # ---- Check result and report ----
  NEW_STATUS="$(get_frontmatter_field "$TASK_FILE" status)"

  if [ "$NEW_STATUS" = "verified" ]; then
    echo -e "${GREEN}${ICON_DONE} ${TASK_NAME} — verified ✓${RESET}"
  elif [ "$NEW_STATUS" = "needs-fix" ]; then
    echo -e "${YELLOW}${ICON_WARN} ${TASK_NAME} — needs fix, will retry${RESET}"
  else
    echo -e "${DIM}${ICON_TOOL} ${TASK_NAME} — status: ${NEW_STATUS}${RESET}"
  fi

done

# --- summary ---

GRAND_ELAPSED=$(( $(date +%s) - GRAND_START ))

echo ""
echo -e "${BOLD}${GREEN}════════════════════════════════════════${RESET}"
echo -e "${BOLD}${GREEN}  All tasks complete${RESET}"
echo -e "${BOLD}${GREEN}════════════════════════════════════════${RESET}"
echo -e "${ICON_CLOCK} Total time:  ${BOLD}$(format_duration $GRAND_ELAPSED)${RESET}"
echo -e "${ICON_COST} Total cost:  ${BOLD}\$${TOTAL_COST}${RESET}"
echo -e "  📋 Tasks run:   ${BOLD}${CURRENT_TASK}${RESET}"
echo ""
