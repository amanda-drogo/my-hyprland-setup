#!/usr/bin/env bash
# ============================================================
#  Hyprland Auto Wallpaper Changer v3.1 — Tagra Edition (Patched)
#  Author  : bmonk (improved by Claude)
#  Folder  : /home/bmonk/Pictures/Wallpapers
#  Interval: 150 seconds (2.5 min) — configurable
#  Engine  : swww (smooth transitions)
#
#  Signals:
#    SIGUSR1  → next wallpaper
#    SIGUSR2  → previous wallpaper
#    SIGTERM  → graceful exit
#
#  Quick commands (after start):
#    kill -SIGUSR1 $(cat /tmp/hypr-wallpaper.pid)   # next
#    kill -SIGUSR2 $(cat /tmp/hypr-wallpaper.pid)   # previous
#    cat /tmp/hypr-current-wallpaper                 # current wallpaper path
# ============================================================

set -uo pipefail
# NOTE: set -e intentionally NOT used — we handle errors explicitly
#       to avoid silent failures in the main loop

# ─────────────────────────────────────────────
#  DEFAULT CONFIG — override via wallpaper.conf
# ─────────────────────────────────────────────
WALLPAPER_DIR="${HOME}/Pictures/Wallpapers"
INTERVAL=150                  # seconds between changes (min: 5)
TRANSITION_TYPE="random"      # none,fade,left,right,top,bottom,wipe,wave,grow,center,outer,random
TRANSITION_STEP=90            # 1–255: higher = slower/smoother
TRANSITION_FRAMERATE=60       # fps during transition
TRANSITION_ANGLE=120          # angle for wipe/wave transitions
LOG_DIR="${HOME}/.local/share/hypr"
LOG_FILE="${LOG_DIR}/wallpaper.log"
LOG_MAX_LINES=1000            # rotate log after this many lines
CURRENT_FILE="/tmp/hypr-current-wallpaper"  # readable by waybar/eww etc.
PID_FILE="/tmp/hypr-wallpaper.pid"

# ─────────────────────────────────────────────
#  LOAD EXTERNAL CONFIG (safe — no arbitrary exec)
# ─────────────────────────────────────────────
CONFIG_FILE="${HOME}/.config/hypr/wallpaper.conf"
if [[ -f "$CONFIG_FILE" ]]; then
    while IFS='=' read -r key value; do
        # Skip comments and empty lines
        [[ "$key" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${key// /}" ]]          && continue

        # Trim only leading/trailing whitespace from key (not internal spaces)
        key="${key#"${key%%[![:space:]]*}"}"
        key="${key%"${key##*[![:space:]]}"}"

        # Trim only leading/trailing whitespace from value (preserves internal spaces)
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"

        # Strip surrounding quotes — supports paths with spaces e.g.:
        #   WALLPAPER_DIR="/home/user/My Wallpapers"
        #   WALLPAPER_DIR='/home/user/My Wallpapers'
        if [[ "${value:0:1}" == '"'  && "${value: -1}" == '"'  ]] || \
           [[ "${value:0:1}" == "'"  && "${value: -1}" == "'"  ]]; then
            value="${value:1:${#value}-2}"
        fi

        # Whitelist — only known safe keys accepted, no arbitrary execution
        case "$key" in
            WALLPAPER_DIR|INTERVAL|TRANSITION_TYPE|TRANSITION_STEP|\
            TRANSITION_FRAMERATE|TRANSITION_ANGLE|LOG_MAX_LINES)
                printf -v "$key" '%s' "$value"
                ;;
        esac
    done < "$CONFIG_FILE"
fi

# ─────────────────────────────────────────────
#  VALIDATE CONFIG VALUES
# ─────────────────────────────────────────────
[[ -z "${WALLPAPER_DIR:-}" ]]          && WALLPAPER_DIR="${HOME}/Pictures/Wallpapers"
[[ "${INTERVAL}" =~ ^[0-9]+$ ]]        || INTERVAL=150
(( INTERVAL < 5 ))                     && INTERVAL=5
[[ "${TRANSITION_STEP}" =~ ^[0-9]+$ ]] || TRANSITION_STEP=90
[[ "${TRANSITION_FRAMERATE}" =~ ^[0-9]+$ ]] || TRANSITION_FRAMERATE=60
[[ "${TRANSITION_ANGLE}" =~ ^[0-9]+$ ]] || TRANSITION_ANGLE=120
[[ "${LOG_MAX_LINES}" =~ ^[0-9]+$ ]]   || LOG_MAX_LINES=1000

VALID_TRANSITIONS=(none fade left right top bottom wipe wave grow center outer random)
is_valid_transition=0
for t in "${VALID_TRANSITIONS[@]}"; do
    [[ "$TRANSITION_TYPE" == "$t" ]] && is_valid_transition=1 && break
done
(( is_valid_transition == 0 )) && TRANSITION_TYPE="random"

# ─────────────────────────────────────────────
#  SETUP DIRS
# ─────────────────────────────────────────────
mkdir -p "$LOG_DIR"

# ─────────────────────────────────────────────
#  LOGGING
# ─────────────────────────────────────────────
log() {
    local level="${1:-INFO}"
    shift
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] [${level}] $*"
    echo "$msg"
    echo "$msg" >> "$LOG_FILE" 2>/dev/null || true
}

log_info()  { log "INFO " "$@"; }
log_warn()  { log "WARN " "$@"; }
log_error() { log "ERROR" "$@"; }

# Rotate log if too long
rotate_log() {
    if [[ -f "$LOG_FILE" ]]; then
        local lines
        lines=$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)
        if (( lines > LOG_MAX_LINES )); then
            tail -n $(( LOG_MAX_LINES / 2 )) "$LOG_FILE" > "${LOG_FILE}.tmp" \
                && mv "${LOG_FILE}.tmp" "$LOG_FILE"
            log_info "Log rotated (was ${lines} lines)"
        fi
    fi
}

# ─────────────────────────────────────────────
#  SIGNAL HANDLING
# ─────────────────────────────────────────────
SIGNAL_ACTION=""   # "", "next", "prev"

cleanup() {
    log_info "Shutting down (PID: $$)"
    rm -f "$PID_FILE"
    exit 0
}

sig_next() {
    SIGNAL_ACTION="next"
    log_info "SIGUSR1 → next wallpaper"
}

sig_prev() {
    SIGNAL_ACTION="prev"
    log_info "SIGUSR2 → previous wallpaper"
}

trap cleanup  SIGINT SIGTERM
trap sig_next SIGUSR1
trap sig_prev SIGUSR2

# ─────────────────────────────────────────────
#  PID MANAGEMENT
# ─────────────────────────────────────────────
verify_pid_is_ours() {
    local pid="$1"
    [[ -f "/proc/${pid}/cmdline" ]] || return 1
    local cmdline
    cmdline=$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || echo "")
    [[ "$cmdline" == *"hypr-wallpaper"* ]]
}

