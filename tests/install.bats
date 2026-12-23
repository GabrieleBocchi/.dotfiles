#!/usr/bin/env bats

setup_file() {
    : "${REPO_DIR:?REPO_DIR must be set}"
    (cd "$REPO_DIR" && chezmoi data --format json) >"$BATS_FILE_TMPDIR/data.json"
    jq -r '.pm' "$BATS_FILE_TMPDIR/data.json" >"$BATS_FILE_TMPDIR/pm"
}

setup() {
    : "${REPO_DIR:?REPO_DIR must be set}"
    : "${CASE_HAS_GUI:=false}"
    : "${CASE_HAS_GNOME:=false}"
    PM="$(cat "$BATS_FILE_TMPDIR/pm")"
    DATA="$BATS_FILE_TMPDIR/data.json"
    FAMILY="$(jq -r '.family' "$DATA")"
    DCONF_DIR="$(jq -r '.chezmoi.sourceDir' "$DATA")/dconf"
}

pkg_installed() {
    case "$PM" in
    apk) apk info -e "$1" >/dev/null 2>&1 ;;
    apt-get) dpkg -s "$1" >/dev/null 2>&1 ;;
    dnf) rpm -q --whatprovides "$1" >/dev/null 2>&1 ;;
    esac
}

gui_flag() { [ "$CASE_HAS_GUI" = "true" ] && echo true || echo false; }
gnome_flag() { [ "$CASE_HAS_GNOME" = "true" ] && echo true || echo false; }

expected_system_packages() {
    jq -r --arg family "$FAMILY" \
        --argjson gui "$(gui_flag)" --argjson gnome "$(gnome_flag)" '
        (.common.base.pm + .[$family].base.pm)
        + (if $gui then .common.desktop.pm + .[$family].desktop.pm else [] end)
        + (if $gnome then (.gnome[$family] // []) else [] end)
        | .[]
    ' "$DATA"
}

expected_cargo_crates() {
    jq -r --argjson gui "$(gui_flag)" '
        .cargo.base + (if $gui then .cargo.desktop else [] end)
        | .[].name | split("@")[0]
    ' "$DATA"
}

expected_npm_packages() {
    jq -r --argjson gui "$(gui_flag)" '
        .npm.base + (if $gui then .npm.desktop else [] end)
        | .[].name | match("^(@[^/]+/[^@]+|[^@]+)").string
    ' "$DATA"
}

expected_scripts() {
    jq -r --arg family "$FAMILY" --argjson gui "$(gui_flag)" '
        (.common.base.script + .[$family].base.script)
        + (if $gui then .common.desktop.script + .[$family].desktop.script else [] end)
        | .[].name
    ' "$DATA"
}

expected_desktop_packages() {
    jq -r --arg family "$FAMILY" '
        (.common.desktop.pm + .[$family].desktop.pm) | .[]
    ' "$DATA"
}

# Maps a script display-name to its binary when it differs from the lowercase name.
script_tool_binary() {
    case "$1" in
    "Claude Code") echo claude ;;
    Rust) echo rustc ;;
    *) echo "$1" | tr '[:upper:]' '[:lower:]' ;;
    esac
}

@test "chezmoi is installed at the pinned version" {
    run chezmoi --version
    [ "$status" -eq 0 ]

    pinned="$(cat "$REPO_DIR/.chezmoiversion")"
    case "$output" in
    *"$pinned"*) ;;
    *)
        echo "expected chezmoi $pinned, got: $output" >&2
        return 1
        ;;
    esac
}

