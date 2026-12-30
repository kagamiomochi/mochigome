#!/bin/bash

set -euo pipefail

# ============================================================
# Bootstrap (supports: curl -fsSL <raw url>/setup.sh | bash)
# ============================================================

MOCHIGOME_REPO_URL="${MOCHIGOME_REPO:-https://github.com/kagamiomochi/mochigome.git}"
MOCHIGOME_CLONE_DIR="${MOCHIGOME_DIR:-$HOME/mochigome}"

# Directory of this script. Stays empty when the script is piped (curl | bash).
SCRIPT_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

# Wrapped in a function so a truncated download cannot run half a block.
bootstrap() {
    echo "mochigome: not running from a repository checkout. Bootstrapping..."

    if ! command -v pacman &>/dev/null; then
        echo "Error: pacman not found. Only Arch Linux based systems are supported." >&2
        exit 1
    fi

    # The package selector is interactive, so a terminal is required.
    if ! { : </dev/tty; } 2>/dev/null; then
        echo "Error: no terminal available. Run this from an interactive terminal." >&2
        exit 1
    fi

    if ! command -v git &>/dev/null; then
        echo "git not found. Installing git..."
        sudo pacman -S --needed --noconfirm git \
            || sudo pacman -Syu --needed --noconfirm git
    fi

    if [ -d "$MOCHIGOME_CLONE_DIR/.git" ]; then
        echo "Updating existing clone: $MOCHIGOME_CLONE_DIR"
        git -C "$MOCHIGOME_CLONE_DIR" pull --ff-only \
            || echo "Warning: could not update the clone. Continuing with the current version."
    elif [ -n "$(ls -A "$MOCHIGOME_CLONE_DIR" 2>/dev/null)" ]; then
        echo "Error: $MOCHIGOME_CLONE_DIR exists and is not a git repository." >&2
        echo "Remove it, or set MOCHIGOME_DIR to another path." >&2
        exit 1
    else
        echo "Cloning $MOCHIGOME_REPO_URL -> $MOCHIGOME_CLONE_DIR"
        git clone "$MOCHIGOME_REPO_URL" "$MOCHIGOME_CLONE_DIR"
    fi

    if [ ! -f "$MOCHIGOME_CLONE_DIR/setup.sh" ] || [ ! -f "$MOCHIGOME_CLONE_DIR/packages.txt" ]; then
        echo "Error: $MOCHIGOME_CLONE_DIR does not look like a mochigome checkout." >&2
        exit 1
    fi

    # Hand over to the cloned copy. stdin is the tty so the selector works.
    exec bash "$MOCHIGOME_CLONE_DIR/setup.sh" "$@" </dev/tty
}

# Running as root would put everything under root's HOME.
if [ "$(id -u)" -eq 0 ]; then
    echo "Error: do not run this as root. Run it as a normal user with sudo access." >&2
    exit 1
fi

if [ -z "$SCRIPT_DIR" ] || [ ! -f "$SCRIPT_DIR/packages.txt" ]; then
    bootstrap "$@"
fi

sudo -v
(while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done) &
SUDO_KEEPALIVE_PID=$!

BUILD_DIR=""
LOG_FILE="/tmp/mochigome-setup_$(date +%s).log"
: > "$LOG_FILE"

cleanup() {
    if [ "${SELECTOR_ACTIVE:-false}" = true ]; then
        if [ -n "${SELECTOR_OLD_STTY:-}" ]; then
            stty "$SELECTOR_OLD_STTY" 2>/dev/null || stty sane 2>/dev/null || true
        else
            stty sane 2>/dev/null || true
        fi
        tput cnorm 2>/dev/null || true
        tput rmcup 2>/dev/null || true
    fi
    kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    [ -n "$BUILD_DIR" ] && rm -rf "$BUILD_DIR"
    reset_screen 2>/dev/null || true
}
trap cleanup EXIT

PACKAGES_FILE="$SCRIPT_DIR/packages.txt"

if [ ! -f "$PACKAGES_FILE" ]; then
    echo "Error: $PACKAGES_FILE not found."
    exit 1
fi

# ============================================================
# Package Selection
# ============================================================

