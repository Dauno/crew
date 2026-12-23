#!/usr/bin/env bash
# Run with: nix run .#compat -- /path/to/crew

compat_parse() {
  CREW_PATH=${1:-}
  [[ -n $CREW_PATH && $CREW_PATH != --* ]] || return 1
  shift
  CLIS=claude,codex,pi
  STEP_TIMEOUT=90
  MODEL_CLAUDE=haiku
  MODEL_CODEX=gpt-6-luna
  MODEL_PI=openai-codex/gpt-6-luna
  EFFORT=low
  TEST_CWD=$PWD
  while (($#)); do
    [[ $# -ge 2 && -n $2 ]] || return 1
    case $1 in
      --cli) CLIS=$2 ;;
      --timeout) STEP_TIMEOUT=$2 ;;
      --model-claude) MODEL_CLAUDE=$2 ;;
      --model-codex) MODEL_CODEX=$2 ;;
      --model-pi) MODEL_PI=$2 ;;
      --effort) EFFORT=$2 ;;
      --cwd) TEST_CWD=$2 ;;
      *) return 1 ;;
    esac
    shift 2
  done
  [[ $STEP_TIMEOUT =~ ^[1-9][0-9]{0,3}$ ]] || return 1
  [[ $CLIS =~ ^(claude|codex|pi)(,(claude|codex|pi))*$ ]] || return 1
  local c seen=,
  IFS=, read -r -a SELECTED <<<"$CLIS"
  for c in "${SELECTED[@]}"; do
    [[ $seen != *",$c,"* ]] || return 1
    seen+="$c,"
  done
}

compat_validate() {
  [[ -x $CREW_PATH/bin/crew && -x $CREW_PATH/bin/crew-nodes &&
    -d $TEST_CWD ]]
}

compat_classify() {
  local screen=$1
  if [[ $screen =~ [Tt]rust\ (this|the)\ (folder|project|directory) ||
        $screen =~ [Dd]o\ you\ trust ||
        $screen =~ [Pp]ermission\ (required|request) ]]; then
    printf 'trust: interaction required'
  elif grep -Eiq \
    'hit (your |the )?usage limit|limit (reached|exceeded|hit)|too many requests|quota exceeded' \
    <<<"$screen"; then
    printf 'limit: usage limit reached'
  elif grep -Eiq \
    '^[[:space:]]*(error: )?(authentication (failed|required)|log in (required|to continue)|sign in (required|to continue)|session expired|unauthorized)' \
    <<<"$screen"; then
    printf 'authentication: login required'
  elif grep -Eiq \
    '^[[:space:]]*(error: )?(network error|connection failed|unable to connect)' \
    <<<"$screen"; then
    printf 'network: connection failed'
  fi
}

compat_result() {
  local cli=$1 result=$2 detail=$3
  case $result in
    OK) printf 'compat %s OK %ss\n' "$cli" "$detail" ;;
    FAIL|INCONCLUSIVE) printf 'compat %s %s %s\n' "$cli" "$result" "$detail" ;;
  esac
}

