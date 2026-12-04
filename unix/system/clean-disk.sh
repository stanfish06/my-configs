#!/usr/bin/env bash
# Reclaim disk space by clearing caches and stale build artifacts.
#
# Works on Linux (apt/pacman/dnf) and macOS (Homebrew). Nix-managed systems
# (NixOS, nix-darwin) get `nix-collect-garbage` instead.
# Everything here is regenerable: caches get rebuilt on next use. The one
# exception is --trash, which permanently deletes, so it is opt-in.
#
# Usage:
#   ./clean-disk.sh [--dry-run] [--trash] [--containers] [--dev[=DAYS]]

set -e

# Source common functions
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

CLEAN_TRASH=false
CLEAN_CONTAINERS=false
CLEAN_DEV=false
DEV_STALE_DAYS=30
DEV_ROOTS=("$HOME/Git")
DEV_REMOVABLE_DIRS=(node_modules .venv venv target .lake __pycache__ .mypy_cache .ruff_cache .pytest_cache)
DEV_LISTED_DIRS=(build dist work)
LISTED_WORKSPACE_ROOTS=("$HOME/.devflow/workspaces" "$HOME/orca/workspaces")
VERSION_DIRS=("$HOME/.local/share/claude/versions" "$HOME/.local/share/cursor-agent/versions")
ELECTRON_APPS=(Claude Cursor Code discord)
ELECTRON_CACHE_DIRS=(Cache "Code Cache" GPUCache CachedData DawnGraphiteCache DawnWebGPUCache)

parse_clean_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)    DRY_RUN=true ;;
            --trash)      CLEAN_TRASH=true ;;
            --containers) CLEAN_CONTAINERS=true ;;
            --dev)        CLEAN_DEV=true ;;
            --dev=*)
                CLEAN_DEV=true
                DEV_STALE_DAYS=${1#--dev=}
                if [[ ! "$DEV_STALE_DAYS" =~ ^[0-9]+$ ]]; then
                    print_error "--dev expects a number of days, got '$DEV_STALE_DAYS'"
                    exit 1
                fi
                ;;
            --log)        ;; # consumed by setup.sh, ignore here
            *)
                print_error "Unknown option: $1"
                echo "Usage: $0 [--dry-run] [--trash] [--containers] [--dev[=DAYS]]"
                exit 1
                ;;
        esac
        shift
    done
}

# --- system package manager caches -----------------------------------------

clean_system_packages() {
    # Nix-managed systems (NixOS, nix-darwin): old generations and unreachable
    # store paths are the disk hogs, so collect garbage instead of the usual
    # per-package-manager cleanup.
    if is_nix_managed; then
        print_info "System is nix-managed, collecting garbage..."
        run_cmd nix-collect-garbage -d || print_warning "nix-collect-garbage reported errors"
        if have_sudo; then
            print_info "Cleaning nix store (system profiles)..."
            run_cmd sudo nix-collect-garbage -d || print_warning "system nix-collect-garbage reported errors"
        else
            print_warning "No sudo access, skipping system nix store"
        fi
        return 0
    fi

    local pm
    pm=$(detect_package_manager)

    case "$pm" in
        brew)
            print_info "Cleaning Homebrew..."
            # --prune=all drops every cached download, not just outdated ones.
            run_cmd brew cleanup --prune=all -s || print_warning "brew cleanup reported errors"
            run_cmd brew autoremove || print_warning "brew autoremove reported errors"

            # brew cleanup can leave downloads behind; clear the cache dir too.
            local brew_cache
            brew_cache=$(brew --cache 2>/dev/null || true)
            if [[ -n "$brew_cache" && -d "$brew_cache" ]]; then
                purge_dir_contents "$brew_cache" "Homebrew download cache"
            fi
            ;;
        apt)
            print_info "Cleaning apt cache..."
            if have_sudo; then
                run_cmd sudo apt autoclean
                run_cmd sudo apt autoremove -y
                run_cmd sudo apt update
            else
                print_warning "No sudo access, skipping apt cleanup"
            fi
            ;;
        pacman)
            print_info "Cleaning pacman cache..."
            if have_sudo; then
                run_cmd sudo pacman -Scc --noconfirm
            else
                print_warning "No sudo access, skipping pacman cleanup"
            fi
            ;;
        dnf)
            print_info "Cleaning dnf cache..."
            if have_sudo; then
                run_cmd sudo dnf clean all
                run_cmd sudo dnf autoremove -y
            else
                print_warning "No sudo access, skipping dnf cleanup"
            fi
            ;;
        nix)
            print_info "Cleaning nix store (user)..."
            run_cmd nix-collect-garbage -d
            if have_sudo; then
                print_info "Cleaning nix store (system)..."
                run_cmd sudo nix-collect-garbage -d
            else
                print_warning "No sudo access, skipping system nix store"
            fi
            ;;
        *)
            print_warning "Unknown package manager, skipping package cache cleanup"
            ;;
    esac
}