# Parsed entries.  PK_KIND is one of:
#   cat  : a category heading ("#", "##", ...)
#   pkg  : a normal package installed with paru
#   cmd  : "[display name], command" run with bash after the packages before it
#   post : "*[display name], command" deferred to post-setup.sh, which runs
#          after the first login (before its termination process)
declare -a PK_KIND=()
declare -a PK_DEPTH=()
declare -a PK_NAME=()
declare -a PK_CMD=()
declare -a PK_SEL=()

SEL_CURSOR=0
SEL_OFFSET=0

SELECTOR_ACTIVE=false
SELECTOR_OLD_STTY=""

parse_packages() {
    local file="$1"
    local line name cmd depth
    local current_depth=0

    PK_KIND=()
    PK_DEPTH=()
    PK_NAME=()
    PK_CMD=()
    PK_SEL=()

    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"

        # Trim leading and trailing whitespace.
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [ -z "$line" ] && continue

        if [[ "$line" =~ ^(#+)[[:space:]]*(.*)$ ]]; then
            depth=${#BASH_REMATCH[1]}
            name="${BASH_REMATCH[2]}"
            name="${name%"${name##*[![:space:]]}"}"
            name="${name#"${name%%[![:space:]]*}"}"
            [ -z "$name" ] && continue

            PK_KIND+=("cat")
            PK_DEPTH+=("$depth")
            PK_NAME+=("$name")
            PK_CMD+=("")
            PK_SEL+=(0)
            current_depth=$depth
        elif [[ "$line" =~ ^(\*?)\[([^]]+)\][[:space:]]*,[[:space:]]*(.*)$ ]]; then
            name="${BASH_REMATCH[2]}"
            cmd="${BASH_REMATCH[3]}"
            name="${name#"${name%%[![:space:]]*}"}"
            name="${name%"${name##*[![:space:]]}"}"

            # Entries marked with '*' (e.g. "*[name]") are deferred to post-setup.sh.
            if [ -n "${BASH_REMATCH[1]}" ]; then
                PK_KIND+=("post")
            else
                PK_KIND+=("cmd")
            fi
            PK_DEPTH+=($((current_depth + 1)))
            PK_NAME+=("$name")
            PK_CMD+=("$cmd")
            PK_SEL+=(1)
        else
            # Drop trailing notes such as "#AUR".
            if [[ "$line" =~ ^(.*[^[:space:]])[[:space:]]+#.*$ ]]; then
                line="${BASH_REMATCH[1]}"
            fi

            PK_KIND+=("pkg")
            PK_DEPTH+=($((current_depth + 1)))
            PK_NAME+=("$line")
            PK_CMD+=("")
            PK_SEL+=(1)
        fi
    done < "$file"
}

# Return 0 (none selected), 1 (all selected) or 2 (partial) for a category.
category_state() {
    local idx="$1"
    local j total=0 selected=0

    for ((j = idx + 1; j < ${#PK_KIND[@]}; j++)); do
        if [ "${PK_KIND[$j]}" = "cat" ] && [ "${PK_DEPTH[$j]}" -le "${PK_DEPTH[$idx]}" ]; then
            break
        fi
        if [ "${PK_KIND[$j]}" != "cat" ]; then
            total=$((total + 1))
            if [ "${PK_SEL[$j]}" = 1 ]; then
                selected=$((selected + 1))
            fi
        fi
    done

    if [ "$total" -eq 0 ] || [ "$selected" -eq 0 ]; then
        echo 0
    elif [ "$selected" -eq "$total" ]; then
        echo 1
    else
        echo 2
    fi
}

toggle_current_entry() {
    local idx="$SEL_CURSOR"
    local j target state

    if [ "${PK_KIND[$idx]}" = "cat" ]; then
        state=$(category_state "$idx")
        if [ "$state" = 1 ]; then
            target=0
        else
            target=1
        fi
        for ((j = idx + 1; j < ${#PK_KIND[@]}; j++)); do
            if [ "${PK_KIND[$j]}" = "cat" ] && [ "${PK_DEPTH[$j]}" -le "${PK_DEPTH[$idx]}" ]; then
                break
            fi
            if [ "${PK_KIND[$j]}" != "cat" ]; then
                PK_SEL[$j]=$target
            fi
        done
    else
        if [ "${PK_SEL[$idx]}" = 1 ]; then
            PK_SEL[$idx]=0
        else
            PK_SEL[$idx]=1
        fi
    fi
}

set_all_selected() {
    local value="$1"
    local i

    for i in "${!PK_KIND[@]}"; do
        if [ "${PK_KIND[$i]}" != "cat" ]; then
            PK_SEL[$i]=$value
        fi
    done
}

count_selectable() {
    local i count=0

    for i in "${!PK_KIND[@]}"; do
        if [ "${PK_KIND[$i]}" != "cat" ]; then
            count=$((count + 1))
        fi
    done
    echo "$count"
}

count_selected() {
    local i count=0

    for i in "${!PK_KIND[@]}"; do
        if [ "${PK_KIND[$i]}" != "cat" ] && [ "${PK_SEL[$i]}" = 1 ]; then
            count=$((count + 1))
        fi
    done
    echo "$count"
}

format_entry() {
    local idx="$1"
    local indent=$(( (PK_DEPTH[idx] - 1) * 2 ))
    local prefix="" mark=""

    printf -v prefix '%*s' "$indent" ""

    if [ "${PK_KIND[$idx]}" = "cat" ]; then
        case "$(category_state "$idx")" in
            1) mark="[x]" ;;
            2) mark="[-]" ;;
            *) mark="[ ]" ;;
        esac
    else
        if [ "${PK_SEL[$idx]}" = 1 ]; then
            mark="[x]"
        else
            mark="[ ]"
        fi
    fi

    printf '%s%s %s' "$prefix" "$mark" "${PK_NAME[$idx]}"
}

draw_selector() {
    local rows cols list_top=3 list_height row idx line max_width
    local total selected title help footer

    rows=$(tput lines 2>/dev/null || echo 24)
    cols=$(tput cols 2>/dev/null || echo 80)
    [ "$rows" -lt 6 ] && rows=6
    [ "$cols" -lt 20 ] && cols=20
    max_width=$((cols - 1))
    list_height=$((rows - list_top - 2))
    [ "$list_height" -lt 1 ] && list_height=1

    # Keep the cursor inside the visible window.
    if [ "$SEL_CURSOR" -lt "$SEL_OFFSET" ]; then
        SEL_OFFSET=$SEL_CURSOR
    fi
    if [ "$SEL_CURSOR" -ge $((SEL_OFFSET + list_height)) ]; then
        SEL_OFFSET=$((SEL_CURSOR - list_height + 1))
    fi
    local max_offset=$(( ${#PK_KIND[@]} - list_height ))
    [ "$max_offset" -lt 0 ] && max_offset=0
    [ "$SEL_OFFSET" -gt "$max_offset" ] && SEL_OFFSET=$max_offset

    total=$(count_selectable)
    selected=$(count_selected)

    title="  Select packages to install"
    help="  ↑/↓: move  Space: toggle  a: all  n: none  Enter: install  q: quit"
    footer=$(printf '  Selected: %d / %d' "$selected" "$total")
    [ "${#title}" -gt "$max_width" ] && title="${title:0:max_width}"
    [ "${#help}" -gt "$max_width" ] && help="${help:0:max_width}"
    [ "${#footer}" -gt "$max_width" ] && footer="${footer:0:max_width}"

    printf '\033[H'
    printf '%s\033[K\n' "$title"
    printf '%s\033[K\n' "$help"
    printf '\033[K\n'

    for ((row = 0; row < list_height; row++)); do
        idx=$((SEL_OFFSET + row))
        if [ "$idx" -lt "${#PK_KIND[@]}" ]; then
            line=$(format_entry "$idx")
            if [ "${#line}" -gt "$max_width" ]; then
                line="${line:0:max_width}"
            fi
            if [ "$idx" -eq "$SEL_CURSOR" ]; then
                printf '\033[7m%-*s\033[0m\033[K\n' "$max_width" "$line"
            elif [ "${PK_KIND[$idx]}" = "cat" ]; then
                printf '\033[1m%-*s\033[0m\033[K\n' "$max_width" "$line"
            else
                printf '%-*s\033[K\n' "$max_width" "$line"
            fi
        else
            printf '\033[K\n'
        fi
    done

    printf '\033[K\n'
    printf '%s\033[K' "$footer"
}

read_selector_key() {
    local k k2 k3

    KEY=""
    IFS= read -rsn1 k || { KEY=EOF; return; }

    if [ -z "$k" ]; then
        KEY=ENTER
        return
    fi

    if [ "$k" = $'\x1b' ]; then
        if ! IFS= read -rsn1 -t 0.05 k2; then
            KEY=ESC
            return
        fi
        if [ "$k2" = "[" ]; then
            if ! IFS= read -rsn1 -t 0.05 k3; then
                KEY=ESC
                return
            fi
            case "$k3" in
                A) KEY=UP ;;
                B) KEY=DOWN ;;
                C) KEY=RIGHT ;;
                D) KEY=LEFT ;;
                H) KEY=HOME ;;
                F) KEY=END ;;
                1) IFS= read -rsn1 -t 0.05 _ || true; KEY=HOME ;;
                4) IFS= read -rsn1 -t 0.05 _ || true; KEY=END ;;
                5) IFS= read -rsn1 -t 0.05 _ || true; KEY=PGUP ;;
                6) IFS= read -rsn1 -t 0.05 _ || true; KEY=PGDN ;;
                *) KEY=UNKNOWN ;;
            esac
        else
            KEY=ESC
        fi
    else
        case "$k" in
            " ") KEY=SPACE ;;
            a|A) KEY=ALL ;;
            n|N) KEY=NONE ;;
            q|Q) KEY=QUIT ;;
            j|J) KEY=DOWN ;;
            k|K) KEY=UP ;;
            g) KEY=HOME ;;
            G) KEY=END ;;
            *) KEY=UNKNOWN ;;
        esac
    fi
}

