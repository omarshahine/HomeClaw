#!/bin/sh
# The marketplace can update independently of the installed app.
set -efu
update_required() {
    echo "Please update HomeClaw to a build with safe migration previews (newer than build 212), then restart Claude Code." >&2
    exit 1
}

cli=${HOMECLAW_CLI:-}
if [ -z "$cli" ]; then
    for app in /Applications/HomeClaw.app "$HOME/Applications/HomeClaw.app"; do
        if [ -x "$app/Contents/MacOS/homeclaw-cli" ]; then
            cli="$app/Contents/MacOS/homeclaw-cli"
            break
        fi
    done
    if [ -z "$cli" ]; then
        cli=$(command -v homeclaw-cli) || update_required
    fi
fi

case "$cli" in
    /*) ;;
    *) echo "HOMECLAW_CLI must be an absolute path to homeclaw-cli." >&2; exit 1 ;;
esac

# Never give an old CLI the client's stdin, including during the probe.
capabilities=$("$cli" mcp --relay-capabilities </dev/null 2>/dev/null) || update_required
# Split the capability list on shell whitespace with glob expansion disabled.
for capability in $capabilities; do
    if [ "$capability" = migration-preview-guard ]; then
        exec "$cli" mcp
    fi
done
update_required
