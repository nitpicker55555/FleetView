#!/bin/bash
# Package FleetView into a double-clickable FleetView.app bundle.
#   ./scripts/package_app.sh            → builds ./FleetView.app (release)
#   ./scripts/package_app.sh --install  → ensures tmux and treeflow are available and copies to /Applications
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Match Tooling.find's Homebrew paths even when launched with a minimal PATH.
# Keep the PATH adjustment local to the dependency check.
require_fleetview_tmux() {
    local PATH="/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:$PATH"
    if ! command -v tmux >/dev/null 2>&1; then
        if ! command -v brew >/dev/null 2>&1; then
            echo "FleetView requires tmux. Install tmux or Homebrew and retry --install." >&2
            return 1
        fi
        echo "▸ Installing tmux for persistent terminal sessions…"
        brew install tmux || return 1
        hash -r
    fi
    if ! tmux -V; then
        echo "Cannot run tmux. Repair your tmux installation and retry --install." >&2
        return 1
    fi
}

# treeflow opens a Codex conversation at a past node (SearchOpen.planCodexNode); FleetView has its
# own Swift port of the Claude side only. Asked whether it RUNS, not whether it is on PATH: pipx
# leaves the launcher behind when the package it points at is gone.
TREEFLOW_SOURCE="git+https://github.com/nitpicker55555/Agent-Treeflow.git"
require_fleetview_treeflow() {
    local PATH="$HOME/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:$PATH"
    # --version arrived in 0.2.0, the first version that reads what Codex writes now.
    if treeflow --version 2>/dev/null; then return 0; fi
    if ! command -v pipx >/dev/null 2>&1; then
        if ! command -v brew >/dev/null 2>&1; then
            echo "FleetView requires treeflow. Install pipx or Homebrew and retry --install." >&2
            return 1
        fi
        echo "▸ Installing pipx for treeflow…"
        brew install pipx || return 1
        hash -r
    fi
    if treeflow --help >/dev/null 2>&1; then
        echo "▸ Updating treeflow…"
        pipx upgrade treeflow || pipx install "$TREEFLOW_SOURCE" || true
    else
        echo "▸ Installing treeflow for Codex conversation history…"
        # Not `install --force`: with uv as its backend pipx cannot replace an existing environment.
        pipx uninstall treeflow >/dev/null 2>&1 || true
        pipx install "$TREEFLOW_SOURCE" || return 1
    fi
    hash -r
    if treeflow --version 2>/dev/null; then return 0; fi
    if treeflow --help >/dev/null 2>&1; then
        echo "! treeflow is older than 0.2.0 — recent Codex conversations may open at the wrong node" >&2
        return 0
    fi
    echo "Cannot run treeflow. Repair it (pipx reinstall treeflow) and retry --install." >&2
    return 1
}

if [[ "${1:-}" == "--install" ]]; then
    require_fleetview_tmux
    require_fleetview_treeflow
fi

# The version the bundle claims. "Check for Updates" compares the GitHub release tag against it and
# every audit line carries it, so a build that lies about its version is a build whose logs lie too.
# Override when cutting a release: FV_VERSION=0.5.1 ./scripts/package_app.sh --install
VERSION="${FV_VERSION:-0.5.1}"
# Commit count as the build number: monotonic, needs no bookkeeping, and tells two builds of the
# same version apart — which is the normal case here, where installs run far ahead of releases.
BUILD="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"

echo "▸ Building release binary (this compiles SwiftTerm too the first time)…"
swift build -c release

BIN="$ROOT/.build/release/FleetView"
APP="$ROOT/FleetView.app"

echo "▸ Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/FleetView"
# project-manager rides along: GET /pm runs it on this machine for a caller on another one, and an
# installed app must not depend on the checkout it was built from still being where it was.
cp "$ROOT/scripts/project-manager" "$APP/Contents/Resources/project-manager"
# The file window's editor page, built and committed in Editor/dist. Without it the window opens
# with an empty editor and only a note saying so — refuse rather than ship that.
if [ ! -f "$ROOT/Editor/dist/editor.js" ]; then
  echo "✗ Editor/dist/editor.js is missing — run Editor/build.sh first" >&2
  exit 1
fi
mkdir -p "$APP/Contents/Resources/editor"
cp "$ROOT/Editor/dist/index.html" "$ROOT/Editor/dist/editor.js" "$ROOT/Editor/dist/editor.css" \
   "$ROOT/Editor/dist/THIRD_PARTY_LICENSES.txt" "$APP/Contents/Resources/editor/"