selector_restore() {
    [ "${SELECTOR_ACTIVE:-false}" = true ] || return 0
    if [ -n "${SELECTOR_OLD_STTY:-}" ]; then
        stty "$SELECTOR_OLD_STTY" 2>/dev/null || stty sane 2>/dev/null || true
    else
        stty sane 2>/dev/null || true
    fi
    tput cnorm 2>/dev/null || true
    tput rmcup 2>/dev/null || true
    SELECTOR_ACTIVE=false
}

select_packages() {
    if [ "${#PK_KIND[@]}" -eq 0 ]; then
        return 0
    fi

    SELECTOR_OLD_STTY=$(stty -g 2>/dev/null || true)
    SELECTOR_ACTIVE=true
    tput smcup 2>/dev/null || true
    tput clear 2>/dev/null || true
    tput civis 2>/dev/null || true
    stty -echo -icanon min 1 time 0 2>/dev/null || true
    trap 'selector_restore; exit 130' INT TERM

    local running=true
    while $running; do
        draw_selector
        read_selector_key

        case "$KEY" in
            UP)
                if [ "$SEL_CURSOR" -gt 0 ]; then
                    SEL_CURSOR=$((SEL_CURSOR - 1))
                fi
                ;;
            DOWN)
                if [ "$SEL_CURSOR" -lt $((${#PK_KIND[@]} - 1)) ]; then
                    SEL_CURSOR=$((SEL_CURSOR + 1))
                fi
                ;;
            PGUP)
                SEL_CURSOR=$((SEL_CURSOR - 10))
                [ "$SEL_CURSOR" -lt 0 ] && SEL_CURSOR=0
                ;;
            PGDN)
                SEL_CURSOR=$((SEL_CURSOR + 10))
                [ "$SEL_CURSOR" -ge "${#PK_KIND[@]}" ] && SEL_CURSOR=$((${#PK_KIND[@]} - 1))
                ;;
            HOME)
                SEL_CURSOR=0
                ;;
            END)
                SEL_CURSOR=$((${#PK_KIND[@]} - 1))
                ;;
            SPACE)
                toggle_current_entry
                ;;
            ALL)
                set_all_selected 1
                ;;
            NONE)
                set_all_selected 0
                ;;
            ENTER)
                running=false
                ;;
            QUIT|ESC|EOF)
                trap - INT TERM
                selector_restore
                echo "Package selection cancelled."
                exit 0
                ;;
        esac
    done

    trap - INT TERM
    selector_restore
}

