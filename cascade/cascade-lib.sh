#!/usr/bin/env bash
# Shared helpers for the fail-closed German VLESS REALITY upstream.
# Requires lib/common.sh to be sourced first.
set -Eeuo pipefail

# Reads a VLESS link from stdin and writes parsed upstream JSON (0600) to $1.
cascade_parse_upstream_file() {
  local out_file="$1"
  python3 "$DEPLOYMENT_PY" parse-link > "$out_file" || return 1
  chmod 0600 "$out_file"
}

# Replaces cascade-admin in config.json and resets fail-closed routing rules.
cascade_apply_upstream_file() {
  local upstream_json="$1" candidate_config candidate_state
  candidate_config="$(new_temp_config)"
  candidate_state="$(new_temp_state)"
  if ! python3 "$DEPLOYMENT_PY" replace-upstream \
      --config-in "$CONFIG" --state "$STATE_FILE" --upstream "$upstream_json" \
      --config-out "$candidate_config"; then
    rm -f "$candidate_config" "$candidate_state"
    return 1
  fi
  chmod 0640 "$candidate_config"
  cp "$STATE_FILE" "$candidate_state"
  chmod 0600 "$candidate_state"
  apply_config_and_state "$candidate_config" "$candidate_state"
}
