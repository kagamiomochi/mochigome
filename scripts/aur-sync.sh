
#!/usr/bin/env bash

set -euo pipefail

INPUT="${1:-packages.txt}"

if [[ ! -f "$INPUT" ]]; then
    echo "[ERROR] File not found: $INPUT"
    exit 1
fi

for cmd in pacman curl jq; do
    command -v "$cmd" >/dev/null || {
        echo "[ERROR] Missing dependency: $cmd"
        exit 1
    }
done

# Backup original file
BACKUP="${INPUT}.bak.$(date +%Y%m%d-%H%M%S)"
cp -p -- "$INPUT" "$BACKUP"

echo " AUR Package Synchronization"
echo "[INFO] Input  : $INPUT"
echo "[INFO] Backup : $BACKUP"
echo

# Temporary file in the same directory
TEMP=$(mktemp "${INPUT}.XXXXXX")
trap 'rm -f "$TEMP"' EXIT

declare -A CACHE

ADDED=0
REMOVED=0
UNCHANGED=0
UNKNOWN=0
SKIPPED=0

while IFS= read -r LINE || [[ -n "$LINE" ]]; do

    if [[ "$LINE" =~ ^([[:space:]]*)([a-zA-Z0-9@._+-]+)([[:space:]]+#AUR)?([[:space:]]*)$ ]]; then

        PREFIX="${BASH_REMATCH[1]}"
        PACKAGE="${BASH_REMATCH[2]}"
        MARKER="${BASH_REMATCH[3]}"
        SUFFIX="${BASH_REMATCH[4]}"

        if [[ -z "${CACHE[$PACKAGE]+exists}" ]]; then
            echo -n "[CHECK] $PACKAGE ... "

            if pacman -Si "$PACKAGE" >/dev/null 2>&1; then
                CACHE[$PACKAGE]="official"
            
            elif pacman -Sg "$PACKAGE" 2>/dev/null | grep -q .; then
                CACHE[$PACKAGE]="official"
            
            else
                RESPONSE=$(curl -fsS --max-time 10 \
                    "https://aur.archlinux.org/rpc/v5/info/$PACKAGE" \
                    2>/dev/null || true)
            
                if [[ -z "$RESPONSE" ]]; then
                    CACHE[$PACKAGE]="unknown"
                elif jq -e '.resultcount > 0' <<< "$RESPONSE" >/dev/null 2>&1; then
                    CACHE[$PACKAGE]="aur"
                else
                    CACHE[$PACKAGE]="unknown"
                fi
            fi
        else
            echo -n "[CACHE] $PACKAGE ... "
        fi

        case "${CACHE[$PACKAGE]}" in
            aur)
                if [[ -z "$MARKER" ]]; then
                    printf '%s%s #AUR%s\n' "$PREFIX" "$PACKAGE" "$SUFFIX" >> "$TEMP"
                    echo "[ADD] AUR"
                    ((ADDED+=1))
                else
                    printf '%s\n' "$LINE" >> "$TEMP"
                    echo "[SKIP] Already marked"
                    ((UNCHANGED+=1))
                fi
                ;;

            official)
                if [[ -n "$MARKER" ]]; then
                    printf '%s%s%s\n' "$PREFIX" "$PACKAGE" "$SUFFIX" >> "$TEMP"
                    echo "[REMOVE] Official repository"
                    ((REMOVED+=1))
                else
                    printf '%s\n' "$LINE" >> "$TEMP"
                    echo "[SKIP] Official repository"
                    ((UNCHANGED+=1))
                fi
                ;;

            *)
                printf '%s\n' "$LINE" >> "$TEMP"
                echo "[WARN] Unknown / API error"
                ((UNKNOWN+=1))
                ;;
        esac

    else
        printf '%s\n' "$LINE" >> "$TEMP"
        ((SKIPPED+=1))
    fi

done < "$INPUT"

# Overwrite original file
mv -f -- "$TEMP" "$INPUT"
trap - EXIT

echo
echo " Synchronization Complete"
echo "[ADD]      $ADDED"
echo "[REMOVE]   $REMOVED"
echo "[UNCHANGED] $UNCHANGED"
echo "[UNKNOWN]  $UNKNOWN"
echo "[SKIPPED]  $SKIPPED"
echo
echo "[BACKUP] $BACKUP"
echo "[OUTPUT] $INPUT"