# ============================================================
# Progress Indicator
# ============================================================
TOTAL_STEPS=11
CURRENT_STEP=0
BAR_WIDTH=20
SPIN='_oO'
LOG_LAST_LINE=0
SCREEN_INITIALIZED=false

# Construct a bar string (argument: percent)
render_bar() {
    local percent="$1"
    local filled=$(( percent * BAR_WIDTH / 100 ))
    local empty=$(( BAR_WIDTH - filled ))
    printf '%s%s' "$(printf '#%.0s' $(seq 1 "$filled") 2>/dev/null)" "$(printf -- '-%.0s' $(seq 1 "$empty") 2>/dev/null)"
}

# Set up the terminal: reserve the bottom lines for a fixed box,
# and make everything above it a scrolling region.
init_screen() {
    TERM_LINES=$(tput lines 2>/dev/null || echo 24)
    BOX_HEIGHT=3                                  # top border / content / bottom border
    REGION_BOTTOM=$((TERM_LINES - BOX_HEIGHT - 1))  # -1 leaves a blank separator line
    BOX_TOP=$((REGION_BOTTOM + 2))

    clear
    printf '\033[1;%dr' "$REGION_BOTTOM"   # set scroll region to rows 1..REGION_BOTTOM
    tput cup 0 0
    SCREEN_INITIALIZED=true
}

