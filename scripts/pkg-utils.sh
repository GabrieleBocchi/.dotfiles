#!/bin/sh

set -eu

detect_pm() {
    if command -v apk >/dev/null 2>&1; then
        echo apk
    elif command -v apt-get >/dev/null 2>&1; then
        echo apt-get
    elif command -v dnf >/dev/null 2>&1; then
        echo dnf
    fi
}

as_root() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

# For network steps only: a real error fails all attempts, a transient one passes.
retry() {
    attempt=1
    while :; do
        "$@" && return 0
        rc=$?
        [ "$attempt" -ge 3 ] && return "$rc"
        echo "⚠ Exit $rc, retry $attempt/2: $*" >&2
        sleep $((attempt * 10))
        attempt=$((attempt + 1))
    done
}

is_musl() {
    case "$(ldd --version 2>&1)" in
    *musl*) return 0 ;;
    *) return 1 ;;
    esac
}

# Single point where the supported package managers and their install command are defined.
pm_install() {
    pm="$1"
    shift
    case "$pm" in
    apk) as_root apk add "$@" ;;
    apt-get)
        as_root apt-get update
        as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
        ;;
    dnf) as_root dnf install -y --allowerasing "$@" ;;
    *)
        echo "ERROR: unsupported PM: $pm" >&2
        return 1
        ;;
    esac
}

bootstrap_env() {
    if command -v sudo >/dev/null 2>&1 &&
        command -v bash >/dev/null 2>&1 &&
        command -v curl >/dev/null 2>&1 &&
        command -v git >/dev/null 2>&1 &&
        command -v gpg >/dev/null 2>&1 &&
        command -v unzip >/dev/null 2>&1; then
        return 0
    fi
    echo "▸ Bootstrapping environment..."
    case "$(detect_pm)" in
    apk)
        pm_install apk sudo bash curl git gnupg unzip
        ;;
    apt-get)
        pm_install apt-get sudo bash curl git gnupg unzip
        ;;
    dnf)
        pm_install dnf sudo bash curl git gnupg2 unzip
        ;;
    *)
        echo "ERROR: failed to bootstrap environment" >&2
        exit 1
        ;;
    esac
    echo "✓ Environment bootstrapped"
}

enable_repo() {
    pm="$1"
    kind="$2"
    name="$3"
    shift 3

    baseurl="" gpgkey="" repo_gpgcheck="" uri="" suites="" components="" signed_by="" prefer="" url=""
    for arg in "$@"; do
        case "$arg" in
        baseurl=*) baseurl="${arg#baseurl=}" ;;
        gpgkey=*) gpgkey="${arg#gpgkey=}" ;;
        repo_gpgcheck=*) repo_gpgcheck="${arg#repo_gpgcheck=}" ;;
        uri=*) uri="${arg#uri=}" ;;
        suites=*) suites="${arg#suites=}" ;;
        components=*) components="${arg#components=}" ;;
        signed_by=*) signed_by="${arg#signed_by=}" ;;
        prefer=*) prefer="${arg#prefer=}" ;;
        url=*) url="${arg#url=}" ;;
        *)
            echo "ERROR: unknown repo field: $arg" >&2
            exit 1
            ;;
        esac
    done

    case "$kind" in
    copr)
        if ! as_root dnf copr list 2>/dev/null | grep -q "$name"; then
            echo "▸ Enabling COPR: $name"
            as_root dnf copr enable -y "$name"
            echo "✓ Enabled COPR: $name"
        fi
        ;;
    apk-testing)
        # Pins one package from Alpine's edge/testing repo without adding it
        # to /etc/apk/repositories or switching the whole system to edge.
        echo "▸ Enabling repo: $name"
        pm_install apk --no-cache --repository https://dl-cdn.alpinelinux.org/alpine/edge/testing "$name"
        echo "✓ Enabled repo: $name"
        ;;
    rpm-release)
        # %fedora is undefined (rpm echoes it back literally) on RHEL-family
        # systems (Rocky, Alma, RHEL) - fall back to %rhel there.
        releasever="$(rpm -E %fedora)"
        [ "$releasever" = "%fedora" ] && releasever="$(rpm -E %rhel)"
        basearch="$(rpm -E %_arch)"
        resolved_url=$(printf '%s' "$url" | sed "s/\$releasever/$releasever/g; s/\$basearch/$basearch/g")

        echo "▸ Enabling repo: $name"
        pm_install dnf "$resolved_url"
        echo "✓ Enabled repo: $name"
        ;;
    deb-release)
        tmpdeb="$(mktemp --suffix=.deb)"

        echo "▸ Enabling repo: $name"
        curl --proto '=https' --tlsv1.2 -sSfL -o "$tmpdeb" "$url"
        pm_install apt-get "$tmpdeb"
        rm -f "$tmpdeb"
        echo "✓ Enabled repo: $name"
        ;;
    custom)
        case "$pm" in
        apt-get)
            keyring="/usr/share/keyrings/${name}.gpg"
            sourcefile="/etc/apt/sources.list.d/${name}.sources"

            codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"
            suites=$(printf '%s' "$suites" | sed "s/\$codename/$codename/g")

            # Rewritten on every run, so a vendor key rotation is picked up.
            echo "▸ Enabling repo: $name"
            tmpkey="$(mktemp)"
            curl --proto '=https' --tlsv1.2 -sSfL -o "$tmpkey" "$signed_by"
            # Vendors publish the key armored or binary. A .gpg keyring must be binary.
            if grep -q -- '-----BEGIN PGP PUBLIC KEY BLOCK-----' "$tmpkey"; then
                as_root gpg --dearmor --yes -o "$keyring" "$tmpkey"
            else
                as_root install -m 0644 "$tmpkey" "$keyring"
            fi
            rm -f "$tmpkey"
            as_root tee "$sourcefile" >/dev/null <<EOF