if [[ -f "$PID_FILE" ]]; then
    OLD_PID=$(cat "$PID_FILE" 2>/dev/null || echo "")
    if [[ -n "$OLD_PID" ]] && kill -0 "$OLD_PID" 2>/dev/null; then
        if verify_pid_is_ours "$OLD_PID"; then
            log_info "Stopping existing instance (PID $OLD_PID)..."
            kill "$OLD_PID" 2>/dev/null || true
            sleep 1
            if kill -0 "$OLD_PID" 2>/dev/null; then
                log_warn "Force killing old instance..."
                kill -9 "$OLD_PID" 2>/dev/null || true
                sleep 0.3
            fi
        else
            log_warn "Stale PID file (PID $OLD_PID is not our process). Cleaning up."
        fi
    fi
    rm -f "$PID_FILE"
fi
echo $$ > "$PID_FILE"

# ─────────────────────────────────────────────
#  DEPENDENCY CHECKS
# ─────────────────────────────────────────────
if ! command -v swww &>/dev/null; then
    log_error "'swww' not found."
    log_error "Install: paru -S swww  OR  yay -S swww  OR  sudo pacman -S swww"
    rm -f "$PID_FILE"
    exit 1
fi

if [[ ! -d "$WALLPAPER_DIR" ]]; then
    log_error "Wallpaper directory not found: $WALLPAPER_DIR"
    log_error "Create it: mkdir -p \"$WALLPAPER_DIR\""
    rm -f "$PID_FILE"
    exit 1
fi

# ─────────────────────────────────────────────
#  SWWW DAEMON INIT (version-aware)
# ─────────────────────────────────────────────
init_swww() {
    if pgrep -x "awww-daemon" >/dev/null 2>&1; then
        log_info "awww-daemon already running"
        return 0
    fi

    if command -v awww-daemon &>/dev/null; then
        log_info "Starting awww-daemon (v0.9+ mode)"
        awww-daemon >>"$LOG_FILE" 2>&1 &
        sleep 0.8
    else
        log_info "Starting swww (legacy init mode)"
        awww init >>"$LOG_FILE" 2>&1 || {
            log_warn "awww init returned error — will try to continue anyway"
        }
        sleep 0.5
    fi

    # Confirm daemon is up
    if ! pgrep -x "awww-daemon" >/dev/null 2>&1; then
        log_warn "awww-daemon may not have started — transitions might fail"
    fi
}

init_swww

# ─────────────────────────────────────────────
#  SCAN WALLPAPERS
# ─────────────────────────────────────────────
WALLPAPERS=()

