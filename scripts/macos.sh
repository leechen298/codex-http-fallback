#!/bin/bash
set -euo pipefail

usage() {
    cat <<'EOF'
Usage:
  scripts/macos.sh install /path/to/patched/codex
  scripts/macos.sh status
  scripts/macos.sh uninstall

This manages the patched backend for ChatGPT launches in the current macOS
login session. Uninstall disables future use and retains the executable for
any ChatGPT instance that is still running.
EOF
}

error() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

configure_paths() {
    local library_dir=$1
    bundled_codex_dir=${2:-/Applications/ChatGPT.app/Contents/Resources/codex-cli}
    patched_version=0.174.0-alpha.17
    agent_label=io.github.leechen298.codex-http-fallback
    gui_domain="gui/$(id -u)"
    agent_service="$gui_domain/$agent_label"
    agent_dir="$library_dir/LaunchAgents"
    agent_plist="$agent_dir/$agent_label.plist"
    install_dir="$library_dir/Application Support/Codex HTTP Fallback"
    managed_wrapper="$install_dir/bin/codex"
    patched_codex="$install_dir/CodexCLI.app/Contents/MacOS/codex"
}

launchctl_for_user() {
    /bin/launchctl "$@"
}

require_owned_override() {
    local current
    current=$(launchctl_for_user getenv CODEX_CLI_PATH)
    if [[ -n "$current" && "$current" != "$managed_wrapper" ]]; then
        error 'CODEX_CLI_PATH already points to a different backend. The existing override was preserved.'
    fi
}

