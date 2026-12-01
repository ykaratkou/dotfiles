function _askclaudequick
  if test (count $argv) -eq 0
    echo "Usage: ?? <prompt>"
    return 1
  end

  set base_instruction "You are a terminal CLI helper tool. Be concise and practical."
  set user_prompt (string join " " $argv)
  set prompt "$base_instruction\n\n$user_prompt"

  set session_id (uuidgen | string lower)

  claude -p --session-id $session_id $prompt

  while true
    echo ""
    read -P (set_color blue)">> "(set_color normal) followup

    if test -z "$followup"
      break
    end

    claude --model haiku -p --resume $session_id $followup
  end
end

alias ??='_askclaudequick'

# Agents get their own GitHub token from 1Password, resolved at launch.
if test (uname) = Darwin; and test -f ~/.config/agent.env
  for agent in claude codex opencode
    function $agent --wraps $agent -V agent
      op run --no-masking --env-file ~/.config/agent.env -- command $agent $argv
    end
  end
end

alias oc='opencode --auto'
alias cc="claude --dangerously-skip-permissions"
set -x CLAUDE_CODE_NO_FLICKER "1"
alias co="codex --dangerously-bypass-approvals-and-sandbox"