scan_wallpapers() {
    mapfile -d '' -t WALLPAPERS < <(
        find "$WALLPAPER_DIR" -type f \( \
            -iname "*.jpg"  -o -iname "*.jpeg" \
            -o -iname "*.png"  -o -iname "*.webp" \
            -o -iname "*.bmp"  -o -iname "*.gif" \
            -o -iname "*.tiff" -o -iname "*.tif" \
        \) -print0 2>/dev/null | sort -z
    )
}

scan_wallpapers

if [[ ${#WALLPAPERS[@]} -eq 0 ]]; then
    log_error "No images found in: $WALLPAPER_DIR"
    log_error "Supported: jpg jpeg png webp bmp gif tiff"
    rm -f "$PID_FILE"
    exit 1
fi

log_info "Found ${#WALLPAPERS[@]} wallpapers | Interval: ${INTERVAL}s | Transition: $TRANSITION_TYPE"
log_info "PID: $$ | next: kill -SIGUSR1 $$ | prev: kill -SIGUSR2 $$"
log_info "Current wallpaper path: $CURRENT_FILE"

# ─────────────────────────────────────────────
#  FISHER-YATES SHUFFLE
# ─────────────────────────────────────────────
shuffle_wallpapers() {
    local i j tmp
    for (( i = ${#WALLPAPERS[@]} - 1; i > 0; i-- )); do
        j=$(( RANDOM % (i + 1) ))
        tmp="${WALLPAPERS[$i]}"
        WALLPAPERS[$i]="${WALLPAPERS[$j]}"
        WALLPAPERS[$j]="$tmp"
    done
}

shuffle_wallpapers

# ─────────────────────────────────────────────
#  TRANSITION POSITIONS (for grow/center/wipe)
# ─────────────────────────────────────────────
TRANS_POSITIONS=(center top left right bottom top-left top-right bottom-left bottom-right)

# ─────────────────────────────────────────────
#  SET WALLPAPER
# ─────────────────────────────────────────────
set_wallpaper() {
    local img="$1"

    if [[ ! -f "$img" ]]; then
        log_warn "File not found, skipping: $img"
        return 1
    fi

    local pos="${TRANS_POSITIONS[$(( RANDOM % ${#TRANS_POSITIONS[@]} ))]}"

    if awww img "$img" \
        --transition-type   "$TRANSITION_TYPE" \
        --transition-step   "$TRANSITION_STEP" \
        --transition-fps    "$TRANSITION_FRAMERATE" \
        --transition-angle  "$TRANSITION_ANGLE" \
        --transition-pos    "$pos" \
        >>"$LOG_FILE" 2>&1
    then
        # Save current wallpaper path (for waybar/eww/rofi etc.)
        echo "$img" > "$CURRENT_FILE"
        return 0
    else
        log_warn "awww img failed for: $(basename "$img")"
        return 1
    fi
}

# ─────────────────────────────────────────────
#  SET FIRST WALLPAPER
# ─────────────────────────────────────────────
INDEX=0

if set_wallpaper "${WALLPAPERS[$INDEX]}"; then
    log_info "Now showing [1/${#WALLPAPERS[@]}]: $(basename "${WALLPAPERS[$INDEX]}")"
else
    log_warn "Failed to set first wallpaper"
fi

# ─────────────────────────────────────────────
#  MAIN LOOP
# ─────────────────────────────────────────────
CYCLE_COUNT=0

while true; do
    # Sleep in 1-second ticks so signals respond quickly
    elapsed=0
    while (( elapsed < INTERVAL )); do
        sleep 1
        (( elapsed++ ))

        # Handle signal
        if [[ -n "$SIGNAL_ACTION" ]]; then
            action="$SIGNAL_ACTION"
            SIGNAL_ACTION=""
            case "$action" in
                next) break ;;
                prev)
                    # Go back two steps (loop will +1 later)
                    INDEX=$(( (INDEX - 2 + ${#WALLPAPERS[@]}) % ${#WALLPAPERS[@]} ))
                    break
                    ;;
            esac
        fi
    done

    # Advance index
    INDEX=$(( (INDEX + 1) % ${#WALLPAPERS[@]} ))

    # Full cycle done — rescan + reshuffle
    if [[ "$INDEX" -eq 0 ]]; then
        (( CYCLE_COUNT++ ))
        log_info "Cycle #${CYCLE_COUNT} complete — rescanning and reshuffling"
        rotate_log
        scan_wallpapers
        if [[ ${#WALLPAPERS[@]} -eq 0 ]]; then
            log_error "No wallpapers found after rescan! Waiting 30s..."
            sleep 30
            continue
        fi
        shuffle_wallpapers
    fi

    if set_wallpaper "${WALLPAPERS[$INDEX]}"; then
        log_info "[$(( INDEX + 1 ))/${#WALLPAPERS[@]}] $(basename "${WALLPAPERS[$INDEX]}")"
    fi
done