# Restore normal terminal behavior (full-screen scrolling again).
reset_screen() {
    $SCREEN_INITIALIZED || return 0
    printf '\033[r'   # reset scroll region to the whole screen
    tput cup $((TERM_LINES - 1)) 0
    echo ""
    SCREEN_INITIALIZED=false
}

# Append one line to the scrolling history area (log + completed steps).
# Printing a newline while the cursor sits on the region's bottom row
# scrolls only that region, leaving the fixed box untouched.
append_history() {
    tput cup $((REGION_BOTTOM - 1)) 0
    printf '%s\033[K\n' "$1"
}

# Read any new lines appended to LOG_FILE since the last check and
# push them into the scrolling history area.
flush_new_log_lines() {
    local total_lines
    total_lines=$(wc -l < "$LOG_FILE" 2>/dev/null || echo 0)
    if [ "$total_lines" -gt "$LOG_LAST_LINE" ]; then
        while IFS= read -r line; do
            append_history "$line"
        done < <(sed -n "$((LOG_LAST_LINE + 1)),${total_lines}p" "$LOG_FILE")
        LOG_LAST_LINE=$total_lines
    fi
}

# Redraw the fixed box at the bottom of the screen (outside the scroll region).
draw_box() {
    local msg="$1" spin_char="$2" percent="$3" bar="$4"
    local box_text=" [$CURRENT_STEP/$TOTAL_STEPS] [$bar] ${percent}% $spin_char $msg "
    local box_len=${#box_text}
    local border
    border=$(printf '─%.0s' $(seq 1 "$box_len"))

    tput cup $((BOX_TOP - 1)) 0; printf '┌%s┐\033[K' "$border"
    tput cup $((BOX_TOP))     0; printf '│%s│\033[K' "$box_text"
    tput cup $((BOX_TOP + 1)) 0; printf '└%s┘\033[K' "$border"
}

# Execute one step, keep the fixed box updated, and stream log output
# into the scrolling area above it.
# Usage: run_step "Display Message" command...
run_step() {
    local msg="$1"
    shift
    CURRENT_STEP=$((CURRENT_STEP + 1))
    local percent=$(( CURRENT_STEP * 100 / TOTAL_STEPS ))
    local bar
    bar=$(render_bar "$percent")

    {
        echo ""
        echo "===== [$CURRENT_STEP/$TOTAL_STEPS] $msg ====="
    } >> "$LOG_FILE"

    ( "$@" >> "$LOG_FILE" 2>&1 ) &
    local pid=$!
    local i=0

    while kill -0 "$pid" 2>/dev/null; do
        i=$(( (i + 1) % ${#SPIN} ))
        flush_new_log_lines
        draw_box "$msg" "${SPIN:$i:1}" "$percent" "$bar"
        sleep 0.1
    done

    wait "$pid"
    local status=$?
    flush_new_log_lines

    if [ $status -eq 0 ]; then
        append_history "✔ [$CURRENT_STEP/$TOTAL_STEPS] $msg"
        draw_box "$msg" "✔" "$percent" "$bar"
    else
        append_history "✘ [$CURRENT_STEP/$TOTAL_STEPS] $msg"
        draw_box "$msg" "✘" "$percent" "$bar"
        reset_screen
        echo ""
        echo "An error has occurred. Please check the log below for details:"
        echo "  $LOG_FILE"
        echo ""
        echo "----- Recent Logs -----"
        tail -n 30 "$LOG_FILE"
        exit $status
    fi
}

# ============================================================
# Main Body of Each Step
# ============================================================

step_system_update() {
    sudo pacman -Syu --noconfirm
}

step_install_paru() {
    if command -v paru &> /dev/null; then
        echo "paru is already installed."
    elif pacman -Si paru &>/dev/null; then
        sudo pacman -S --needed --noconfirm paru
    else
        sudo pacman -S --needed --noconfirm base-devel git rust
        BUILD_DIR=$(mktemp -d)
        git clone https://aur.archlinux.org/paru.git "$BUILD_DIR/paru"
        (
            cd "$BUILD_DIR/paru"
            makepkg -si --noconfirm
        )
    fi
}

step_install_packages() {
    local -a pending=()
    local -a deferred=()
    local i cmd

    for i in "${!PK_KIND[@]}"; do
        [ "${PK_KIND[$i]}" = "cat" ] && continue
        [ "${PK_SEL[$i]}" = 1 ] || continue

        case "${PK_KIND[$i]}" in
            pkg)
                pending+=("${PK_NAME[$i]}")
                ;;
            cmd)
                # Install the packages listed before this command first.
                if [ "${#pending[@]}" -gt 0 ]; then
                    paru -S --needed --noconfirm "${pending[@]}"
                    pending=()
                fi
                echo "Running: ${PK_CMD[$i]}"
                bash -c "${PK_CMD[$i]}"
                ;;
            post)
                # Deferred to post-setup.sh (runs after the first login).
                deferred+=("${PK_CMD[$i]}")
                ;;
        esac
    done

    if [ "${#pending[@]}" -gt 0 ]; then
        paru -S --needed --noconfirm "${pending[@]}"
    fi

    # Commands marked with "*" are deferred to post-setup.sh, which runs
    # after the first login (before its termination process).
    local post_commands_file="$HOME/.local/state/mochigome/post-commands.sh"
    if [ "${#deferred[@]}" -gt 0 ]; then
        mkdir -p "$(dirname "$post_commands_file")"
        : > "$post_commands_file"
        for cmd in "${deferred[@]}"; do
            printf '%s\n' "$cmd" >> "$post_commands_file"
        done
    else
        rm -f "$post_commands_file"
    fi
}

step_link_dotfiles() {
    local DOTFILES_DIR="$1"

    link() {
        local src="$1"
        local dst="$2"
        mkdir -p "$(dirname "$dst")"
        if [ -d "$dst" ] && [ ! -L "$dst" ]; then
            local backup="${dst}.bak.$(date +%s)"
            echo "Backing up existing directory: $dst -> $backup"
            mv "$dst" "$backup"
        fi

        ln -sfnT "$src" "$dst"
    }

    link "$DOTFILES_DIR/home/.mochigome.zsh"    "$HOME/.mochigome.zsh"
    grep -Fxq 'source $HOME/.mochigome.zsh' "$HOME/.zshrc" || echo 'source $HOME/.mochigome.zsh' >> "$HOME/.zshrc"
    link "$DOTFILES_DIR/home/.p10k.zsh" "$HOME/.p10k.zsh"

    shopt -s nullglob dotglob
    for item in "$DOTFILES_DIR/home"/.config/*; do
        name="$(basename "$item")"
        link "$DOTFILES_DIR/home/.config/$name" "$HOME/.config/$name"
    done
    shopt -u nullglob dotglob

    mkdir -p "$HOME/.config/qt6ct"
    sed "s|\$HOME|$HOME|g" "$DOTFILES_DIR/home/.config/qt6ct/qt6ct.conf.template" > "$HOME/.config/qt6ct/qt6ct.conf"

    link "$DOTFILES_DIR/home/.local/share/PrismLauncher" "$HOME/.local/share/PrismLauncher"

    LANG=C xdg-user-dirs-update --force
}

step_system_symlinks() {
    local DOTFILES_DIR="$1"
    sudo ln -sfn "$DOTFILES_DIR/system/etc/keyd/default.conf"                    /etc/keyd/default.conf
    sudo ln -sfn "$DOTFILES_DIR/system/etc/pam.d/greetd"                         /etc/pam.d/greetd
    sudo ln -sfn "$DOTFILES_DIR/system/etc/greetd/config.toml"                   /etc/greetd/config.toml
    sudo ln -sfn "$DOTFILES_DIR/system/etc/greetd/hyprland.lua"                 /etc/greetd/hyprland.lua
    sudo ln -sfn "$DOTFILES_DIR/system/etc/greetd/regreet.toml"                 /etc/greetd/regreet.toml
    sudo cp "$DOTFILES_DIR/system/etc/systemd/system/automount-all.service"      /etc/systemd/system/
    
    sudo mkdir -p /usr/local/bin
    sed "s/__USERNAME__/${USER}/g" "$DOTFILES_DIR/system/usr/local/bin/automount-all.sh.template" | sudo tee /usr/local/bin/automount-all.sh > /dev/null
    sudo chmod +x /usr/local/bin/automount-all.sh
}

step_sudo_feedback() {
    echo "Defaults pwfeedback" | sudo tee /etc/sudoers.d/pwfeedback
}

step_enable_services() {
    sudo systemctl enable bluetooth
    sudo systemctl enable keyd
    sudo systemctl enable greetd
    sudo systemctl enable automount-all
    systemctl --user enable hypridle
}

step_post_setup_nopasswd() {
    local SUDOERS_FILE="/etc/sudoers.d/post-setup-tmp"
    sudo tee "$SUDOERS_FILE" > /dev/null <<EOF
$USER ALL=(ALL) NOPASSWD: ALL
EOF
    sudo chmod 0440 "$SUDOERS_FILE"
    sudo visudo -c -f "$SUDOERS_FILE"
}

step_firewall_setup() { 
    # Steam
    sudo ufw allow steam

    # Sunshine
    sudo ufw allow 47984,47989,47990,48010/tcp
    sudo ufw allow 47998,47999,48000,48002,48010,5353/udp

    # Minecraft
    sudo ufw allow 25565/tcp # Java
    sudo ufw allow 19132/udp # Bedrock
}

step_theme_and_groups() {
    sudo usermod -aG input "$USER"
    gsettings set org.gnome.desktop.interface color-scheme 'prefer-dark'
    gsettings set org.gnome.desktop.interface gtk-theme "Adwaita-dark"
    gsettings set org.cinnamon.desktop.default-applications.terminal exec kitty
    gsettings set org.cinnamon.desktop.default-applications.terminal exec-arg ''
}

step_env_var() {
    local DOTFILES_DIR="$1"
    mkdir -p ~/.config/environment.d/
    touch ~/.config/environment.d/mochigome.conf
    sed -i '/^DOTFILES_DIR=/d' "$HOME/.config/environment.d/mochigome.conf"
    echo "DOTFILES_DIR=$DOTFILES_DIR" | tee -a "$HOME/.config/environment.d/mochigome.conf" > /dev/null
}

# ============================================================
# Run
# ============================================================

DOTFILES_DIR="$SCRIPT_DIR"

parse_packages "$PACKAGES_FILE"
select_packages

init_screen

run_step "Updating the system"                   step_system_update
run_step "Installing paru"                       step_install_paru
run_step "Installing packages"                   step_install_packages
run_step "Linking dotfiles"                      step_link_dotfiles "$DOTFILES_DIR"
run_step "Linking the system configuration file" step_system_symlinks "$DOTFILES_DIR"
run_step "Configuring sudo feedback display"     step_sudo_feedback
run_step "Enabling various services"             step_enable_services
run_step "Initial setup is in progress"          step_post_setup_nopasswd
run_step "Setting up the firewall"               step_firewall_setup
run_step "Setting up the theme and user group"   step_theme_and_groups
run_step "Setting environment variables"         step_env_var "$DOTFILES_DIR"

reset_screen

echo "The log is stored in $LOG_FILE."
echo "Installation complete!"
printf "Welcome to \e[1;33mmochigome\e[0m!\n"
echo "The system will reboot in 10 seconds."
echo "Press Ctrl+C to cancel."

for ((i=10; i>=1; i--))
do
    printf "\rRebooting in %d seconds..." "$i"
    sleep 1
done

sudo reboot
