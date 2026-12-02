#!/usr/bin/env nu

# Launch an agent in tmux from a JSON spec, handing its argv to tmux as separate
# arguments so no shell ever parses the prompt.
#
# Usage:
#   nu launch.nu <spec.json>                    # launch beside the caller's pane
#   nu launch.nu <spec.json> --target <target>  # explicit user-supplied tmux target
#
# The spec is {"directory": "/abs/dir", "layout": "window" | "pane", "argv": [...]};
# layout defaults to window. Prints the session, window and pane IDs as JSON.

def main [
  spec: path        # JSON launch specification
  --target: string  # Explicit user-supplied tmux target
] {
  try {
    launch (open --raw $spec | from json) $target | to json --raw | print
  } catch {|error|
    print --stderr $"Agent launch unconfirmed: ($error.msg). Inspect tmux before retrying."
    exit 1
  }
}

def launch [spec: record, target?: string] {
  let argv = $spec.argv?
  let valid = (($argv | describe) == "list<string>"
    and ($argv | is-not-empty)
    and ($argv.0 | is-not-empty)
    and not ($argv.0 | str starts-with "-")
    and ($argv | all {|arg| not ($arg | str contains (char nul)) }))
  if not $valid {
    error make {msg: "argv must be a nonempty array of strings beginning with a command"}
  }
  let directory = $spec.directory?
  if ($directory | describe) != "string" or not ($directory | str starts-with "/") or ($directory | path expand | path type) != "dir" {
    error make {msg: "directory must be an existing absolute directory"}
  }
  let layout = $spec.layout? | default "window"
  if $layout not-in ["window" "pane"] {
    error make {msg: "layout must be window or pane"}
  }

  let location = resolve $target
  let create = if $layout == "window" {
    ["new-window" "-t" $"($location.session_id):"]
  } else {
    ["split-window" "-h" "-t" $location.pane_id]
  }
  # The agent inherits the caller's GitHub token; tmux would otherwise give it
  # the tmux server's environment.
  let token = if ($env.GH_TOKEN? | is-not-empty) { ["-e" $"GH_TOKEN=($env.GH_TOKEN)"] } else { [] }
  # fish receives the argv as $argv, never parsing it, and leaves a shell in the
  # pane when the agent exits. The INT handler keeps a Ctrl+C from ending the
  # script along with the agent; `command` skips the fish wrappers that would
  # fetch a token again. Without fish, tmux execs the argv directly.
  let fish = which fish | where type == external | get path.0?
  let runner = if $fish != null {
    [$fish "--login" "-c" $"function __keep_pane --on-signal INT; end; command $argv; exec ($fish) --login"]
  } else {
    ["/usr/bin/env"]
  }
  let ids = exec-checked ["tmux" ...$create ...$token "-d" "-P" "-F" "#{window_id} #{pane_id}"
    "-c" $directory "--" ...$runner ...$argv] | split row " "
  {session_id: $location.session_id, window_id: $ids.0, pane_id: $ids.1,
   directory: $directory, layout: $layout}
}

# Codex's shared daemon can carry a stale TMUX_PANE, so a Codex caller's pane is
# found through Muxify by its thread ID. Other harnesses use their live pane.
def resolve [target?: string] {
  let thread = [$env.CODEX_THREAD_ID? $env.CODEX_SESSION_ID?] | compact --empty | get 0?
  let target = if $target != null {
    $target
  } else if $thread != null {
    let matches = exec-checked ["muxify" "agent" "list" "--json"] | from json | get agents
      | where {|item| $item.agent?.kind? == "codex" and $item.agent?.conversation? == $thread }
    if ($matches | length) != 1 {
      error make {msg: $"Expected one tmux pane for Codex thread ($thread); found ($matches | length). Supply an explicit tmux target"}
    }
    $matches.0.pane_id
  } else if ($env.TMUX_PANE? | is-not-empty) {
    $env.TMUX_PANE
  } else {
    error make {msg: "No caller pane is available. Supply an explicit tmux target"}
  }

  let location = exec-checked ["tmux" "display-message" "-p" "-t" $target "#{session_id} #{window_id} #{pane_id}"]
  # tmux can return success with empty fields for a nonexistent target.
  if not ($location =~ '^\$\d+ @\d+ %\d+$') {
    error make {msg: $"tmux target '($target)' did not resolve to a live pane"}
  }
  let ids = $location | split row " "
  {session_id: $ids.0, window_id: $ids.1, pane_id: $ids.2}
}

def exec-checked [command: list<string>] {
  let result = run-external ...$command | complete
  if $result.exit_code != 0 {
    error make {msg: $"($command.0) failed: ($result.stderr | str trim)"}
  }
  $result.stdout | str trim
}
