#!/bin/bash
WALLPAPER_DIR="$HOME/Pictures/Wallpapers"
SWITCHWALL="$HOME/.config/quickshell/ii/scripts/colors/switchwall.sh"
LOCKFILE="/tmp/random_wallpaper.lock"

exec 200>"$LOCKFILE"
flock -n 200 || exit 1

# Ensure awww daemon is running
pgrep -x "awww-daemon" >/dev/null || awww-daemon &

set_wallpaper() {
    local img="$1"
    "$SWITCHWALL" --image "$img" --mode dark
    # Smooth transition with awww
    awww img "$img" --transition-type fade --transition-duration 2.5 --transition-fps 60
}

while true; do
    WALLPAPERS=()
    while IFS= read -r -d '' W; do
        WALLPAPERS+=("$W")
    done < <(find "$WALLPAPER_DIR" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.webp' \) -print0 2>/dev/null)

    if [ ${#WALLPAPERS[@]} -eq 0 ]; then
        sleep 60
        continue
    fi

    # Shuffle and loop through random order
    mapfile -t SHUFFLED < <(printf "%s\0" "${WALLPAPERS[@]}" | sort -zR | tr '\0' '\n')

    for WALLPAPER in "${SHUFFLED[@]}"; do
        set_wallpaper "$WALLPAPER"
        sleep 150
    done
done
