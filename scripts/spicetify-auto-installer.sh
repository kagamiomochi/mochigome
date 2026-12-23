#!/usr/bin/env bash

set -e

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

spotify-launcher &

while ! pgrep -f 'spotify' > /dev/null; do
    sleep 1
done

curl -fsSL https://raw.githubusercontent.com/spicetify/cli/main/install.sh -o "$tmp"
sed -i 's/read -r choice < \/dev\/tty/choice=y/' "$tmp"

bash "$tmp"

spicetify config spotify_path "$HOME/.local/share/spotify-launcher/install/usr/share/spotify"
spicetify backup apply

while ! pgrep -f 'spotify' > /dev/null; do
    sleep 1
done

pkill -x spotify
