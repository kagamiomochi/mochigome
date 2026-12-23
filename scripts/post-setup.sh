#!/usr/bin/env bash

set -e

cleanup() {
    sudo rm -f /etc/sudoers.d/post-setup-tmp
    hyprctl notify 3 2147483647 0 "Initial setup failed. Please run the following commands manually."
    hyprctl notify 3 2147483647 0 "$DOTFILES_DIR/scripts/post-setup.sh"
}
trap cleanup ERR

# Add a hyprpm repository; treat "already installed" as success
hyprpm_add() {
    local url="$1"
    local output

    if output=$(yes | hyprpm add "$url" 2>&1); then
        printf '%s\n' "$output"
    elif [[ "$output" == *"Repository already installed"* ]]; then
        echo "Repository already installed: $url"
    else
        printf '%s\n' "$output" >&2
        return 1
    fi
}

# Install Hyprland plugins
hyprpm update

hyprpm_add "https://github.com/hyprwm/hyprland-plugins"
hyprpm_add "https://github.com/virtcode/hypr-dynamic-cursors"

# Run commands marked with "*" in packages.txt, deferred by setup.sh
POST_COMMANDS_FILE="$HOME/.local/state/mochigome/post-commands.sh"
if [ -f "$POST_COMMANDS_FILE" ]; then
    while IFS= read -r cmd; do
        [ -z "$cmd" ] && continue
        echo "Running: $cmd"
        bash -c "$cmd"
    done < "$POST_COMMANDS_FILE"
fi

# Termination process
sudo rm -f /etc/sudoers.d/post-setup-tmp
mkdir -p "$HOME/.local/state/mochigome/"
touch "$HOME/.local/state/mochigome/setup_done"
hyprctl notify 5 3000 0 "Initial setup is complete"
