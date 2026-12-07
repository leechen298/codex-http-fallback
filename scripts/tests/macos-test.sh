#!/bin/bash
set -euo pipefail

test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
source "$test_dir/../macos.sh"

scratch=$(mktemp -d "$test_dir/.test-state.XXXXXX")
trap 'rm -rf "$scratch"' EXIT
library_dir="$scratch/Test & Library"
fixture_bundle="$scratch/Mock ChatGPT & Codex"
fixture_patch="$scratch/patched-codex"
mock_env="$scratch/environment"
mock_job="$scratch/job"
mock_bootstrap_failure="$scratch/bootstrap-fails"

make_binary() {
    local path=$1 initial_message=$2
    mkdir -p "$(dirname "$path")"
    cat > "$path" <<EOF
#!/bin/bash
if [[ "\${1:-}" == --version ]]; then
    printf 'codex-cli %s\\n' '$patched_version'
else
    printf '%s\\n' '$initial_message' "\$@"
fi
EOF
    chmod +x "$path"
}

launchctl_for_user() {
    case "$1" in
        print) [[ "$2" == "$gui_domain" || ( "$2" == "$agent_service" && -f "$mock_job" ) ]] ;;
        bootstrap)
            [[ "$2" == "$gui_domain" && "$3" == "$agent_plist" && ! -f "$mock_bootstrap_failure" ]] || return 1
            /usr/bin/plutil -lint -s "$3"
            touch "$mock_job"
            ;;
        bootout) [[ "$2" == "$agent_service" ]] && rm "$mock_job" ;;
        getenv) [[ "$2" == CODEX_CLI_PATH ]] || return 1; [[ ! -f "$mock_env" ]] || cat "$mock_env" ;;
        setenv) [[ "$2" == CODEX_CLI_PATH ]] && printf '%s' "$3" > "$mock_env" ;;
        unsetenv) [[ "$2" == CODEX_CLI_PATH ]] && rm "$mock_env" ;;
        *) return 1 ;;
    esac
}

configure_paths "$library_dir" "$fixture_bundle"
mkdir -p "$fixture_bundle/codex-resources" "$fixture_bundle/codex-path"
printf '{"version":"%s"}\n' "$patched_version" > "$fixture_bundle/codex-package.json"
make_binary "$fixture_bundle/bin/codex" bundled
make_binary "$fixture_bundle/bin/codex-code-mode-host" helper
make_binary "$fixture_patch" patched

printf '/some/other/codex' > "$mock_env"
if install_patch "$fixture_patch" > "$scratch/conflict.log" 2>&1; then
    error 'Install succeeded with a conflicting override.'
fi
[[ "$(cat "$mock_env")" == /some/other/codex && ! -e "$agent_plist" ]]
rm "$mock_env"

touch "$mock_bootstrap_failure"
if install_patch "$fixture_patch" > "$scratch/bootstrap.log" 2>&1; then
    error 'Install succeeded after a launchd bootstrap failure.'
fi
[[ ! -e "$agent_plist" && ! -e "$mock_env" ]]
rm "$mock_bootstrap_failure"

install_patch "$fixture_patch"
[[ "$(cat "$mock_env")" == "$managed_wrapper" ]]
[[ "$(/usr/bin/plutil -extract ProgramArguments.4 raw "$agent_plist")" == "$managed_wrapper" ]]
[[ "$(readlink "$install_dir/bin/codex-code-mode-host")" == "$fixture_bundle/bin/codex-code-mode-host" ]]
[[ "$("$managed_wrapper" app-server 'argument with spaces')" == $'patched\napp-server\nargument with spaces' ]]
patch_status > "$scratch/status.log"
grep -F 'Launch environment: patched' "$scratch/status.log"
children=$(patched_chatgpt_children <<EOF
31 1 /Applications/ChatGPT.app/Contents/MacOS/ChatGPT
32 31 /Applications/ChatGPT.app/Contents/Frameworks/ChatGPT Helper
33 32 $patched_codex
34 1 $patched_codex
EOF
)
[[ "$children" == 33 ]]

# Updating the same patch preserves the registered LaunchAgent and selected wrapper.
install_patch "$fixture_patch"
[[ -f "$mock_job" && "$(cat "$mock_env")" == "$managed_wrapper" ]]

# The wrapper returns to the current bundled CLI after an automatic App upgrade.
printf '{"version":"0.175.0"}\n' > "$fixture_bundle/codex-package.json"
[[ "$("$managed_wrapper" app-server)" == $'bundled\napp-server' ]]
if patch_status > "$scratch/status.log"; then
    error 'Status reported the patch active after a version change.'
fi
grep -F 'Launch environment: using bundled Codex 0.175.0' "$scratch/status.log"

printf '{"version":"%s"}\n' "$patched_version" > "$fixture_bundle/codex-package.json"
rm "$install_dir/bin/codex-code-mode-host"
[[ "$("$managed_wrapper" app-server)" == $'bundled\napp-server' ]]
install_patch "$fixture_patch"

# A different backend picked after this installation remains selected on uninstall.
printf '/some/other/codex' > "$mock_env"
uninstall_patch
[[ "$(cat "$mock_env")" == /some/other/codex && ! -e "$agent_plist" && ! -e "$mock_job" ]]
[[ -x "$patched_codex" ]]
rm "$mock_env"
install_patch "$fixture_patch"
uninstall_patch
[[ ! -e "$mock_env" && ! -e "$agent_plist" && ! -e "$mock_job" && -x "$patched_codex" ]]

printf 'Verified launch agent ownership, compatible startup, update fallback, and rollback.\n'