# Agent CLIs other than Claude Code and Codex, one file each (Adapters/README.md).
mkdir -p "$APP/Contents/Resources/adapters"
find "$ROOT/Adapters" -maxdepth 1 -name '*.json' -exec cp {} "$APP/Contents/Resources/adapters/" \;

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>FleetView</string>
    <key>CFBundleDisplayName</key><string>FleetView</string>
    <!-- Every TCC grant, the UserDefaults domain and the WebKit data are keyed on this id, and the
         signature's designated requirement embeds it. Changing it makes macOS see a different app:
         each permission has to be added again under the new id. -->
    <key>CFBundleIdentifier</key><string>fun.puzhen.fleetview</string>
    <key>CFBundleExecutable</key><string>FleetView</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$BUILD</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <!-- Where this bundle was built from. A first run with no state.json opens that checkout as its
         first project, so a fresh install lands on something instead of an empty board. Recorded at
         package time because the installed app in /Applications has no other way to know. -->
    <key>FVSourceRepo</key><string>$ROOT</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>LSUIElement</key><false/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <!-- FleetView talks plain HTTP to FleetViews on private networks. Its own server offers no TLS
         and no certificate, and neither does any peer's, so ATS's model — public internet, TLS
         everywhere — does not describe this app's traffic at all.

         NSAllowsLocalNetworking is NOT enough and is deliberately absent. It exempts RFC1918
         (10/8, 172.16/12, 192.168/16) and .local, while Tailscale addresses live in 100.64.0.0/10
         — CGNAT, not private — so every request to a tailnet peer failed with NSURLErrorDomain
         -1022 while the same URL answered fine from curl, which ATS does not police. The addresses
         are only known at run time, so they cannot be listed as exceptions.

         The trap: naming NSAllowsLocalNetworking alongside NSAllowsArbitraryLoads makes modern
         macOS ignore the latter, and the -1022 comes straight back. Measured, not assumed — both
         keys together still failed; removing this one is what let the request through.

         So ATS is off in general and put back, strictly, for the only public host this app
         contacts (github.com, for update checks and release downloads; api.github.com is covered
         by NSIncludesSubdomains). -->
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsArbitraryLoads</key><true/>
        <key>NSExceptionDomains</key>
        <dict>
            <key>github.com</key>
            <dict>
                <key>NSIncludesSubdomains</key><true/>
                <key>NSExceptionMinimumTLSVersion</key><string>TLSv1.2</string>
                <key>NSExceptionRequiresForwardSecrecy</key><true/>
            </dict>
        </dict>
    </dict>
</dict>
</plist>
PLIST

# Sign with a stable identity if one exists, and only fall back to ad-hoc if none does.
#
# This is what decides whether the permissions you grant survive the next install. TCC identifies an
# app by its designated requirement, and the two forms are not comparable:
#
#   ad-hoc   designated => cdhash H"aa3d8a32…"                        ← the binary itself
#   identity designated => identifier FleetView and certificate leaf = H"4904e521…"
#
# An ad-hoc signature *is* the hash of the build, so every rebuild is a different app as far as
# macOS is concerned, and every grant — Full Disk Access included — is void the moment you install.
# That is the "why does it keep asking me" you were about to ask about. (The old comment here
# claimed ad-hoc kept permissions stable across rebuilds. It does the opposite.)
#
# Create the identity once, then it is picked up automatically:
#   Keychain Access → Certificate Assistant → Create a Certificate…
#   name: FleetView Local Signing · type: Code Signing · self-signed
FV_SIGN_ID="${FV_SIGN_ID:-FleetView Local Signing}"
if security find-identity -p codesigning | grep -qF "$FV_SIGN_ID"; then
    echo "▸ Signing with \"$FV_SIGN_ID\" (permissions will survive this install)"
    codesign --force --deep --sign "$FV_SIGN_ID" "$APP" >/dev/null 2>&1 \
        || { echo "  ! signing failed — falling back to ad-hoc; macOS will re-ask for permissions"
             codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true; }
else
    echo "▸ No \"$FV_SIGN_ID\" identity — signing ad-hoc; macOS will re-ask for permissions"
    codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true
fi

echo "▸ Built $APP  (version $VERSION, build $BUILD)"

if [[ "${1:-}" == "--install" ]]; then
    echo "▸ Installing to /Applications"
    rm -rf "/Applications/FleetView.app"
    ditto "$APP" "/Applications/FleetView.app"
    echo "▸ Installed /Applications/FleetView.app"
fi

echo "✓ Done."
