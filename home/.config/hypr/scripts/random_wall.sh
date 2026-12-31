#!/bin/bash

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)

WALLPAPER_DIR="${SCRIPT_DIR}/../wallpapers"
FALLBACK_DIRS=(
    "/usr/share/wallpapers"
    "/usr/share/backgrounds"
)

if ! pgrep -x "awww-daemon" > /dev/null; then
    awww-daemon &
    sleep 0.5
fi

IMAGE_EXTENSIONS=(
    -name "*.jpg" -o
    -name "*.jpeg" -o
    -name "*.png" -o
    -name "*.gif" -o
    -name "*.pbm" -o
    -name "*.pgm" -o
    -name "*.ppm" -o
    -name "*.tga" -o
    -name "*.tif" -o
    -name "*.tiff" -o
    -name "*.webp" -o
    -name "*.bmp" -o
    -name "*.ff"
)

mapfile -t PICS < <(
    find "$WALLPAPER_DIR" -type f \( "${IMAGE_EXTENSIONS[@]}" \) 2>/dev/null
)

if [ ${#PICS[@]} -eq 0 ]; then
    echo "No images found in $WALLPAPER_DIR, falling back..."

    for DIR in "${FALLBACK_DIRS[@]}"; do
        mapfile -t FOUND < <(
            find "$DIR" -type f \( "${IMAGE_EXTENSIONS[@]}" \) 2>/dev/null
        )

        PICS+=("${FOUND[@]}")
    done
fi

if [ ${#PICS[@]} -eq 0 ]; then
    echo "No images found in any directory"
    exit 1
fi

RANDOM_PIC=${PICS[RANDOM % ${#PICS[@]}]}

CURSOR=$(hyprctl cursorpos | tr -d ' ')
X=$(echo "$CURSOR" | cut -d',' -f1)
Y=$(echo "$CURSOR" | cut -d',' -f2)

HEIGHT=$(hyprctl monitors -j | jq '.[] | select(.focused==true) | .height')

NEW_Y=$((HEIGHT - Y))

awww img "$RANDOM_PIC" --transition-fps 60 --transition-bezier 0.3,0.0,0.0,0.8 --transition-pos "${X},${NEW_Y}" --transition-type grow
