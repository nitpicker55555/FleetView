# Supporting another agent CLI

FleetView knows Claude Code and Codex by itself. Any other agent CLI gets a card that knows what it is
doing through an **adapter**: one JSON file in this folder. Adding one takes no Swift, and it cannot
break anybody else's agent.

| With an adapter, a card | Only Claude Code and Codex have |
|---|---|
| shows working / needs you / idle, and the run time | the chat view (the web shows the terminal's screen instead) |
| has the CLI's mark, on the desktop and the web | ⌘K search and the session tree |
| resumes its conversation when it is reopened, moved or restored | token counts |
| duplicates into a branch, if the CLI can fork | commits credited to a card |
| can be listed, read, prompted and waited for with `project-manager` | the removed-cards drawer (`project-manager restore <session>` works) |

Everything in the right column is read from the transcript, whose format differs for every CLI. That is
code, not an adapter.

## Write one

Say your CLI is `mycli`.

1. Write `~/.fleetview/adapters/mycli.json`. FleetView reads that folder while it runs, so there is
   nothing to build or restart:

   ```json
   {
     "schema": 1,
     "id": "mycli",
     "name": "My CLI",
     "commands": ["mycli"],
     "reports": "fleetview",
     "resume": ["mycli", "--resume", "{session}"]
   }
   ```

2. See whether it was accepted. Every mistake is listed, with what is wrong:

   ```bash
   curl -s "localhost:$(cat ~/.fleetview/web-port)/adapters"
   ```

3. Start the CLI in a card and watch the card while it works, asks something and finishes. Close the
   card and click it: the conversation should come back.

4. Send it: move the file to `Adapters/mycli.json`, run `swift run FleetViewAuditTests` (it does not
   build the app), and open a pull request with that file, plus its screens if it has `screen`
   rules. Please say which version of the CLI you tried it with, and only send what you have run.

A file in `~/.fleetview/adapters/` replaces the shipped one with the same `id`, which is also how to
fix one for yourself before the fix is released.

## How FleetView learns what it is doing

Take the first that fits.

**1. The CLI already reports to [herdr](https://herdr.dev).** Put `"reports": "herdr"`. FleetView gives
the CLI herdr's variables while it runs and understands `herdr pane report-agent` and
`pane release-agent`, so the CLI needs no change. This needs zsh, and a CLI that reports by running
`$HERDR_BIN_PATH`; one that talks to herdr's socket itself is not supported.

**2. The CLI has hooks or plugins, or it is yours.** Put `"reports": "fleetview"` and have it run, on
every change:

```bash
~/.fleetview/bin/fleetview-agent report --agent mycli --state working --session "$ID" --prompt "$TEXT"
~/.fleetview/bin/fleetview-agent report --agent mycli --state blocked      # a question, a permission
~/.fleetview/bin/fleetview-agent report --agent mycli --state idle --session "$ID" -- mycli --resume "$ID"
~/.fleetview/bin/fleetview-agent release --agent mycli                     # it is quitting
```

| Option | |
|---|---|
| `--agent` | the adapter's `id`. Required |
| `--state` | `working`, `blocked` or `idle`; leave it out to report only the rest |
| `--session` | what names the conversation. A new one means a new conversation on the card |
| `--prompt` | what the user asked, shown on the card |
| `--seq` | a number that only grows, if reports can overtake each other: an older one is dropped |
| `-- …` | the command that resumes this conversation, one argument each. Wins over `resume` |

The card is found through `FLEETVIEW_TERM_ID`, which every process in a card inherits; without it the
command does nothing, so it is safe to leave in a hook for good. It takes a few milliseconds and never
fails the hook. A report FleetView cannot use is explained in `~/.fleetview/fleetview.log`.

**Report the state only if every change is reported.** Many CLIs have hooks for the start and end of a turn
and none for one that was interrupted, or for a permission that was refused, and a card would then stay on
"working" for good. For such a CLI leave `--state` out, report the session and the prompt, and let `screen`
rules say the state.

This works with no adapter at all. The adapter adds the name, the colour and `resume`.

**3. Neither.** Then the bottom of its screen is read once a second:

```json
"screen": {
  "blocked": ["^ *Allow this command\\? \\[y/n\\]"],
  "working": ["^ *[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏] .*esc to interrupt"]
}
```

Rules are regular expressions, and `^` and `$` match at every line. They see the last 15 lines as plain
text (`"lines"` changes that). `blocked` is tried first, then `working`; if nothing matches, the agent
is idle. Match the CLI's own status line or dialog as exactly as you can. The conversation is on the
same screen, and a loose `blocked` rule calls someone over for nothing.

Screens come with samples, which the tests hold the rules to. Save one of each state as
`Tests/AdapterScreens/<id>/<state>-<what>.txt`, where the state is `working`, `blocked` or `idle`:

```bash
# clicking the short id on a card copies the whole one
tmux -L fleetview capture-pane -p -t "fv_$(echo "$CARD_ID" | tr -d - | tr A-Z a-z)" > blocked-shell-command.txt
```

Look through a sample before you send it. It is a picture of your terminal.

## The fields

| Field | |
|---|---|
| `schema` | `1` |
| `id` | a–z, 0–9, `.`, `_`, `-`; also the file's name. Never changes once shipped: cards are saved under it |
| `name` | as people write it |
| `homepage` | optional |
| `commands` | the words that start it, without a path. `uv run mycli`, `npx mycli@latest` and the like are recognised as well |
| `reports` | `"fleetview"` or `"herdr"`, as above |
| `screen` | `blocked`, `working`, `lines`, as above. It may be given beside `reports`: the first report with a `--state` puts an end to reading the screen |
| `resume` | the command that brings a conversation back, one argument per element. `{session}` and `{cwd}` are filled in; `{cwd}` is the folder the CLI was started in, and the command is run there |
| `fork` | the same for a branch of it, used by Duplicate. Must contain `{session}` |
| `oneShot` | arguments that make it a plain command, such as `["login", "exec"]`. `--version`, `--help` and `-h` always do |
| `color` | `{ "light": "#RRGGBB", "dark": "#RRGGBB" }`, for the mark in each theme |
| `icon` | the mark: the `d` of one SVG path on a 24×24 grid, up to 2048 characters. Without it, the first letter of `name` in a box |

The icon is filled, not stroked, and takes the card's colour. It is drawn 13 points wide, so a simple shape
reads better than an exact logo. For an SVG with several paths, join their `d`s into one. Only send a logo
you may use.

A field not listed here is an error, so that a typing mistake is not silently ignored.

## Good to know

- `resume` is typed into the user's shell. Do not add options that skip permission prompts; the CLI's
  own report may carry the ones the user started it with.
- A CLI that is run by the agent in front, such as a `claude -p` in a tool call, does not take over
  the card.
- Cards opened before FleetView was updated to a version with adapters have the old shell integration.
  Reports work there, herdr's variables do not. Open a new card.
- The code is in `Sources/FleetViewAgents/` (the format, the reports, the two scripts) and
  `Sources/FleetView/State/AdapterCoordinator.swift` (what they do to a card). The reasons behind it are in
  [the design note](../docs/design/2026-12-30-agent-adapters.md).