@test "declared system packages are installed" {
    local -a missing=()
    while IFS= read -r pkg; do
        [ -z "$pkg" ] && continue
        pkg_installed "$pkg" || missing+=("$pkg")
    done < <(expected_system_packages)
    if ((${#missing[@]})); then
        printf 'missing packages:\n' >&2
        printf '  - %s\n' "${missing[@]}" >&2
        return 1
    fi
}

@test "script-installed tools are on PATH" {
    while IFS= read -r name; do
        [ -z "$name" ] && continue
        bin="$(script_tool_binary "$name")"
        command -v "$bin" >/dev/null 2>&1 || {
            echo "missing: $bin ($name)" >&2
            return 1
        }
    done < <(expected_scripts)
}

@test "declared cargo packages are installed" {
    installed="$(cargo install --list 2>/dev/null)"

    while IFS= read -r crate; do
        [ -z "$crate" ] && continue
        printf '%s\n' "$installed" | grep -q "^$crate v" || {
            echo "missing cargo package: $crate" >&2
            return 1
        }
    done < <(expected_cargo_crates)
}

@test "declared npm packages are installed" {
    installed="$(npm list -g --depth=0 --json 2>/dev/null)"

    while IFS= read -r pkg; do
        [ -z "$pkg" ] && continue
        printf '%s' "$installed" | jq -e --arg pkg "$pkg" '.dependencies[$pkg] != null' >/dev/null || {
            echo "missing npm package: $pkg" >&2
            return 1
        }
    done < <(expected_npm_packages)
}

@test "declared flatpak apps are installed" {
    [ "$CASE_HAS_GUI" != "true" ] && skip "flatpak is desktop-only"

    installed="$(flatpak list --user --app --columns=application)"
    while IFS= read -r app; do
        grep -qx "$app" <<<"$installed" || {
            echo "missing flatpak app: $app" >&2
            return 1
        }
    done < <(jq -r '.flatpak.apps[].name' "$DATA")
}

@test "claude settings are valid JSON with the RTK hook intact" {
    run jq -e '.hooks.PreToolUse[] | select(.matcher == "Bash")
        | .hooks[] | select(.command == "rtk hook claude")' "$HOME/.claude/settings.json"
    [ "$status" -eq 0 ]
}

@test "claude settings merge the local overrides file" {
    overrides="$HOME/.claude/settings.overrides.json"
    echo '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"local-hook"}]}]},"permissions":{"deny":["Read(~/local/**)"]},"env":{"X":"1"}}' >"$overrides"
    settings="$(chezmoi cat "$HOME/.claude/settings.json")"
    rm -f "$overrides"

    jq -e '
        (.hooks.PreToolUse | length) == 2
        and (.permissions.deny | index("Read(~/.secrets/**)") != null)
        and (.permissions.deny | index("Read(~/local/**)") != null)
        and .env.X == "1"
    ' <<<"$settings"
}

@test "opencode config is present and valid" {
    [ -f "$HOME/.config/opencode/opencode.json" ]
    [ -f "$HOME/.config/opencode/cli.json" ]
    [ "$(stat -c '%a' "$HOME/.config/opencode/cli.json")" = "600" ]
    opencode --version | grep -Eq '^(opencode )?v?2\.'

    run opencode debug config
    [ "$status" -eq 0 ]
}

@test "kanata config is valid" {
    [ "$CASE_HAS_GUI" != "true" ] && skip "kanata is desktop-only"

    run kanata --check --cfg "$REPO_DIR/home/dot_config/kanata/config.kbd"
    [ "$status" -eq 0 ]
}

@test "rex is Superlogical Rex and its config is valid" {
    # The Perl tool of the same name has no version command.
    run rex version
    [ "$status" -eq 0 ]

    [ -f "$HOME/.config/rex/init.lua" ]
    run rex config check "$HOME/.config/rex/init.lua"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "rex server flags in the systemd drop-in exist" {
    [ -f "$HOME/.config/systemd/user/rex.service.d/tailscale.conf" ]

    # The template, not the rendered file: CI has no vault, so it renders no key flag.
    template="$REPO_DIR/home/dot_config/systemd/user/rex.service.d/tailscale.conf.tmpl"
    help="$(rex server run --help 2>&1)"
    count=0
    while IFS= read -r flag; do
        count=$((count + 1))
        grep -qE -- "(^|[[:space:]])$flag([[:space:]=]|$)" <<<"$help" || {
            echo "unknown rex server flag: $flag" >&2
            return 1
        }
    done < <(grep '^ExecStart=.' "$template" | grep -oE -- '--[a-z-]+')
    [ "$count" -ge 4 ]
}

@test "rex drop-in keeps the packaged server command" {
    [ "$PM" = apk ] && skip "the Alpine package ships OpenRC services"

    # Fails when a Rex release changes its unit, so the drop-in can follow.
    packaged="$(grep '^ExecStart=.' /usr/lib/systemd/user/rex.service)"
    ours="$(grep '^ExecStart=.' "$HOME/.config/systemd/user/rex.service.d/tailscale.conf")"
    echo "packaged: $packaged" >&2
    echo "ours:     $ours" >&2
    [ -n "$packaged" ]
    [[ "$ours" == "$packaged "* ]]
}

@test "ssh config and directory permissions are correct" {
    [ -f "$HOME/.ssh/config" ]
    perm_ssh="$(stat -c '%a' "$HOME/.ssh")"
    perm_config="$(stat -c '%a' "$HOME/.ssh/config")"
    [ "${perm_ssh: -3}" = "700" ]
    [ "${perm_config: -3}" = "600" ]

    run ssh -G localhost </dev/null
    [ "$status" -eq 0 ]
}

@test "podman socket is enabled for the user" {
    [ "$(readlink "$HOME/.config/systemd/user/sockets.target.wants/podman.socket")" = /usr/lib/systemd/user/podman.socket ]
}

@test "zsh is the login shell of the user, not of root" {
    [ "$(getent passwd "$(id -un)" | cut -d: -f7)" = "$(command -v zsh)" ]
    [ "$(getent passwd root | cut -d: -f7)" != "$(command -v zsh)" ]
}

@test "non-interactive zsh finds user tools on PATH" {
    run env -i HOME="$HOME" PATH=/usr/bin:/bin zsh -c 'command -v rtk node claude'
    [ "$status" -eq 0 ]
}

@test "nvim on PATH is at least 0.12" {
    run env -i HOME="$HOME" PATH=/usr/bin:/bin zsh -c 'nvim --version'
    [ "$status" -eq 0 ]
    version="${lines[0]#NVIM v}"
    [ "$(printf '0.12.0\n%s\n' "$version" | sort -V | head -n 1)" = 0.12.0 ]
}

@test "Neovim plugins are synced to the gab.lazy pins" {
    [ "$FAMILY" = "alpine" ] && skip "Mason does not support musl"
    [ -s "$HOME/.local/state/nvim/gab-pins.sha256" ]
}

@test "secrets from ~/.secrets/.env are not exported" {
    mkdir -p "$HOME/.secrets"
    echo 'export DOTFILES_TEST_SECRET=1' >"$HOME/.secrets/.env"
    run zsh -ic '[[ $DOTFILES_TEST_SECRET == 1 ]] && ! env | grep -q DOTFILES_TEST_SECRET' </dev/null
    rm -f "$HOME/.secrets/.env"
    [ "$status" -eq 0 ]
}

@test "install.sh second run" {
    cd "$REPO_DIR"
    cmd="./install.sh"
    [ "$CASE_HAS_GUI" = "true" ] && cmd="dbus-run-session -- $cmd"
    run $cmd
    [ "$status" -eq 0 ]
}

@test "desktop packages absent when headless" {
    [ "$CASE_HAS_GUI" = "true" ] && skip "GUI present"

    # Whitelist: desktop packages allowed on headless systems (for example transitive dependencies)
    # pkgconf: golang-go recommends it on Debian and Ubuntu.
    local -a whitelist=(fontconfig pkgconf)

    while IFS= read -r pkg; do
        [ -z "$pkg" ] && continue
        for entry in "${whitelist[@]}"; do
            [[ "$pkg" == "$entry" ]] && continue 2
        done
        if pkg_installed "$pkg"; then
            echo "$pkg should NOT be installed (hasGUI=false)" >&2
            return 1
        fi
    done < <(expected_desktop_packages)
}

@test "GNOME dconf keyfiles load without error" {
    [ "$CASE_HAS_GNOME" != "true" ] && skip "GNOME not present"

    local tmp
    tmp="$(mktemp)"
    "$REPO_DIR/scripts/render-dconf.sh" "$DCONF_DIR" >"$tmp"

    run dbus-run-session -- sh -c "dconf load / < '$tmp'"
    local status_of_load=$status
    rm -f "$tmp"
    [ "$status_of_load" -eq 0 ]
}