Types: deb
URIs: $uri
Suites: $suites
Components: $components
Signed-By: $keyring
EOF
            # 1001 wins even against a higher version of a same-named distro package.
            if [ -n "$prefer" ]; then
                origin="${uri#*://}"
                origin="${origin%%/*}"
                as_root tee "/etc/apt/preferences.d/${name}" >/dev/null <<EOF
Package: $prefer
Pin: origin $origin
Pin-Priority: 1001
EOF
            fi
            echo "✓ Enabled repo: $name"
            ;;
        dnf)
            repofile="/etc/yum.repos.d/${name}.repo"
            [ -f "$repofile" ] && return 0

            distro="fedora"
            [ "$(rpm -E %fedora)" = "%fedora" ] && distro="RHEL"
            baseurl=$(printf '%s' "$baseurl" | sed "s/\$distro/$distro/g")

            echo "▸ Enabling repo: $name"
            # Without the field, the repo keeps the dnf.conf default.
            {
                printf '[%s]\nname=%s\nbaseurl=%s\nenabled=1\ngpgcheck=1\n' "$name" "$name" "$baseurl"
                if [ -n "$repo_gpgcheck" ]; then
                    printf 'repo_gpgcheck=%s\n' "$repo_gpgcheck"
                fi
                printf 'gpgkey=%s\n' "$gpgkey"
            } | as_root tee "$repofile" >/dev/null
            echo "✓ Enabled repo: $name"
            ;;
        apk)
            keyfile="/etc/apk/keys/${signed_by##*/}"

            echo "▸ Enabling repo: $name"
            tmpkey="$(mktemp)"
            curl --proto '=https' --tlsv1.2 -sSfL -o "$tmpkey" "$signed_by"
            as_root install -m 0644 "$tmpkey" "$keyfile"
            rm -f "$tmpkey"
            # /etc/apk/repositories.d needs apk-tools 3. This file works on every release.
            if ! grep -qxF "$uri" /etc/apk/repositories; then
                # Without a final newline, the new line would join the last one.
                if [ -n "$(tail -c 1 /etc/apk/repositories)" ]; then
                    echo | as_root tee -a /etc/apk/repositories >/dev/null
                fi
                printf '%s\n' "$uri" | as_root tee -a /etc/apk/repositories >/dev/null
            fi
            retry as_root apk update
            echo "✓ Enabled repo: $name"
            ;;
        *)
            echo "ERROR: unsupported PM for custom repo: $pm" >&2
            exit 1
            ;;
        esac
        ;;
    *)
        echo "ERROR: unsupported repo kind: $kind" >&2
        exit 1
        ;;
    esac
}

install_pkgs() {
    pm="$1"

    shift
    [ $# -eq 0 ] && return 0

    echo "▸ Installing packages: $*"

    pm_install "$pm" "$@"

    echo "✓ Installed packages: $*"
}

install_script() {
    name="$1"
    url="$2"
    shift 2

    tmpdir="$(mktemp -d)"
    script="$tmpdir/installer"

    echo "▸ Installing $name"

    retry curl --proto '=https' --tlsv1.2 -sSfL -o "$script" "$url"
    chmod +x "$script"

    retry "$script" "$@"

    rm -rf "$tmpdir"

    echo "✓ Installed $name"
}

fnm_install_lts() {
    echo "▸ Installing Node.js LTS via fnm"

    export PATH="$HOME/.local/share/fnm:$PATH"

    unset FNM_ARCH FNM_NODE_DIST_MIRROR
    if is_musl; then
        export FNM_NODE_DIST_MIRROR="https://unofficial-builds.nodejs.org/download/release"
        case "$(uname -m)" in
        aarch64) export FNM_ARCH="arm64-musl" ;;
        *) export FNM_ARCH="x64-musl" ;;
        esac
    fi

    eval "$(fnm env --shell bash)"

    fnm install --lts
    fnm default lts-latest

    echo "✓ Installed Node.js $(node --version)"
}
