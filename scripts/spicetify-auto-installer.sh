tmp=$(mktemp)

curl -fsSL \
  https://raw.githubusercontent.com/spicetify/cli/main/install.sh \
  -o "$tmp"
sed -i 's/read -r choice < \/dev\/tty/choice=y/' "$tmp"

sh "$tmp"
rm -f "$tmp"
spicetify config spotify_path "$HOME/.local/share/spotify-launcher/install/usr/share/spotify"
spicetify backup apply
