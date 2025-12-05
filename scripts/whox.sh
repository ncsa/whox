#!/usr/bin/env bash
# One-line-per-user "who-like" report with dynamic columns (via column -t)
# Aggregates: TTY, SSH (interactive & non-tty), SFTP, VSCode Remote, tmux, mosh,
# Jupyter, RStudio, FTP, Samba, NoMachine
# Also reports per-user CPU%, MEM%, and TASKS (process count).
# WHEN is per-user earliest/latest session; if no session signals, uses earliest/latest "interesting" process (fallback to neutral/any).
# Adds a proc hint to WHAT when using process-based WHEN, shown as proc(<first-word>).
# Outputs "-" for any missing/unavailable field.
# Works on RHEL, SLES, Ubuntu (procps-ng ps, iproute2 ss, GNU coreutils).

# -------------------- Shell & environment hardening --------------------
set -uo pipefail
export LC_ALL=C
PATH="/usr/sbin:/usr/bin:/sbin:/bin"
umask 077

# Private temp dir; auto-clean on exit/signals
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

SCRIPT_NAME="${0##*/}"

# -------------------- Flags --------------------
SORT_MODE="latest"   # earliest|latest
PRINT_HEADER=1
USE_COLUMN=1
SYS_UID_MAX_DEFAULT=1000
SYS_UID_MAX="$SYS_UID_MAX_DEFAULT"  # configurable via --sys-uid-max