# --- language / dev tool caches --------------------------------------------

# conda is usually a shell function, so command_exists misses it in a script.
find_conda() {
    if command_exists conda; then
        echo "conda"
        return 0
    fi

    local candidate
    for candidate in "$HOME/miniconda3/bin/conda" "$HOME/anaconda3/bin/conda" \
                     "$HOME/miniforge3/bin/conda" "$HOME/.conda/bin/conda" \
                     /opt/homebrew/Caskroom/miniconda/base/bin/conda; do
        if [[ -x "$candidate" ]]; then
            echo "$candidate"
            return 0
        fi
    done

    return 1
}

clean_language_package_managers() {
    print_info "Cleaning language package manager caches..."

    local conda_bin
    if conda_bin=$(find_conda); then
        print_info "Cleaning conda cache..."
        run_cmd "$conda_bin" clean --all -y || print_warning "conda clean reported errors"
    fi

    # uv's cache is frequently the largest single consumer on a dev machine.
    if command_exists uv; then
        print_info "Cleaning uv cache..."
        run_cmd uv cache clean --force || print_warning "uv cache clean reported errors"
    fi

    if command_exists pip3; then
        print_info "Cleaning pip cache..."
        run_cmd pip3 cache purge || print_warning "pip cache purge reported errors"
    elif command_exists pip; then
        print_info "Cleaning pip cache..."
        run_cmd pip cache purge || print_warning "pip cache purge reported errors"
    fi

    if command_exists npm; then
        print_info "Cleaning npm cache..."
        run_cmd npm cache clean --force || print_warning "npm cache clean reported errors"
    fi

    if command_exists pnpm; then
        print_info "Pruning pnpm store..."
        run_cmd pnpm store prune || print_warning "pnpm store prune reported errors"
    fi

    if command_exists yarn; then
        print_info "Cleaning yarn cache..."
        run_cmd yarn cache clean || print_warning "yarn cache clean reported errors"
    fi

    if command_exists cargo; then
        print_info "Cleaning cargo cache..."
        purge_path "${CARGO_HOME:-$HOME/.cargo}/registry/cache" "cargo registry cache"
        purge_path "${CARGO_HOME:-$HOME/.cargo}/git/db" "cargo git db"
    fi

    if command_exists go; then
        print_info "Cleaning go module cache..."
        run_cmd go clean -modcache || print_warning "go clean reported errors"
    fi

    if command_exists mise; then
        print_info "Pruning mise cache..."
        purge_dir_contents "${MISE_CACHE_DIR:-$HOME/.cache/mise}" "mise cache"
    fi
}