write_agent_plist() {
    local xml_path
    xml_path=$(printf '%s' "$managed_wrapper" | /usr/bin/sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g')
    cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$agent_label</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/sh</string>
        <string>-c</string>
        <string>current=\$(/bin/launchctl getenv CODEX_CLI_PATH) || exit 1
[ -x "\$1" ] || exit 1
if [ -n "\$current" ] &amp;&amp; [ "\$current" != "\$1" ]; then exit 0; fi
exec /bin/launchctl setenv CODEX_CLI_PATH "\$1"</string>
        <string>$agent_label</string>
        <string>$xml_path</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
</dict>
</plist>
EOF
}

write_wrapper() {
    printf '%s\n' '#!/bin/bash' 'set -euo pipefail'
    printf 'bundled_codex_dir=%q\npatched_version=%q\n' "$bundled_codex_dir" "$patched_version"
    cat <<'EOF'
install_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
current_version=$(/usr/bin/plutil -extract version raw "$bundled_codex_dir/codex-package.json" 2>/dev/null) || current_version=
patched_codex="$install_dir/CodexCLI.app/Contents/MacOS/codex"
if [[ "$current_version" == "$patched_version" && -x "$patched_codex" &&
      -x "$install_dir/bin/codex-code-mode-host" && -d "$install_dir/codex-resources" &&
      -d "$install_dir/codex-path" && -r "$install_dir/codex-package.json" ]]; then
    exec "$patched_codex" "$@"
fi

if [[ -x "$bundled_codex_dir/bin/codex" ]]; then
    exec "$bundled_codex_dir/bin/codex" "$@"
fi
exec "$bundled_codex_dir/CodexCLI.app/Contents/MacOS/codex" "$@"
EOF
}

link_bundled_file() {
    local relative_path=$1 target="$bundled_codex_dir/$1" link="$install_dir/$1"
    [[ -e "$target" ]] || error "The ChatGPT bundle is missing $relative_path."
    if [[ -L "$link" && "$(readlink "$link")" == "$target" ]]; then
        return
    fi
    [[ ! -e "$link" && ! -L "$link" ]] || error "A different file occupies $link. It was preserved."
    ln -s "$target" "$link"
}

install_patch() (
    local source_binary=$1 bundled_version staged_binary= staged_wrapper= staged_plist= installed_agent=false
    [[ -f "$source_binary" && -x "$source_binary" ]] || error 'Provide an executable patched Codex binary.'
    [[ "$source_binary" == /* ]] || source_binary="$PWD/$source_binary"
    launchctl_for_user print "$gui_domain" >/dev/null || error 'Run from the current macOS desktop session.'
    require_owned_override
    bundled_version=$(/usr/bin/plutil -extract version raw "$bundled_codex_dir/codex-package.json" 2>/dev/null) ||
        error "Cannot read the bundled Codex version under $bundled_codex_dir."
    [[ "$bundled_version" == "$patched_version" ]] ||
        error "ChatGPT ships Codex $bundled_version, but this patch targets $patched_version."
    [[ "$("$source_binary" --version)" == "codex-cli $patched_version" ]] ||
        error "The provided executable does not report Codex $patched_version."

    mkdir -p "$agent_dir" "$install_dir/bin" "$(dirname "$patched_codex")"
    trap '[[ -z "$staged_binary" ]] || rm -f "$staged_binary"; [[ -z "$staged_wrapper" ]] || rm -f "$staged_wrapper"; [[ -z "$staged_plist" ]] || rm -f "$staged_plist"' EXIT
    staged_binary=$(mktemp "$(dirname "$patched_codex")/.codex.XXXXXX")
    staged_wrapper=$(mktemp "$install_dir/bin/.codex-wrapper.XXXXXX")
    staged_plist=$(mktemp "$agent_dir/.codex-http-fallback.XXXXXX")
    /usr/bin/install -m 0755 "$source_binary" "$staged_binary"
    write_wrapper > "$staged_wrapper"
    chmod 0755 "$staged_wrapper"
    write_agent_plist > "$staged_plist"
    /usr/bin/plutil -lint -s "$staged_plist"

    link_bundled_file bin/codex-code-mode-host
    link_bundled_file codex-resources
    link_bundled_file codex-path
    link_bundled_file codex-package.json
    mv -f "$staged_binary" "$patched_codex"
    staged_binary=
    mv -f "$staged_wrapper" "$managed_wrapper"
    staged_wrapper=

    if [[ -e "$agent_plist" || -L "$agent_plist" ]]; then
        cmp -s "$staged_plist" "$agent_plist" || error "A different file occupies $agent_plist. It was preserved."
    elif launchctl_for_user print "$agent_service" >/dev/null 2>&1; then
        error "A registered LaunchAgent already uses $agent_label. It was preserved."
    else
        mv "$staged_plist" "$agent_plist"
        staged_plist=
        installed_agent=true
    fi

    if ! launchctl_for_user print "$agent_service" >/dev/null 2>&1; then
        if ! launchctl_for_user bootstrap "$gui_domain" "$agent_plist"; then
            if [[ "$installed_agent" == true ]]; then
                rm -f "$agent_plist"
            fi
            error 'The LaunchAgent could not be registered. The backend executable is available for a retry.'
        fi
    fi
    require_owned_override
    launchctl_for_user setenv CODEX_CLI_PATH "$managed_wrapper"
    printf 'Patched backend registered via %s\n' "$managed_wrapper"
    printf 'The next full ChatGPT launch from the Dock will use this backend.\n'
)

uninstall_patch() {
    local current
    if [[ -e "$agent_plist" || -L "$agent_plist" ]]; then
        write_agent_plist | cmp -s - "$agent_plist" || error "A different file occupies $agent_plist. It was preserved."
        if launchctl_for_user print "$agent_service" >/dev/null 2>&1; then
            launchctl_for_user bootout "$agent_service"
        fi
        rm -f "$agent_plist"
    fi
    current=$(launchctl_for_user getenv CODEX_CLI_PATH)
    if [[ "$current" == "$managed_wrapper" ]]; then
        launchctl_for_user unsetenv CODEX_CLI_PATH
    fi
    printf 'Automatic loading is disabled. A fresh ChatGPT launch uses the normal backend selection.\n'
    printf 'The executable remains available to existing processes at %s\n' "$patched_codex"
}

patched_chatgpt_children() {
    CODEX_HTTP_FALLBACK_PROCESS_PATH="$patched_codex" /usr/bin/awk '
        {
            pid = $1
            parent[pid] = $2
            sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/, "")
            program[pid] = $0
        }
        END {
            for (pid in program) {
                if (program[pid] != ENVIRON["CODEX_HTTP_FALLBACK_PROCESS_PATH"]) continue
                ancestor = parent[pid]
                while (ancestor > 1 && ancestor in program) {
                    if (program[ancestor] ~ /\/ChatGPT\.app\/Contents\/MacOS\/ChatGPT$/) {
                        print pid
                        break
                    }
                    ancestor = parent[ancestor]
                }
            }
        }'
}

patch_status() {
    local current bundled_version children ready=true
    current=$(launchctl_for_user getenv CODEX_CLI_PATH)
    bundled_version=$(/usr/bin/plutil -extract version raw "$bundled_codex_dir/codex-package.json" 2>/dev/null) || bundled_version=unknown
    if [[ -x "$managed_wrapper" && -x "$patched_codex" && "$current" == "$managed_wrapper" ]]; then
        if [[ "$bundled_version" == "$patched_version" ]]; then
            printf 'Launch environment: patched (%s)\n' "$patched_codex"
        else
            printf 'Launch environment: using bundled Codex %s (patch targets %s)\n' "$bundled_version" "$patched_version"
            ready=false
        fi
    else
        printf 'Launch environment: patch inactive\n'
        ready=false
    fi
    if [[ -f "$agent_plist" ]] && launchctl_for_user print "$agent_service" >/dev/null 2>&1; then
        printf 'Login LaunchAgent: registered\n'
    else
        printf 'Login LaunchAgent: unregistered\n'
        ready=false
    fi
    children=$(/bin/ps -ww -axo pid=,ppid=,comm= | patched_chatgpt_children)
    if [[ -n "$children" ]]; then
        printf 'Live patched ChatGPT backend PIDs:\n%s\n' "$children"
    else
        printf 'Live patched ChatGPT backend: none observed\n'
    fi
    [[ "$ready" == true ]]
}

main() {
    [[ "$(uname -s)" == Darwin ]] || error 'This installer requires macOS.'
    [[ "$(id -u)" != 0 ]] || error 'Run as the signed-in user without sudo.'
    configure_paths "$HOME/Library"
    case "${1:-}" in
        install) [[ $# == 2 ]] || error 'Install requires the path to a patched Codex binary.'; install_patch "$2" ;;
        uninstall) [[ $# == 1 ]] || error 'Uninstall takes no arguments.'; uninstall_patch ;;
        status) [[ $# == 1 ]] || error 'Status takes no arguments.'; patch_status ;;
        -h|--help) usage ;;
        *) usage >&2; return 2 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
