import Foundation

/// The two scripts between an agent CLI and its card.
public enum AgentShell {

    /// `~/.fleetview/bin/fleetview-agent`: how a CLI tells its card what it is doing (AgentReport).
    ///
    /// Builtins and one `mv`, because a CLI may wait for it — some give up after 0.65 s — and may run it
    /// several times a turn. It judges nothing beyond the command word, so a new option needs no new
    /// script; what FleetView refuses is in ~/.fleetview/fleetview.log.
    public static let reporter = #"""
    #!/bin/bash
    # FleetView: an agent CLI telling the card it runs in what it is doing.
    #   fleetview-agent report --agent ID --state working|blocked|idle [--session ID] [--prompt TEXT] [-- RESUME…]
    #   fleetview-agent release --agent ID
    # Outside a FleetView card it does nothing. Rewritten at every launch of FleetView.
    # It also answers `pane report-agent` and `pane release-agent`, for CLIs that report to herdr.
    case "$1 $2" in
      "pane report-agent"|"pane report-agent-session"|"pane release-agent"|"pane report-metadata") term="$3" ;;
      report\ *|release\ *) term="$FLEETVIEW_TERM_ID" ;;
      *) echo "fleetview-agent: only 'report' and 'release' (or herdr's 'pane report-agent', 'pane release-agent')" >&2; exit 2 ;;
    esac
    [ -z "$term" ] && exit 0
    dir="$HOME/.fleetview/events"
    [ -d "$dir" ] || mkdir -p "$dir" || exit 0
    base="$dir/agent-$$-$RANDOM$RANDOM"
    printf '%s\0' "$term" "$@" > "$base.tmp" 2>/dev/null && mv -f "$base.tmp" "$base.agent" 2>/dev/null
    exit 0

    """#

    /// `~/.fleetview/shell/adapters.zsh`, read before every command typed in a card, so an adapter
    /// changed while FleetView runs counts from the next command on.
    ///
    /// herdr's variables are set for the one command that wants them and taken away after it. Left
    /// in every card's environment they would tell every program there that it runs inside herdr:
    /// herdr itself, and any agent whose herdr hooks are installed. Any word of the line will do —
    /// `cd x && mycli`, `uv run mycli`, an alias — since for a command that only mentions
    /// the name they are variables it never looks at.
    public static func zsh(herdrCommands: [String]) -> String { #"""
    # FleetView: what agent CLIs with an adapter need around them (Adapters/README.md). Generated; do not edit.
    typeset -ga fleetview_herdr_commands
    fleetview_herdr_commands=(\#(herdrCommands.map(AgentCommandLine.quoted).joined(separator: " ")))

    fleetview_adapter_enter() {
      emulate -L zsh
      local w
      for w in ${(z)1} ${(z)2}; do
        w=${(Q)w}
        w=${w:t}
        (( ${fleetview_herdr_commands[(Ie)${w%%@*}]} )) || continue
        export HERDR_ENV=1 HERDR_PANE_ID="$FLEETVIEW_TERM_ID"
        export HERDR_BIN_PATH="$HOME/.fleetview/bin/fleetview-agent"
        # Nothing listens here. The CLIs that report through the program only check that it is a path.
        export HERDR_SOCKET_PATH="$HOME/.fleetview/no-herdr.sock"
        FLEETVIEW_HERDR_SET=1
        return 0
      done
    }

    fleetview_adapter_leave() {
      [[ -n "$FLEETVIEW_HERDR_SET" ]] || return 0
      unset HERDR_ENV HERDR_PANE_ID HERDR_BIN_PATH HERDR_SOCKET_PATH FLEETVIEW_HERDR_SET
    }

    """# }
}