home_label() {
    # shellcheck disable=SC2088
    case "$1" in
        "$HOME"/*) printf '~/%s' "${1#"$HOME"/}" ;;
        *) printf '%s' "$1" ;;
    esac
}

find_rustup() {
    local candidate="${CARGO_HOME:-$HOME/.cargo}/bin/rustup"
    if [[ -x "$candidate" ]]; then
        echo "$candidate"
    elif command_exists rustup && rustup --version >/dev/null 2>&1; then
        echo "rustup"
    else
        return 1
    fi
}

prune_rust_toolchains() {
    local rustup_bin default newest tc
    rustup_bin=$(find_rustup) || return 0

    default=$("$rustup_bin" default 2>/dev/null | awk '{print $1; exit}')
    newest=$("$rustup_bin" toolchain list 2>/dev/null | awk '{print $1}' \
        | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?-' | sort -V | tail -n 1)

    while read -r tc; do
        [[ -n "$tc" && "$tc" != "$default" && "$tc" != "$newest" ]] || continue
        print_info "Removing rust toolchain $tc"
        run_cmd "$rustup_bin" toolchain uninstall "$tc" || print_warning "rustup uninstall $tc reported errors"
    done < <("$rustup_bin" toolchain list 2>/dev/null | awk '{print $1}' | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?-')

    if [[ -n "$newest" && -n "$default" && "$default" != "$newest" ]]; then
        print_info "rust default is $default, newer $newest is installed; 'rustup default $newest' lets the next run drop $default"
    fi
    return 0
}

prune_version_dir() {
    local dir=$1 newest link target entry name kept
    [[ -d "$dir" ]] || return 0

    local -a keep=()
    # shellcheck disable=SC2012
    newest=$(ls -1At "$dir" 2>/dev/null | head -n 1)
    [[ -n "$newest" ]] && keep+=("$newest")

    for link in "$HOME/.local/bin"/*; do
        [[ -L "$link" ]] || continue
        target=$(readlink -f "$link" 2>/dev/null) || continue
        [[ "$target" == "$dir"/* ]] || continue
        target=${target#"$dir"/}
        keep+=("${target%%/*}")
    done

    while IFS= read -r -d '' entry; do
        name=$(basename "$entry")
        kept=false
        for target in "${keep[@]}"; do
            [[ "$name" == "$target" ]] && kept=true
        done
        [[ "$kept" == "true" ]] && continue
        purge_path "$entry" "$(home_label "$entry")"
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -print0)
    return 0
}

prune_toolchains() {
    print_info "Pruning superseded tool versions..."

    if command_exists mise; then
        if [[ "$DRY_RUN" == "true" ]]; then
            mise prune --dry-run || print_warning "mise prune reported errors"
        else
            mise prune --yes || print_warning "mise prune reported errors"
        fi
    fi

    local elan_bin="${ELAN_HOME:-$HOME/.elan}/bin/elan"
    if [[ -x "$elan_bin" ]]; then
        if [[ "$DRY_RUN" == "true" ]]; then
            "$elan_bin" toolchain gc || print_warning "elan toolchain gc reported errors"
        else
            "$elan_bin" toolchain gc --delete || print_warning "elan toolchain gc reported errors"
        fi
    fi

    prune_rust_toolchains

    local dir
    for dir in "${VERSION_DIRS[@]}"; do
        prune_version_dir "$dir"
    done
}

# --- container images -------------------------------------------------------

list_engine_volumes() {
    local engine=$1 line
    local -a rows=()

    while IFS= read -r line; do
        rows+=("$line")
    done < <("$engine" system df -v 2>/dev/null | awk '
        /^Local Volumes space usage/ { f = 1; next }
        f && NF == 0 && seen { exit }
        f && NF { seen = 1; print }')

    [[ ${#rows[@]} -gt 1 ]] || return 0
    print_info "$engine volumes kept, remove by hand with '$engine volume rm <name>':"
    for line in "${rows[@]}"; do
        echo "    $line"
    done
}

clean_containers() {
    [[ "$CLEAN_CONTAINERS" == "true" ]] || return 0

    local engine
    for engine in docker podman; do
        command_exists "$engine" || continue

        print_info "Removing stopped $engine containers..."
        run_cmd "$engine" container prune -f || print_warning "$engine container prune reported errors"

        print_info "Pruning dangling $engine images..."
        run_cmd "$engine" image prune -f || print_warning "$engine image prune reported errors"

        if [[ "$engine" == "docker" ]]; then
            print_info "Pruning docker build cache..."
            run_cmd docker builder prune -af || print_warning "docker builder prune reported errors"
        fi

        list_engine_volumes "$engine"
    done
}

file_mtime() {
    stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0
}

repo_last_active() {
    local repo=$1 commit reflog index git_dir latest
    commit=$(git -C "$repo" log -1 --format=%ct 2>/dev/null)
    reflog=$(git -C "$repo" log -g -1 --format=%ct 2>/dev/null)
    git_dir=$(git -C "$repo" rev-parse --absolute-git-dir 2>/dev/null)
    index=0
    [[ -n "$git_dir" && -f "$git_dir/index" ]] && index=$(file_mtime "$git_dir/index")

    latest=${commit:-0}
    [[ ${reflog:-0} -gt $latest ]] && latest=$reflog
    [[ ${index:-0} -gt $latest ]] && latest=$index
    echo "$latest"
}

dev_artifact_has_manifest() {
    local name=$1 parent=$2
    case "$name" in
        node_modules) [[ -f "$parent/package.json" ]] ;;
        .venv|venv)
            [[ -f "$parent/pyproject.toml" || -f "$parent/uv.lock" || -f "$parent/setup.py" || -f "$parent/Pipfile" ]] \
                || compgen -G "$parent/requirements*.txt" >/dev/null
            ;;
        target) [[ -f "$parent/Cargo.toml" ]] ;;
        .lake) [[ -f "$parent/lakefile.lean" || -f "$parent/lakefile.toml" ]] ;;
        *) return 0 ;;
    esac
}

dev_artifact_ignored() {
    local repo=$1 path=$2 parent name toplevel
    parent=$(dirname "$path")
    name=$(basename "$path")
    toplevel=$(git -C "$parent" rev-parse --show-toplevel 2>/dev/null) || return 1
    [[ "$toplevel" == "$repo" ]] || return 1
    git -C "$parent" check-ignore -q -- "$name/" || return 1
    [[ -z "$(git -C "$parent" ls-files -- "$name" | head -n 1)" ]]
}

find_dev_repos() {
    local root
    for root in "${DEV_ROOTS[@]}"; do
        [[ -d "$root" ]] || continue
        find "$root" -maxdepth 3 -name .git -prune -print 2>/dev/null | while IFS= read -r gitpath; do
            dirname "$gitpath"
        done
    done | sort -u
}

name_match_args() {
    local first=true name
    for name in "$@"; do
        if [[ "$first" == "true" ]]; then
            first=false
        else
            printf '%s\0' -o
        fi
        printf '%s\0' -name "$name"
    done
}

clean_dev_artifacts() {
    [[ "$CLEAN_DEV" == "true" ]] || return 0

    local now cutoff repo active path name size
    local -a removable=() listed=() listed_rows=()
    local stale_count=0

    now=$(date +%s)
    cutoff=$(( now - DEV_STALE_DAYS * 86400 ))
    while IFS= read -r -d '' name; do removable+=("$name"); done < <(name_match_args "${DEV_REMOVABLE_DIRS[@]}")
    while IFS= read -r -d '' name; do listed+=("$name"); done < <(name_match_args "${DEV_LISTED_DIRS[@]}")

    print_info "Cleaning dev artifacts in repos idle for more than $DEV_STALE_DAYS days..."
    reset_quiet_tally

    while IFS= read -r repo; do
        if [[ "$DRY_RUN" == "true" ]]; then
            git -C "$repo" worktree prune -n -v 2>&1 | sed "s|^|    $(home_label "$repo"): |" || true
        else
            git -C "$repo" worktree prune 2>/dev/null || print_warning "git worktree prune failed in $repo"
        fi

        active=$(repo_last_active "$repo")
        [[ $active -lt $cutoff ]] || continue
        stale_count=$(( stale_count + 1 ))

        while IFS= read -r -d '' path; do
            name=$(basename "$path")
            dev_artifact_has_manifest "$name" "$(dirname "$path")" || continue
            dev_artifact_ignored "$repo" "$path" || continue
            purge_path "$path" "$(home_label "$path")"
        done < <(find "$repo" -type d \( -name .git -prune -o \( "${removable[@]}" \) -prune -print0 \) 2>/dev/null)

        while IFS= read -r -d '' path; do
            dev_artifact_ignored "$repo" "$path" || continue
            size=$(path_size_kb "$path")
            [[ $size -ge $PURGE_MIN_REPORT_KB ]] || continue
            listed_rows+=("$(human_kb "$size")"$'\t'"$(home_label "$path")")
        done < <(find "$repo" -type d \( -name .git -prune -o \( "${removable[@]}" \) -prune -o \( "${listed[@]}" \) -prune -print0 \) 2>/dev/null)
    done < <(find_dev_repos)

    report_quiet_tally "smaller dev artifacts"
    print_info "$stale_count idle repo(s) scanned under ${DEV_ROOTS[*]}"

    if [[ ${#listed_rows[@]} -gt 0 ]]; then
        print_info "Build outputs kept in idle repos (may hold results or resume state):"
        printf '    %s\n' "${listed_rows[@]}"
    fi

    local root entry
    for root in "${LISTED_WORKSPACE_ROOTS[@]}"; do
        [[ -d "$root" ]] || continue
        print_info "Workspaces kept in $(home_label "$root"):"
        for entry in "$root"/*; do
            [[ -e "$entry" ]] || continue
            echo "    $(human_kb "$(path_size_kb "$entry")")	$(basename "$entry")"
        done
    done
}

# --- trash (destructive, opt-in) -------------------------------------------

clean_trash() {
    [[ "$CLEAN_TRASH" == "true" ]] || return 0

    print_warning "Emptying trash — this permanently deletes its contents"

    if is_macos; then
        purge_dir_contents "$HOME/.Trash" "Trash"
    else
        purge_dir_contents "$HOME/.local/share/Trash/files" "Trash files"
        purge_dir_contents "$HOME/.local/share/Trash/info" "Trash metadata"
    fi
}

# --- macOS specific ---------------------------------------------------------

# ~/Library/Caches entries already handled by a dedicated tool above, so we
# neither delete them twice nor double-count the reclaimed bytes.
cache_already_handled() {
    case "$1" in
        Homebrew|pip|uv|go-build|mise) return 0 ;;
        *) return 1 ;;
    esac
}

# Process to look for before clearing a given cache directory. Clearing a
# browser or player cache while it runs mostly works, but can confuse the app.
cache_owner_process() {
    case "$1" in
        com.spotify.client)          echo "Spotify" ;;
        BraveSoftware|com.brave.*)   echo "Brave Browser" ;;
        Google|com.google.Chrome)    echo "Google Chrome" ;;
        Comet|com.perplexity.comet)  echo "Comet" ;;
        com.openai.atlas)            echo "Atlas" ;;
        Mozilla|Firefox)             echo "firefox" ;;
        com.microsoft.VSCode)        echo "Visual Studio Code" ;;
        *)                           echo "" ;;
    esac
}

clean_macos_app_caches() {
    local cache_root="$HOME/Library/Caches"
    [[ -d "$cache_root" ]] || return 0

    print_info "Cleaning application caches in ~/Library/Caches..."
    reset_quiet_tally

    local entry name owner
    for entry in "$cache_root"/*; do
        [[ -e "$entry" ]] || continue
        name=$(basename "$entry")

        if cache_already_handled "$name"; then
            continue
        fi

        owner=$(cache_owner_process "$name")
        if [[ -n "$owner" ]] && app_running "$owner"; then
            print_warning "Skipping $name — $owner is running"
            continue
        fi

        # shellcheck disable=SC2088 # a display label, not a path to expand
        purge_path "$entry" "~/Library/Caches/$name"
    done

    report_quiet_tally "smaller app caches"
}

clean_macos_developer() {
    print_info "Cleaning developer caches..."

    # All rebuilt on next build. Xcode Archives are deliberately left alone:
    # those are shipped artifacts, not cache.
    purge_dir_contents "$HOME/Library/Developer/Xcode/DerivedData" "Xcode DerivedData"
    purge_dir_contents "$HOME/Library/Developer/Xcode/iOS DeviceSupport" "Xcode iOS DeviceSupport"
    purge_dir_contents "$HOME/Library/Developer/Xcode/watchOS DeviceSupport" "Xcode watchOS DeviceSupport"
    purge_dir_contents "$HOME/Library/Developer/CoreSimulator/Caches" "CoreSimulator caches"

    if command_exists xcrun && xcrun simctl help >/dev/null 2>&1; then
        print_info "Deleting unavailable simulator runtimes..."
        run_cmd xcrun simctl delete unavailable || print_warning "simctl delete reported errors"
    fi
}

clean_macos_logs() {
    local log_root="$HOME/Library/Logs"
    [[ -d "$log_root" ]] || return 0

    print_info "Removing user logs older than 7 days..."

    if [[ "$DRY_RUN" == "true" ]]; then
        local count
        count=$(find "$log_root" -type f -mtime +7 2>/dev/null | wc -l | tr -d ' ')
        print_info "[DRY RUN] Would remove $count log file(s) from ~/Library/Logs"
        return 0
    fi

    find "$log_root" -type f -mtime +7 -delete 2>/dev/null || true
    print_info "Old user logs removed"
}

# Time Machine keeps local APFS snapshots that can hold tens of GB hostage.
clean_macos_snapshots() {
    command_exists tmutil || return 0

    local snapshots
    snapshots=$(tmutil listlocalsnapshots / 2>/dev/null | grep -c 'com.apple.TimeMachine' || true)
    if [[ -z "$snapshots" || "$snapshots" -eq 0 ]]; then
        return 0
    fi

    print_info "Found $snapshots local Time Machine snapshot(s)"

    if ! have_sudo; then
        print_warning "No sudo access, skipping local snapshot thinning"
        return 0
    fi

    # Ask APFS to reclaim up to 20GB, urgency 4 (most aggressive).
    run_cmd sudo tmutil thinlocalsnapshots / 21474836480 4 \
        || print_warning "Snapshot thinning reported errors"
}

clean_macos() {
    clean_macos_app_caches
    clean_macos_developer
    clean_macos_logs
    clean_macos_snapshots
}

# --- linux specific ---------------------------------------------------------

electron_app_running() {
    local dir=$1 lock pid
    if lock=$(readlink "$dir/SingletonLock" 2>/dev/null); then
        pid=${lock##*-}
        [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null && return 0
    fi
    pgrep -f -- "$dir" >/dev/null 2>&1
}

clean_electron_caches() {
    local config_root="${XDG_CONFIG_HOME:-$HOME/.config}" app dir sub
    print_info "Cleaning Electron app caches..."
    reset_quiet_tally

    for app in "${ELECTRON_APPS[@]}"; do
        dir="$config_root/$app"
        [[ -d "$dir" ]] || continue
        if electron_app_running "$dir"; then
            print_warning "Skipping $app caches — $app is running"
            continue
        fi
        for sub in "${ELECTRON_CACHE_DIRS[@]}"; do
            purge_dir_contents "$dir/$sub" "$(home_label "$dir")/$sub"
        done
    done

    report_quiet_tally "smaller app caches"
}

clean_linux() {
    clean_electron_caches

    print_info "Cleaning journal logs (keeping last 7 days)..."
    if ! command_exists journalctl; then
        print_info "journalctl not present, skipping journal cleanup"
    elif have_sudo; then
        run_cmd sudo journalctl --vacuum-time=7d
    else
        print_warning "No sudo access, skipping journal cleanup"
    fi
}

# --- entry point ------------------------------------------------------------

clean_disk() {
    local before after
    before=$(free_space_kb)

    print_info "Cleaning disk space on $OS_FAMILY..."
    if [[ "$DRY_RUN" == "true" ]]; then
        print_warning "DRY RUN MODE: nothing will be deleted"
    fi
    print_info "Free space before: $(human_kb "$before")"

    # Tool-managed cleanup first: each tool knows which of its own files are
    # still needed. The broad sweeps afterwards only mop up what is left.
    clean_system_packages
    clean_language_package_managers
    prune_toolchains

    # The XDG cache dir exists on macOS too (uv, mise, and friends use it).
    # shellcheck disable=SC2088 # a display label, not a path to expand
    purge_dir_contents "${XDG_CACHE_HOME:-$HOME/.cache}" "~/.cache"

    if is_macos; then
        clean_macos
    elif is_linux; then
        clean_linux
    fi

    clean_containers
    clean_dev_artifacts
    clean_trash

    after=$(free_space_kb)

    echo ""
    print_success "Disk cleanup complete"
    print_info "Removed from tracked paths: $(human_kb "$RECLAIMED_KB")"

    if [[ "$DRY_RUN" != "true" ]]; then
        print_info "Free space after:  $(human_kb "$after")"
        # Deletions done by package managers are not counted in RECLAIMED_KB,
        # so report the volume-level delta as the authoritative number.
        if [[ "$after" -gt "$before" ]]; then
            print_success "Net space reclaimed: $(human_kb "$(( after - before ))")"
        fi
    fi

    if [[ "$CLEAN_TRASH" != "true" ]]; then
        print_info "Trash was left alone. Pass --trash to empty it as well."
    fi
    if [[ "$CLEAN_DEV" != "true" ]]; then
        print_info "Dev artifacts were left alone. Pass --dev[=DAYS] to clear them in repos idle for DAYS (default $DEV_STALE_DAYS)."
    fi
}

# Run if not sourced
if ! is_sourced; then
    parse_clean_args "$@"
    clean_disk
fi