print_help() {
  cat <<EOF
${SCRIPT_NAME} - One-line-per-user "who-like" report

Aggregates active sessions per user across:
 - TTY (who), SSH (interactive & non-tty), SFTP
 - VSCode Remote
 - tmux (attached/detached)
 - mosh
 - JupyterLab/Notebook/Server
 - RStudio Server (rsession)
 - FTP (vsftpd/proftpd/pure-ftpd per-user workers)
 - Samba (smbd per-user workers)
 - NoMachine (nxagent/nxnode/nxserver/nxd)

Reports per-user resource usage:
 - CPU%    : sum of per-process %CPU (multi-core aware; can exceed 100%)
 - MEM%    : sum of per-process RSS vs system MemTotal
 - TASKS   : number of processes (not threads)

Output columns:
 USER  TTY  WHEN  HOST  CPU%  MEM%  TASKS  WHAT

TTY column semantics:
 - When a user has a terminal session, shows the terminal name (e.g., pts/N, tty1)
 - If a user has both TTY and non-TTY activity, shows "mixed"
 - If a user only has non-TTY activity, shows "notty"
 - If no session signals exist, shows "-"

Options:
  --sort earliest|latest   Choose per-user sort key (default: latest)
  --sys-uid-max N          Treat UID < N as system accounts (default: 1000)
  --no-header              Do not print header
  --no-column              Do not pipe through \`column -t\` (emit raw tabs)
  -h, --help               Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sort)         SORT_MODE="${2:-latest}"; shift 2 ;;
    --sys-uid-max)  SYS_UID_MAX="${2:-$SYS_UID_MAX_DEFAULT}"; shift 2 ;;
    --no-header)    PRINT_HEADER=0; shift ;;
    --no-column)    USE_COLUMN=0; shift ;;
    -h|--help)      print_help; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; echo "Use -h or --help for usage." >&2; exit 1 ;;
  esac
done

# -------------------- Helpers --------------------
have() { command -v "$1" >/dev/null 2>&1; }

fmt_epoch() {
  local e="$1"
  date -d "@$e" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "$e"
}

# Return only the basename of the first word (program name), no arguments.
cmd_first_word() {
  local cmd="$1"
  [[ -z "$cmd" ]] && echo "" && return 0
  local first="${cmd%% *}"
  echo "${first##*/}"
}

# Force non-empty printable field
safe_field() {
  local v="$1"
  [[ -n "$v" ]] && echo "$v" || echo "-"
}

is_system_user() {
  local name="$1"
  [[ "$name" =~ ^[a-zA-Z0-9._-]+$ ]] || return 0
  local entry uid shell
  entry="$(getent passwd "$name" 2>/dev/null || true)"
  [[ -z "$entry" ]] && return 0
  uid="$(printf '%s' "$entry" | awk -F: '{print $3}')"
  shell="$(printf '%s' "$entry" | awk -F: '{print $7}')"
  [[ "$uid" =~ ^[0-9]+$ ]] || uid=0
  if [[ "$uid" -lt "$SYS_UID_MAX" ]]; then return 0; fi
  case "$shell" in */nologin|*/false) return 0 ;; esac
  return 1
}

# Command classification for process hints: include / exclude / neutral
classify_cmd_for_hint() {
  # echo one of: include | exclude | neutral
  local cmd="$1"
  local first="${cmd%% *}"
  local base="${first##*/}"

  # Exclude boring session/service daemons
  case "$base" in
    systemd|sd-pam|dbus-daemon|sshd|login|bash|sh|tmux|screen) echo "exclude"; return 0 ;;
  esac
  # Also exclude explicit "systemd --user"
  if [[ "$cmd" =~ (^|[[:space:]])systemd[[:space:]]+--user([[:space:]]|$) ]]; then
    echo "exclude"; return 0
  fi

  # Prefer these as interesting user-initiated processes
  case "$base" in
    salloc|srun|sbatch|MathWorksServiceHost|jupyter*|rsession|code-server|python|python3|node|R|matlab)
      echo "include"; return 0 ;;
  esac

  echo "neutral"
}

# System MemTotal in KiB (for MEM% calculation)
MEM_TOTAL_KB="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null)"
[[ -z "$MEM_TOTAL_KB" ]] && MEM_TOTAL_KB=0

# -------------------- Robust ps snapshot --------------------
# Tab-delimited file with:
# user \t pid \t ppid \t etimes \t pcpu_centi \t rss_kb \t cmd
PS_SNAP_FILE=""
NOW_EPOCH="$(date +%s)"

build_ps_snapshot() {
  PS_SNAP_FILE="$TMPDIR/ps.$$"
  ps -eo user=,pid=,ppid=,etimes=,pcpu=,rss=,args= --no-headers 2>/dev/null \
  | awk '
      {
        user=$1; pid=$2; ppid=$3; etimes=$4; pcpu=$5; rss=$6;
        cmd="";
        for (i=7; i<=NF; i++) { if (cmd=="") cmd=$i; else cmd=cmd" "$i; }
        pcpu_centi = int(pcpu*100 + 0.5);     # e.g., 12.34 -> 1234
        print user "\t" pid "\t" ppid "\t" etimes "\t" pcpu_centi "\t" rss "\t" cmd;
      }
    ' > "$PS_SNAP_FILE"
}

# -------------------- Map PID -> remote host via sockets on common service ports --------------------
SERVICE_PORTS="22 8787 21 990 445 139 4000 8888 8000 8080 8081"
declare -A PID_HOST

build_pid_host_map_ports() {
  have ss || return 0
  ss -tnp 2>/dev/null \
  | awk '/ESTAB/ {
      local=$4; remote=$5;
      lport="";
      if (match(local, /:([0-9]+)$/)) { lport=substr(local, RSTART+1, RLENGTH-1); }
      pid="";
      if (match($0, /pid=([0-9]+)/, m)) { pid=m[1]; }
      rhost=remote; sub(/:[0-9]+$/, "", rhost);
      print lport "\n" rhost "\n" pid;
    }' \
  | while IFS=$'\n' read -r lport; IFS=$'\n' read -r rhost; IFS=$'\n' read -r pid; do
      [[ -n "$lport" && -n "$rhost" && -n "$pid" ]] || continue
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      for p in $SERVICE_PORTS; do
        if [[ "$lport" == "$p" ]]; then
          PID_HOST["$pid"]="$rhost"
          break
        fi
      done
    done
}

# -------------------- Aggregates --------------------
declare -A ts_min ts_max hosts_set has_tty has_non_tty sample_line
declare -A tty_count ssh_interactive_count ssh_non_tty_count sftp_count vscode_count
declare -A tmux_attached tmux_detached mosh_count
declare -A jupyter_count rstudio_count ftp_count samba_count nomachine_count

# Resource aggregates
declare -A cpu_centi_sum   # sum of per-process %CPU in centi-percent (integer)
declare -A rss_kb_sum      # sum of per-process RSS in KiB
declare -A tasks_count     # number of processes per user

# Per-user process timing & hints
declare -A proc_ts_min proc_ts_max
declare -A proc_earliest_cmd proc_latest_cmd
declare -A hint_ts_min hint_ts_max
declare -A hint_earliest_cmd hint_latest_cmd

add_host() {
  local user="$1" host="$2"
  [[ -z "$host" ]] && return 0
  if [[ -z "${hosts_set[$user]:-}" ]]; then
    hosts_set[$user]="$host"
  else
    IFS=',' read -r -a arr <<< "${hosts_set[$user]}"
    for h in "${arr[@]}"; do [[ "$h" == "$host" ]] && return 0; done
    hosts_set[$user]="${hosts_set[$user]},$host"
  fi
}

update_ts() {
  local user="$1" ts="$2"
  [[ -z "$ts" ]] && return 0
  if [[ -z "${ts_min[$user]:-}" || "$ts" -lt "${ts_min[$user]}" ]]; then ts_min[$user]="$ts"; fi
  if [[ -z "${ts_max[$user]:-}" || "$ts" -gt "${ts_max[$user]}" ]]; then ts_max[$user]="$ts"; fi
}

# Track per-user process min/max ts and remember commands (overall + preferred hint)
update_proc_ts() {
  local user="$1" ts="$2" cmd="$3"
  [[ -z "$ts" ]] && return 0

  # Overall earliest/latest
  if [[ -z "${proc_ts_min[$user]:-}" || "$ts" -lt "${proc_ts_min[$user]}" ]]; then
    proc_ts_min[$user]="$ts"; proc_earliest_cmd[$user]="$cmd"
  fi
  if [[ -z "${proc_ts_max[$user]:-}" || "$ts" -gt "${proc_ts_max[$user]}" ]]; then
    proc_ts_max[$user]="$ts"; proc_latest_cmd[$user]="$cmd"
  fi

  # Preferred hint selection
  local cls; cls="$(classify_cmd_for_hint "$cmd")"
  case "$cls" in
    include)
      if [[ -z "${hint_ts_min[$user]:-}" || "$ts" -lt "${hint_ts_min[$user]}" ]]; then
        hint_ts_min[$user]="$ts"; hint_earliest_cmd[$user]="$cmd"
      fi
      if [[ -z "${hint_ts_max[$user]:-}" || "$ts" -gt "${hint_ts_max[$user]}" ]]; then
        hint_ts_max[$user]="$ts"; hint_latest_cmd[$user]="$cmd"
      fi
      ;;
    neutral)
      # Use neutral only if we don't already have an included hint
      if [[ -z "${hint_ts_min[$user]:-}" ]]; then
        hint_ts_min[$user]="$ts"; hint_earliest_cmd[$user]="$cmd"
      fi
      if [[ -z "${hint_ts_max[$user]:-}" ]]; then
        hint_ts_max[$user]="$ts"; hint_latest_cmd[$user]="$cmd"
      fi
      ;;
    exclude) ;;
  esac
}

# -------------------- Collectors --------------------
collect_who() {
  have who || return 0
  while read -r user tty d1 t1 rest; do
    [[ -z "$user" || -z "$tty" ]] && continue
    local ts; ts="$(date -d "$d1 $t1" +%s 2>/dev/null || echo '')"
    local host=""; local last_word
    last_word="$(echo "$rest" | awk '{print $NF}')"
    if [[ "$last_word" =~ ^\(.+\)$ ]]; then
      host="${last_word#\(}"; host="${host%\)}"
    fi
    tty_count[$user]=$(( ${tty_count[$user]:-0} + 1 ))
    has_tty[$user]=1
    [[ -z "${sample_line[$user]:-}" ]] && sample_line[$user]="$tty"
    add_host "$user" "$host"; update_ts "$user" "$ts"
  done < <(who 2>/dev/null)
}

# Unified classifier over the PS snapshot + resource aggregation
collect_from_ps_snapshot() {
  [[ -f "$PS_SNAP_FILE" ]] || return 0

  while IFS=$'\t' read -r user pid ppid etimes pcpu_centi rss_kb cmd; do
    [[ -z "$user" || -z "$pid" || -z "$etimes" ]] && continue
    [[ "$pid" =~ ^[0-9]+$ && "$ppid" =~ ^[0-9]+$ ]] || continue
    [[ "$pcpu_centi" =~ ^[0-9]+$ ]] || pcpu_centi=0
    [[ "$rss_kb" =~ ^[0-9]+$ ]] || rss_kb=0

    # Resource aggregation
    cpu_centi_sum[$user]=$(( ${cpu_centi_sum[$user]:-0} + pcpu_centi ))
    rss_kb_sum[$user]=$(( ${rss_kb_sum[$user]:-0} + rss_kb ))
    tasks_count[$user]=$(( ${tasks_count[$user]:-0} + 1 ))

    # Per-process epoch
    local ts
    if [[ "$etimes" =~ ^[0-9]+$ ]]; then
      ts=$(( NOW_EPOCH - etimes ))
    else
      local lstart
      lstart="$(ps -o lstart= -p "$pid" 2>/dev/null)"
      ts="$(date -d "$lstart" +%s 2>/dev/null || echo 0)"
    fi
    update_proc_ts "$user" "$ts" "$cmd"

    # Host mapping: default to pid; use ppid for forked services
    local host="${PID_HOST[$pid]:-}"
    local pphost="${PID_HOST[$ppid]:-}"

    # --- sshd interactive / notty ---
    if [[ "$cmd" =~ sshd:\ ([^@\[:space:]]+)@pts/([0-9]+) ]]; then
      local u pts; u="${BASH_REMATCH[1]}"; pts="${BASH_REMATCH[2]}"
      ssh_interactive_count[$u]=$(( ${ssh_interactive_count[$u]:-0} + 1 ))
      has_tty[$u]=1
      [[ -z "${sample_line[$u]:-}" ]] && sample_line[$u]="pts/$pts"
      add_host "$u" "$host"; update_ts "$u" "$ts"
      continue
    elif [[ "$cmd" =~ sshd:\ ([^@\[:space:]]+)@notty ]]; then
      local u; u="${BASH_REMATCH[1]}"
      ssh_non_tty_count[$u]=$(( ${ssh_non_tty_count[$u]:-0} + 1 ))
      has_non_tty[$u]=1
      add_host "$u" "$host"; update_ts "$u" "$ts"
      continue
    fi

    # --- sftp ---
    if [[ "$cmd" =~ (internal-sftp|sftp-server) ]]; then
      sftp_count[$user]=$(( ${sftp_count[$user]:-0} + 1 ))
      has_non_tty[$user]=1
      add_host "$user" "$pphost"; update_ts "$user" "$ts"
      continue
    fi

    # --- VSCode Remote / code-server ---
    if [[ "$cmd" =~ \.vscode-server/(bin|cli)/.*(server|code-server)|(^[[:space:]]*code-server[[:space:]]*$) ]]; then
      vscode_count[$user]=$(( ${vscode_count[$user]:-0} + 1 ))
      has_non_tty[$user]=1
      add_host "$user" "$pphost"; update_ts "$user" "$ts"
      continue
    fi

    # --- mosh ---
    if [[ "$cmd" =~ mosh-server ]]; then
      mosh_count[$user]=$(( ${mosh_count[$user]:-0} + 1 ))
      update_ts "$user" "$ts"
      continue
    fi

    # --- jupyter ---
    if [[ "$cmd" =~ (^[[:space:]]*jupyter-(lab|notebook|server|labhub)\b|jupyterhub-singleuser|jupyter.*singleuser) ]]; then
      jupyter_count[$user]=$(( ${jupyter_count[$user]:-0} + 1 ))
      has_non_tty[$user]=1
      add_host "$user" "$pphost"; update_ts "$user" "$ts"
      continue
    fi

    # --- rstudio ---
    if [[ "$cmd" =~ (^[[:space:]]*rsession[[:space:]]*$) ]]; then
      rstudio_count[$user]=$(( ${rstudio_count[$user]:-0} + 1 ))
      has_non_tty[$user]=1
      add_host "$user" "$pphost"; update_ts "$user" "$ts"
      continue
    fi

    # --- ftp workers ---
    if [[ "$cmd" =~ (vsftpd|proftpd|pure-ftpd) ]] && [[ "$user" != "root" ]]; then
      ftp_count[$user]=$(( ${ftp_count[$user]:-0} + 1 ))
      has_non_tty[$user]=1
      add_host "$user" "$pphost"; update_ts "$user" "$ts"
      continue
    fi

    # --- samba workers ---
    if [[ "$cmd" =~ smbd ]] && [[ "$user" != "root" ]]; then
      samba_count[$user]=$(( ${samba_count[$user]:-0} + 1 ))
      has_non_tty[$user]=1
      add_host "$user" "$pphost"; update_ts "$user" "$ts"
      continue
    fi

    # --- NoMachine ---
    if [[ "$cmd" =~ (nxagent|nxnode|nxserver|nxd) ]]; then
      nomachine_count[$user]=$(( ${nomachine_count[$user]:-0} + 1 ))
      has_non_tty[$user]=1
      add_host "$user" "$pphost"; update_ts "$user" "$ts"
      continue
    fi
  done < "$PS_SNAP_FILE"
}

collect_tmux() {
  have tmux || true

  # Current user's sessions (fast path)
  if have tmux; then
    tmux list-sessions -F '#{session_name} #{session_created} #{session_attached}' 2>/dev/null \
    | while read -r _name created attached; do
        local user ts; user="$USER"; ts="$created"
        if [[ "$attached" -gt 0 ]]; then
          tmux_attached[$user]=$(( ${tmux_attached[$user]:-0} + 1 ))
        else
          tmux_detached[$user]=$(( ${tmux_detached[$user]:-0} + 1 ))
        fi
        add_host "$user" "local"; update_ts "$user" "$ts"
      done
  fi

  # Other users' tmux sockets
  set -f
  for sockdir in /tmp/tmux-*; do
    [[ -d "$sockdir" ]] || continue
    local uid owner; uid="${sockdir#/tmp/tmux-}"
    owner="$(getent passwd "$uid" 2>/dev/null | cut -d: -f1)"
    [[ -z "$owner" ]] && continue
    [[ "$owner" =~ ^[a-zA-Z0-9._-]+$ ]] || continue

    for sock in "$sockdir"/*; do
      [[ -S "$sock" ]] || continue
      if [[ $EUID -eq 0 ]] && have tmux; then
        if have sudo; then
          sudo -u "$owner" tmux -S "$sock" -- list-sessions -F '#{session_name} #{session_created} #{session_attached}' 2>/dev/null \
          | while read -r _n _created _attached; do
              local ts; ts="$_created"
              if [[ "$_attached" -gt 0 ]]; then
                tmux_attached[$owner]=$(( ${tmux_attached[$owner]:-0} + 1 ))
              else
                tmux_detached[$owner]=$(( ${tmux_detached[$owner]:-0} + 1 ))
              fi
              add_host "$owner" "local"; update_ts "$owner" "$ts"
            done
        elif have runuser; then
          runuser -u "$owner" -- tmux -S "$sock" -- list-sessions -F '#{session_name} #{session_created} #{session_attached}' 2>/dev/null \
          | while read -r _n _created _attached; do
              local ts; ts="$_created"
              if [[ "$_attached" -gt 0 ]]; then
                tmux_attached[$owner]=$(( ${tmux_attached[$owner]:-0} + 1 ))
              else
                tmux_detached[$owner]=$(( ${tmux_detached[$owner]:-0} + 1 ))
              fi
              add_host "$owner" "local"; update_ts "$owner" "$ts"
            done
        else
          su -s /bin/sh "$owner" -c "tmux -S \"$sock\" -- list-sessions -F '#{session_name} #{session_created} #{session_attached}'" 2>/dev/null \
          | while read -r _n _created _attached; do
              local ts; ts="$_created"
              if [[ "$_attached" -gt 0 ]]; then
                tmux_attached[$owner]=$(( ${tmux_attached[$owner]:-0} + 1 ))
              else
                tmux_detached[$owner]=$(( ${tmux_detached[$owner]:-0} + 1 ))
              fi
              add_host "$owner" "local"; update_ts "$owner" "$ts"
            done
        fi
      else
        local ts; ts="$(stat -c %Y -- "$sock" 2>/dev/null || echo 0)"
        tmux_detached[$owner]=$(( ${tmux_detached[$owner]:-0} + 1 ))
        add_host "$owner" "local"; update_ts "$owner" "$ts"
      fi
    done
  done
  set +f
}

# -------------------- Emit (sorted, header aligned via column -t) --------------------
emit_rows_sorted_tab() {
  local tmp_sort tmp_disp sorted final users
  tmp_sort="$(mktemp -p "$TMPDIR")"
  tmp_disp="$(mktemp -p "$TMPDIR")"

  users=$(
    printf "%s\n" \
      "${!ts_min[@]}" "${!ts_max[@]}" "${!hosts_set[@]}" "${!tty_count[@]}" \
      "${!ssh_interactive_count[@]}" "${!ssh_non_tty_count[@]}" \
      "${!sftp_count[@]}" "${!vscode_count[@]}" \
      "${!jupyter_count[@]}" "${!rstudio_count[@]}" \
      "${!ftp_count[@]}" "${!samba_count[@]}" "${!nomachine_count[@]}" \
      "${!tmux_attached[@]}" "${!tmux_detached[@]}" "${!mosh_count[@]}" \
      "${!cpu_centi_sum[@]}" "${!rss_kb_sum[@]}" "${!tasks_count[@]}" \
      "${!proc_ts_min[@]}" "${!proc_ts_max[@]}" \
      "${!hint_ts_min[@]}" "${!hint_ts_max[@]}" \
    | sort -u
  )

  for user in $users; do
    # Skip users with no "logged-in" signals if they are system accounts
    if [[ "${has_tty[$user]:-0}" -eq 0 && "${has_non_tty[$user]:-0}" -eq 0 ]]; then
      if is_system_user "$user"; then
        continue
      fi
    fi

    # TTY (formerly "LINE")
    local tty_field
    if [[ "${has_tty[$user]:-0}" -eq 1 && "${has_non_tty[$user]:-0}" -eq 1 ]]; then
      tty_field="mixed"
    elif [[ "${has_tty[$user]:-0}" -eq 1 ]]; then
      tty_field="${sample_line[$user]:-tty}"
    elif [[ "${has_non_tty[$user]:-0}" -eq 1 ]]; then
      tty_field="notty"
    else
      tty_field="-"
    fi

    # Choose WHEN: session ts if present, else preferred process ts (hint) or general process ts
    local ts_choice="0" src="session" hint_cmd=""
    if [[ "${has_tty[$user]:-0}" -eq 1 || "${has_non_tty[$user]:-0}" -eq 1 ]]; then
      if [[ "$SORT_MODE" == "earliest" ]]; then ts_choice="${ts_min[$user]:-0}"
      else ts_choice="${ts_max[$user]:-0}"
      fi
    else
      src="process"
      if [[ "$SORT_MODE" == "earliest" ]]; then
        ts_choice="${hint_ts_min[$user]:-${proc_ts_min[$user]:-0}}"
        hint_cmd="${hint_earliest_cmd[$user]:-${proc_earliest_cmd[$user]:-}}"
      else
        ts_choice="${hint_ts_max[$user]:-${proc_ts_max[$user]:-0}}"
        hint_cmd="${hint_latest_cmd[$user]:-${proc_latest_cmd[$user]:-}}"
      fi
    fi
    local when=""
    [[ "$ts_choice" != "0" ]] && when="$(fmt_epoch "$ts_choice")"

    # HOST summary
    local host_list host
    host_list="${hosts_set[$user]:-}"; host=""
    if [[ -n "$host_list" ]]; then
      IFS=',' read -r -a arr <<< "$host_list"
      if [[ "${#arr[@]}" -eq 1 ]]; then host="${arr[0]}"; else host="multiple(${#arr[@]})"; fi
    fi

    # Resource outputs (strings, then safe-field for printing)
    local cpu_centi cpu_pct_str rss_sum mem_centi mem_pct_str tasks
    cpu_centi="${cpu_centi_sum[$user]:-0}"
    cpu_pct_str="$(printf '%d.%02d' $((cpu_centi/100)) $((cpu_centi%100)))"
    rss_sum="${rss_kb_sum[$user]:-0}"
    mem_centi=0
    if [[ "$MEM_TOTAL_KB" -gt 0 ]]; then
      mem_centi=$(( rss_sum * 10000 / MEM_TOTAL_KB ))
    fi
    mem_pct_str="$(printf '%d.%02d' $((mem_centi/100)) $((mem_centi%100)))"
    tasks="${tasks_count[$user]:-0}"

    # WHAT aggregated
    local parts=()
    [[ -n "${tty_count[$user]:-}"              && "${tty_count[$user]}"              -gt 0 ]] && parts+=("tty(${tty_count[$user]})")
    [[ -n "${ssh_interactive_count[$user]:-}"  && "${ssh_interactive_count[$user]}"  -gt 0 ]] && parts+=("ssh(${ssh_interactive_count[$user]})")
    [[ -n "${ssh_non_tty_count[$user]:-}"      && "${ssh_non_tty_count[$user]}"      -gt 0 ]] && parts+=("ssh-non-tty(${ssh_non_tty_count[$user]})")
    [[ -n "${sftp_count[$user]:-}"             && "${sftp_count[$user]}"             -gt 0 ]] && parts+=("sftp(${sftp_count[$user]})")
    [[ -n "${vscode_count[$user]:-}"           && "${vscode_count[$user]}"           -gt 0 ]] && parts+=("vscode(${vscode_count[$user]})")
    [[ -n "${jupyter_count[$user]:-}"          && "${jupyter_count[$user]}"          -gt 0 ]] && parts+=("jupyter(${jupyter_count[$user]})")
    [[ -n "${rstudio_count[$user]:-}"          && "${rstudio_count[$user]}"          -gt 0 ]] && parts+=("rstudio(${rstudio_count[$user]})")
    [[ -n "${ftp_count[$user]:-}"              && "${ftp_count[$user]}"              -gt 0 ]] && parts+=("ftp(${ftp_count[$user]})")
    [[ -n "${samba_count[$user]:-}"            && "${samba_count[$user]}"            -gt 0 ]] && parts+=("samba(${samba_count[$user]})")
    [[ -n "${nomachine_count[$user]:-}"        && "${nomachine_count[$user]}"        -gt 0 ]] && parts+=("nomachine(${nomachine_count[$user]})")
    [[ -n "${tmux_attached[$user]:-}"          && "${tmux_attached[$user]}"          -gt 0 ]] && parts+=("tmux-attached(${tmux_attached[$user]})")
    [[ -n "${tmux_detached[$user]:-}"          && "${tmux_detached[$user]}"          -gt 0 ]] && parts+=("tmux-detached(${tmux_detached[$user]})")
    [[ -n "${mosh_count[$user]:-}"             && "${mosh_count[$user]}"             -gt 0 ]] && parts+=("mosh(${mosh_count[$user]})")

    # If using process-based WHEN, append a proc hint (prefer "interesting" command) as proc(<first-word>)
    if [[ "$src" == "process" && -n "$hint_cmd" ]]; then
      local hint
      hint="$(cmd_first_word "$hint_cmd")"
      [[ -n "$hint" ]] && parts+=("proc(${hint})")
    fi

    # Join parts (comma-separated)
    local what
    what="$(IFS=','; echo "${parts[*]}")"

    # --- Safe printable fields ---
    local p_user p_tty p_when p_host p_cpu p_mem p_tasks p_what
    p_user="$(safe_field "$user")"
    p_tty="$(safe_field "$tty_field")"
    p_when="$(safe_field "$when")"
    p_host="$(safe_field "$host")"
    p_cpu="$(safe_field "$cpu_pct_str")"
    p_mem="$(safe_field "$mem_pct_str")"
    p_tasks="$(safe_field "$tasks")"
    p_what="$(safe_field "$what")"

    # Write row to display buffer: TTY, WHEN, HOST, CPU/MEM/TASKS, WHAT
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
      "$p_user" "$p_tty" "$p_when" "$p_host" "$p_cpu" "$p_mem" "$p_tasks" "$p_what" >> "$tmp_disp"

    # Numeric ts as 9th field for sort (keep actual strings; display uses safe fields)
    printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n" \
      "$p_user" "$p_tty" "$p_when" "$p_host" "$p_cpu" "$p_mem" "$p_tasks" "$p_what" "$ts_choice" >> "$tmp_sort"
  done

  sorted="$(mktemp -p "$TMPDIR")"
  sort -t $'\t' -k9,9nr -- "$tmp_sort" > "$sorted"

  final="$(mktemp -p "$TMPDIR")"
  if [[ "$PRINT_HEADER" -eq 1 ]]; then
    printf "USER\tTTY\tWHEN\tHOST\tCPU%%\tMEM%%\tTASKS\tWHAT\n" >> "$final"
  fi
  awk 'BEGIN{FS=OFS="\t"} {print $1,$2,$3,$4,$5,$6,$7,$8}' "$sorted" >> "$final"

  if [[ "$USE_COLUMN" -eq 1 && "$(have column && echo yes || echo no)" == "yes" ]]; then
    column -t -s $'\t' -- "$final"
  else
    cat -- "$final"
  fi

  rm -f -- "$tmp_sort" "$tmp_disp" "$sorted" "$final"
}

# -------------------- Main --------------------
build_pid_host_map_ports
build_ps_snapshot
collect_who
collect_from_ps_snapshot
collect_tmux
emit_rows_sorted_tab

[[ -n "$PS_SNAP_FILE" && -f "$PS_SNAP_FILE" ]] && rm -f -- "$PS_SNAP_FILE"