compat_main() {
  set -uo pipefail
  if ! compat_parse "$@" || ! compat_validate; then
    printf 'usage: compat CREW_PATH [--cli claude,codex,pi] [--timeout SEC]\n' >&2
    return 2
  fi
  CREW_PATH=$(cd "$CREW_PATH" && pwd -P)
  local name
  while IFS='=' read -r name _; do
    case $name in CREW_*|KITTY_*) unset "$name" ;; esac
  done < <(env)
  local tmp socket parent_session parent_id='' worker_id='' kitty_pid=''
  local failed=0 screen='' diagnosis='' step='' cli='' start worker_session
  local message_id nonce prompt ack_instruction child_id received pending
  local deadline global_deadline listing queued file version
  local -a cli_args
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/crew-compat.XXXXXX") || return 1
  chmod 700 "$tmp"
  socket="unix:$tmp/kitty.sock"
  export XDG_DATA_HOME="$tmp/xdg" KITTY_LISTEN_ON="$socket"
  export CREW_HOME="$XDG_DATA_HOME/crew"
  export CREW_RUNS="$CREW_HOME/runs"
  export CREW_BIN="$CREW_PATH/bin/crew" PATH="$CREW_PATH/bin:$PATH"
  export CREW_CLI=pi CREW_NODE=compat-parent CREW_TASK=compat
  parent_session=$(python3 -c 'import uuid; print(uuid.uuid4())')
  export CREW_SESSION_ID=$parent_session
  export CREW_INBOX="$CREW_HOME/mailboxes/$parent_session"
  mkdir -p "$tmp/project" "$CREW_INBOX"
  crew-nodes _mailbox init --cli pi --node compat-parent --task compat \
    --window '' --native 1 >/dev/null 2>&1 || {
      rm -rf "$tmp"; return 1;
    }
  close_worker() {
    local id=$1 windows pid deadline
    windows=$(timeout 3 kitten @ --to "$socket" ls 2>/dev/null) || windows='[]'
    pid=$(jq -r --arg id "$id" '
      [.[]?.tabs[]?.windows[]? | select((.id | tostring) == $id) | .pid]
      | if length == 1 then .[0] // empty else empty end
    ' <<<"$windows" 2>/dev/null) || pid=''
    if [[ $pid =~ ^[1-9][0-9]*$ && $pid != 1 && $pid != "$$" &&
          $pid != "$kitty_pid" ]]; then
      kill -TERM "$pid" 2>/dev/null || true
      deadline=$((SECONDS + 5))
      while kill -0 "$pid" 2>/dev/null && ((SECONDS < deadline)); do
        sleep 0.1
      done
    fi
    KITTY_WINDOW_ID=$parent_id timeout 3 crew-nodes close "$id" \
      >/dev/null 2>&1 || true
  }
  cleanup() {
    local windows child
    if [[ -n $worker_id && -n $parent_id ]]; then
      close_worker "$worker_id"
    fi
    if [[ -n $parent_id ]]; then
      windows=$(timeout 3 kitten @ --to "$socket" ls 2>/dev/null) || windows='[]'
      while IFS= read -r child; do
        [[ -n $child ]] && close_worker "$child"
      done < <(jq -r \
        '.[]?.tabs[]?.windows[]? | select(.user_vars.crew_node == "compat-child") | .id' \
        <<<"$windows" 2>/dev/null)
    fi
    if [[ -n $kitty_pid ]]; then
      kill "$kitty_pid" 2>/dev/null || true
      wait "$kitty_pid" 2>/dev/null || true
    fi
    rm -rf "$tmp/xdg" "$tmp/project" "$tmp/kitty.sock" \
      "$tmp/guardian" "$tmp/stub" "$tmp/child" "$tmp/report"
    if ((failed)); then
      rm -f "$tmp/kitty.log"
      printf 'compat: diagnostics retained at %s\n' "$tmp" >&2
    else
      rm -rf "$tmp"
    fi
  }
  trap cleanup EXIT
  printf '#!/usr/bin/env bash\nexec sleep 3600\n' >"$tmp/guardian"
  printf '#!/usr/bin/env bash\ntouch "%s"\nexec sleep 3600\n' \
    "$tmp/child" >"$tmp/stub"
  chmod +x "$tmp/guardian" "$tmp/stub"
  printf 'Compatibility test report.\n' >"$tmp/report"
  kitty --config NONE -o allow_remote_control=socket-only \
    --listen-on "$socket" --start-as=hidden --directory "$tmp/project" \
    "$tmp/guardian" >"$tmp/kitty.log" 2>&1 &
  kitty_pid=$!
  global_deadline=$((SECONDS + STEP_TIMEOUT * (${#SELECTED[@]} * 4 + 1)))
  deadline=$((SECONDS + STEP_TIMEOUT))
  while ((SECONDS < deadline && SECONDS < global_deadline)); do
    listing=$(timeout 3 kitten @ --to "$socket" ls 2>/dev/null) || listing=''
    parent_id=$(jq -r '.[0].tabs[0].windows[0].id // empty' \
      <<<"${listing:-[]}" 2>/dev/null) || parent_id=''
    [[ $parent_id =~ ^[1-9][0-9]*$ ]] && break
    kill -0 "$kitty_pid" 2>/dev/null || break
    sleep 0.2
  done
  if [[ ! $parent_id =~ ^[1-9][0-9]*$ ]] ||
    ! timeout 3 kitten @ --to "$socket" set-user-vars \
      --match "id:$parent_id" "crew_session=$parent_session" \
      crew_cli=pi crew_native=1 >/dev/null 2>&1; then
    for cli in "${SELECTED[@]}"; do
      compat_result "$cli" INCONCLUSIVE 'startup: Kitty unavailable'
    done
    failed=1
    cleanup
    trap - EXIT
    return 1
  fi
  export KITTY_WINDOW_ID=$parent_id
  for cli in "${SELECTED[@]}"; do
    start=$SECONDS
    step=startup
    diagnosis=''
    screen=''
    worker_id=''
    rm -f "$tmp/child"
    ack_instruction='Run crew-nodes ack with the delivered message ID.'
    [[ $cli == pi ]] && ack_instruction='Pi acknowledges automatically.'
    prompt="Do not inspect the repository. Run a shell command that prints
COMPAT_ followed immediately by READY. End your turn immediately with no
further tool call; do not sleep, poll or wait in a tool. A crew message will
arrive later as a new turn.
After receiving it: $ack_instruction Run crew-nodes notify done $tmp/report.
Then run CREW_BIN=$tmp/stub crew-nodes spawn --name compat-child --cli pi
--cwd $tmp/project --task compat. Do not change files or run other commands."
    case $cli in
      claude) cli_args=(--model "$MODEL_CLAUDE" --effort "$EFFORT") ;;
      codex) cli_args=(--model "$MODEL_CODEX" -c "model_reasoning_effort=$EFFORT") ;;
      pi) cli_args=(--model "$MODEL_PI" --thinking "$EFFORT") ;;
    esac
    worker_id=$(timeout "$STEP_TIMEOUT" crew-nodes spawn --name "compat-$cli" \
      --cli "$cli" --cwd "$TEST_CWD" --task compat -- \
      "${cli_args[@]}" "$prompt" 2>/dev/null) || worker_id=''
    if [[ ! $worker_id =~ ^[1-9][0-9]*$ ]]; then
      diagnosis='startup: worker did not start'
    else
      listing=$(timeout 3 kitten @ --to "$socket" ls 2>/dev/null) || listing='[]'
      worker_session=$(jq -r --arg id "$worker_id" \
        '[.[]?.tabs[]?.windows[]? | select((.id|tostring)==$id) |
          .user_vars.crew_session][0] // empty' <<<"$listing")
      deadline=$((SECONDS + STEP_TIMEOUT))
      while ((SECONDS < deadline && SECONDS < global_deadline)); do
        screen=$(timeout 3 crew-nodes read "$worker_id" screen 2>/dev/null) || screen=''
        diagnosis=$(compat_classify "$screen")
        [[ -n $diagnosis || $screen == *COMPAT_READY* ]] && break
        sleep 0.25
      done
      if [[ -z $diagnosis && $screen != *COMPAT_READY* ]]; then
        step=startup
      elif [[ -z $diagnosis && -n $worker_session ]]; then
        nonce=$(python3 -c 'import uuid; print(uuid.uuid4().hex)')
        queued=$(printf 'Fixture message: %s. Follow the requested steps.\n' \
          "$nonce" | timeout "$STEP_TIMEOUT" crew-nodes send "$worker_id" \
          2>/dev/null) || queued=''
        message_id=${queued##* }
        received="$CREW_HOME/mailboxes/$worker_session/received/$message_id.json"
        pending="$CREW_INBOX/pending"
        step=ack
        deadline=$((SECONDS + STEP_TIMEOUT))
        while ((SECONDS < deadline && SECONDS < global_deadline)); do
          screen=$(timeout 3 crew-nodes read "$worker_id" screen 2>/dev/null) || screen=''
          diagnosis=$(compat_classify "$screen")
          [[ -n $diagnosis || -f $received ]] && break
          sleep 0.25
        done
        if [[ -z $diagnosis && -f $received ]]; then
          step=notify
          deadline=$((SECONDS + STEP_TIMEOUT))
          while ((SECONDS < deadline && SECONDS < global_deadline)); do
            screen=$(timeout 3 crew-nodes read "$worker_id" screen 2>/dev/null) || screen=''
            diagnosis=$(compat_classify "$screen")
            file=''
            for file in "$pending"/*.json; do
              [[ -f $file ]] && jq -e --arg s "$worker_session" \
                --arg r "$tmp/report" \
                '.from == $s and (.text | contains("done. Report: " + $r))' \
                "$file" >/dev/null 2>&1 && break
              file=''
            done
            [[ -n $diagnosis || -n $file ]] && break
            sleep 0.25
          done
          if [[ -z $diagnosis && -n $file ]]; then
            step=child
            deadline=$((SECONDS + STEP_TIMEOUT))
            while ((SECONDS < deadline && SECONDS < global_deadline)); do
              screen=$(timeout 3 crew-nodes read "$worker_id" screen 2>/dev/null) || screen=''
              diagnosis=$(compat_classify "$screen")
              [[ -n $diagnosis || -f $tmp/child ]] && break
              sleep 0.25
            done
            [[ -z $diagnosis && -f $tmp/child ]] && step=ok
          fi
        fi
      fi
    fi
    if [[ -f $CREW_HOME/metrics.jsonl ]]; then
      version=$(jq -r --arg node "compat-$cli" \
        'select(.node == $node and (.cli_version | type) == "string") |
         .cli_version' "$CREW_HOME/metrics.jsonl" 2>/dev/null | tail -n 1)
      if [[ -n $version && $version != *$'\n'* ]]; then
        printf 'compat %s version %s\n' "$cli" "$version" >&2
      fi
    fi
    if [[ $step == ok ]]; then
      compat_result "$cli" OK "$((SECONDS - start))"
    elif [[ -n $diagnosis ]]; then
      compat_result "$cli" INCONCLUSIVE "$diagnosis"
      failed=1
    else
      compat_result "$cli" FAIL "$step: expected event missing"
      failed=1
    fi
    if [[ $step != ok || -n $diagnosis ]]; then
      printf '%s\n' "$screen" | tail -n 40 >"$tmp/$cli-screen.txt"
    fi
    if [[ -n $worker_id ]]; then
      close_worker "$worker_id"
      worker_id=''
    fi
    listing=$(timeout 3 kitten @ --to "$socket" ls 2>/dev/null) || listing='[]'
    while IFS= read -r child_id; do
      [[ -n $child_id ]] && close_worker "$child_id"
    done < <(jq -r --arg p "$parent_id" \
      '.[]?.tabs[]?.windows[]? | select(.user_vars.crew_node == "compat-child") | .id' \
      <<<"$listing")
  done
  cleanup
  trap - EXIT
  return "$failed"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  compat_main "$@"
fi
