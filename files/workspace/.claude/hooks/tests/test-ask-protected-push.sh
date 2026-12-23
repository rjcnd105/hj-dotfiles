#!/usr/bin/env bash
set -euo pipefail

HOOK="$(cd "$(dirname "$0")/.." && pwd)/ask-protected-push.sh"
USE_RUST=0
if [ "${HOOK_USE_SH:-0}" != "1" ] && [ -x "${HJ_GUARD_BIN:-$HOME/.local/bin/hj-guard}" ]; then
  USE_RUST=1
  GUARD_BIN="${HJ_GUARD_BIN:-$HOME/.local/bin/hj-guard}"
fi
exec_hook() {
  if [ "$USE_RUST" = "1" ]; then
    "$GUARD_BIN" "$@"
  else
    sh "$HOOK" "$@"
  fi
}
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

R="$TMP/work/gm/fixture"
O="$TMP/other"
mkdir -p "$TMP/work/gm" "$O"
git init -q --bare "$TMP/work/gm/origin.git"
git init -q -b main "$R"
git -C "$R" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$R" remote add origin "$TMP/work/gm/origin.git"
git -C "$R" push -q origin main
git -C "$R" checkout -q -b feature/x
git -C "$R" push -q -u origin feature/x
git init -q -b feat "$O"
git -C "$O" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init

fail=0
total=0
run() {
  local label=$1 expect=$2 cwd=$3 cmd=$4 out res
  total=$((total + 1))
  out=$(jq -cn --arg c "$cmd" --arg d "$cwd" '{tool_name:"Bash",cwd:$d,tool_input:{command:$c}}' | exec_hook)
  if [ -z "$out" ]; then res=PASS; else res=ASK; fi
  if [ "$res" != "$expect" ]; then
    printf 'FAIL [%02d] got=%-4s exp=%-4s %s\n' "$total" "$res" "$expect" "$label" >&2
    fail=$((fail + 1))
  fi
}
ag() {
  local label=$1 expect=$2 cwd=$3 cmd=$4 out res
  total=$((total + 1))
  out=$(jq -cn --arg c "$cmd" --arg d "$cwd" '{cwd:$d,toolCall:{name:"run_command",args:{CommandLine:$c}}}' | exec_hook --antigravity)
  case "$out" in *force_ask*) res=ASK ;; *'"allow"'*) res=PASS ;; *) res="ERR($out)" ;; esac
  if [ "$res" != "$expect" ]; then
    printf 'FAIL [%02d] got=%-4s exp=%-4s AG:%s\n' "$total" "$res" "$expect" "$label" >&2
    fail=$((fail + 1))
  fi
}
ag_raw() {
  local label=$1 expect=$2 payload=$3 out res
  total=$((total + 1))
  out=$(printf '%s' "$payload" | exec_hook --antigravity)
  case "$out" in *force_ask*) res=ASK ;; *'"allow"'*) res=PASS ;; *) res="ERR($out)" ;; esac
  if [ "$res" != "$expect" ]; then
    printf 'FAIL [%02d] got=%-4s exp=%-4s AG_RAW:%s -> %s\n' "$total" "$res" "$expect" "$label" "$out" >&2
    fail=$((fail + 1))
  fi
}
claude_raw() {
  local label=$1 expect=$2 payload=$3 out res
  total=$((total + 1))
  out=$(printf '%s' "$payload" | exec_hook)
  if [ -z "$out" ]; then res=PASS; else res=ASK; fi
  if [ "$res" != "$expect" ]; then
    printf 'FAIL [%02d] got=%-4s exp=%-4s CLAUDE_RAW:%s\n' "$total" "$res" "$expect" "$label" >&2
    fail=$((fail + 1))
  fi
}

NL=$'\n'
# Baseline (cwd=gm fixture on feature/x)
run "push origin main"                   ASK  "$R" 'git push origin main'
run "push origin HEAD:main"              ASK  "$R" 'git push origin HEAD:main'
run "push origin feature/x"              PASS "$R" 'git push origin feature/x'
run "push (no args, feature)"            PASS "$R" 'git push'
run "push origin +HEAD:refs/heads/main"  ASK  "$R" 'git push origin +HEAD:refs/heads/main'
run "push origin :main (delete)"         ASK  "$R" 'git push origin :main'
run "push --all"                         ASK  "$R" 'git push --all origin'
run "quoted refspec"                     ASK  "$R" 'git push origin "HEAD:main"'
run "sh -c wrapper"                      ASK  "$R" "sh -c 'git push origin main'"
run "subshell cd"                        ASK  "$O" "(cd $R && git push origin main)"
run "git -C"                             ASK  "$O" "git -C $R push origin main"
run "xargs"                              ASK  "$R" 'echo main | xargs git push origin'
run "var refspec"                        ASK  "$R" 'B=main; git push origin HEAD:$B'
run "&& chain"                           ASK  "$R" 'git fetch && git push origin main && echo ok'
run "non-gm repo main"                   PASS "$O" 'git push origin main'
run "gm commit mentioning push"          PASS "$R" 'git commit -m "fix push guard"'

# Adversarial bypasses (P0-3 + P1-12)
run "embedded quotes ma''in"             ASK  "$R" "git push origin HEAD:ma''in"
run 'embedded dquotes ma""in'            ASK  "$R" 'git push origin HEAD:ma""in'
run "backslash m\\ain"                   ASK  "$R" 'git push origin HEAD:m\ain'
run "line-cont after git"                ASK  "$R" "git \\${NL}push origin main"
run "line-cont after push"               ASK  "$R" "git push \\${NL}  origin HEAD:main"
run "line-cont after remote"             ASK  "$R" "git push origin \\${NL}  HEAD:main"
run "pushd then push"                    ASK  "$O" "pushd $R && git push origin main"
run "--git-dir option"                   ASK  "$O" "git --git-dir=$R/.git push origin main"
run "GIT_DIR env"                        ASK  "$O" "GIT_DIR=$R/.git git push origin main"
run "eval split word"                    ASK  "$R" 'eval "git pu""sh origin main"'
run "var command"                        ASK  "$R" 'g=git; $g push origin main'
run "alias via -c"                       ASK  "$R" 'git -c alias.p=push p origin main'
run "full path git"                      ASK  "$R" '/usr/bin/git push origin main'
run "command git"                        ASK  "$R" 'command git push origin main'
run "env git"                            ASK  "$R" 'env git push origin main'
run "tab separators"                     ASK  "$R" "git	push	origin	main"
run "comment trick"                      ASK  "$R" "git push origin main # feature/x"
run "brace group"                        ASK  "$R" '{ git push origin main; }'
run "backtick subst"                     ASK  "$R" 'echo `git push origin main`'
run "dollar-paren"                       ASK  "$R" 'echo $(git push origin main)'
run "refs/heads/main src only"           ASK  "$R" 'git push origin refs/heads/main'
run "tag-like dst main^{}"               ASK  "$R" 'git push origin HEAD:main^{}'
run "-o consumes then main"              ASK  "$R" 'git push -o ci.skip origin main'
run "--force-with-lease main"            ASK  "$R" 'git push --force-with-lease origin main'
run "push url main"                      ASK  "$R" "git push $TMP/work/gm/origin.git main"
run "cd var unresolved"                  ASK  "$O" "D=$R; cd \"\$D\" && git push origin main"
run "git -C var"                         ASK  "$O" "D=$R; git -C \"\$D\" push origin main"
run "heredoc script"                     ASK  "$R" "bash <<'X'${NL}git push origin main${NL}X"
run "semicolon-less newline"             ASK  "$R" "echo hi${NL}git push origin main"
run "HEAD:main trailing ;"               ASK  "$R" 'git push origin HEAD:main;'
run "2>&1 redirect"                      ASK  "$R" 'git push origin main 2>&1'
run "redirect glued"                     ASK  "$R" 'git push origin main>/dev/null'
run "jj push bookmark main"              ASK  "$R" 'jj git push -b main'
run "jj push --bookmark=main"            ASK  "$R" 'jj git push --bookmark=main'
run "jj push -b feature"                 PASS "$R" 'jj git push -b feature/x'
run "jj push no bookmark"                ASK  "$R" 'jj git push'
run "jj -R path push main"               ASK  "$O" "jj -R $R git push -b main"
run "jj push -r main"                    ASK  "$R" 'jj git push -r main'
run "jj push --revisions @-"             ASK  "$R" 'jj git push --revisions @-'
run "jj push -b glob"                    ASK  "$R" 'jj git push -b "glob:ma*"'
run "jj line-cont"                       ASK  "$R" "jj git push \\${NL} -b main"

# On protected branch (checkout main in fixture)
git -C "$R" checkout -q main
run "push (no args, on main)"            ASK  "$R" 'git push'
run "push origin HEAD (on main)"         ASK  "$R" 'git push origin HEAD'
run "push -u origin @ (on main)"         ASK  "$R" 'git push -u origin @'
run "push origin HEAD:feature (on main)" PASS "$R" 'git push origin HEAD:feature/y'
git -C "$R" checkout -q feature/x

# Safe read-only / non-exec xargs & non-command eval (false-positive regression)
run "safe xargs wc -l"                   PASS "$R" "find . -type f | xargs wc -l; git diff --stat"
run "safe xargs -I{} wc -l"              PASS "$R" 'find . -type f | xargs -I{} wc -l "{}"'
run "safe xargs -I {} grep"              PASS "$R" 'find . -type f | xargs -I {} grep -n "version" {}'
run "safe xargs -0n1 ls -l"              PASS "$R" 'find . -print0 | xargs -0n1 ls -l'
run "safe xargs -0 -P 4 -n 10 rg"        PASS "$R" 'find . -print0 | xargs -0 -P 4 -n 10 rg -n foo'
run "safe xargs default echo"            PASS "$R" 'printf "a\nb\n" | xargs'
run "safe xargs /usr/bin/wc"             PASS "$R" 'find . -type f | xargs /usr/bin/wc -l'
run "safe nix eval subcommand"           PASS "$R" 'nix eval --raw nixpkgs#blender.version'
run "safe grep quoted eval/xargs"        PASS "$R" 'grep -rn "eval" . && echo "eval/xargs test"'
run "safe rg searching push"             PASS "$R" 'rg "push" src'
run "safe rg push piped to head"         PASS "$R" 'rg -n "push" src | head -n 20'
run "safe git log grep push"             PASS "$R" 'git log --grep="push" --oneline'
run "unsafe rg push piped to sh"         ASK  "$R" 'rg "push" src | sh'
run "unsafe rg push with cmd subst"      ASK  "$R" 'rg "$(git push origin main)" src'
run "safe xargs wc then safe push"       PASS "$R" 'find . -type f | xargs wc -l && git push origin feature/x'

# Unsafe eval/xargs bypasses must still ASK
run "safe xargs wc then unsafe push"     ASK  "$R" 'find . -type f | xargs wc -l && git push origin main'
run "xargs -I{} git push"                ASK  "$R" 'echo main | xargs -I{} git push origin HEAD:{}'
run "xargs -- git push"                  ASK  "$R" 'echo main | xargs -- git push origin'
run "xargs sh -c"                        ASK  "$R" "echo main | xargs sh -c 'git push origin \"\$1\"' _"
run "xargs awk system"                   ASK  "$R" 'echo main | xargs awk "{system(\"git push\")}"'
run "xargs dynamic util"                 ASK  "$R" 'U=git; echo main | xargs $U push origin'
run "xargs non-system path ./wc"         ASK  "$R" 'echo main | xargs ./wc'
run "xargs unknown flag"                 ASK  "$R" 'echo main | xargs --unknown-flag wc -l'
run "xargs quoted cmd obfuscation"       ASK  "$R" 'echo main | "xargs" git push origin'
run "env xargs git push"                 ASK  "$R" 'echo main | env -u FOO xargs git push origin'
run "timeout eval"                       ASK  "$R" 'timeout 10 eval "git push origin main"'
run "eval inside dquote subst"           ASK  "$R" 'echo "$(eval "git pu""sh origin main")"'
run "eval after then"                    ASK  "$R" 'if true; then eval "$CMD"; fi'
run "eval in brace group"                ASK  "$R" '{ eval "git push origin main"; }'
run "sh -c containing eval"              ASK  "$R" "sh -c 'x=push; eval \"git \$x origin main\"'"
run "bash -c containing xargs"           ASK  "$R" "bash -c 'echo main | xargs git push origin'"
run "eval backslash obfuscation"         ASK  "$R" 'e\val "git push origin main"'

# Antigravity mode + schema variants (P0-3)
ag "push origin main"                    ASK  "$R" 'git push origin main'
ag "push origin feature/x"               PASS "$R" 'git push origin feature/x'
ag "no push"                             PASS "$R" 'ls -la'
ag "line-cont"                           ASK  "$R" "git push \\${NL} origin HEAD:main"
ag_raw "workspacePaths only"             ASK  "$(jq -cn --arg c 'git push origin main' --arg d "$R" '{workspacePaths:[$d],toolCall:{name:"run_command",args:{CommandLine:$c}}}')"
ag_raw "args.Cwd=gm, top cwd=other"      ASK  "$(jq -cn --arg c 'git push origin main' --arg d "$R" --arg o "$O" '{cwd:$o,toolCall:{name:"run_command",args:{CommandLine:$c,Cwd:$d}}}')"
ag_raw "claude-shaped payload in AG"     ASK  "$(jq -cn --arg c 'git push origin main' --arg d "$R" '{cwd:$d,tool_input:{command:$c}}')"
ag_raw "empty CommandLine run_command"   ASK  "$(jq -cn --arg d "$R" '{cwd:$d,toolCall:{name:"run_command",args:{}}}')"
ag_raw "invalid json"                    ASK  'not json push'
claude_raw "invalid json (claude)"       ASK  'not json push'

# The combined Bash entry point gives cd denial precedence over push prompts.
cd_case() {
  local cmd=$1 expected=$2 payload result direct
  total=$((total + 1))
  payload=$(jq -cn --arg c "$cmd" --arg d "$R" '{cwd:$d,tool_input:{command:$c}}')
  result=$(exec_hook --with-cd-guard <<<"$payload")
  direct=$(if [ "$USE_RUST" = "1" ]; then "$GUARD_BIN" --cd-only <<<"$payload"; else sh "${HOOK%/*}/deny-leading-cd.sh" <<<"$payload"; fi)
  if [[ "$direct" != "$result" || $(jq -rs '.[0].hookSpecificOutput.permissionDecision // "pass"' <<<"$result") != "$expected" ]]; then
    echo "FAIL cd guard: $cmd -> $result / $direct" >&2
    fail=$((fail + 1))
  fi
}
cd_case 'cd /tmp && ls' deny
cd_case 'cd /tmp' pass
cd_case 'cd /tmp ; ls' deny
cd_case 'cd /tmp || ls' deny
cd_case 'cd . && git push origin main' deny
ag_raw "truncated benign command" ASK '{"toolCall":{"args":{"CommandLine":"ls"}}'
ag_raw "empty CommandLine string" ASK '{"toolCall":{"name":"run_command","args":{"CommandLine":""}}}'
ag_raw "empty input" ASK ''
ag_raw "escaped Unicode" PASS '{"toolCall":{"args":{"CommandLine":"echo \ud55c\uae00"}}}'
ag "split push" ASK "$R" 'git pu""sh origin main'
ag "eval" ASK "$R" 'eval "$CMD"'
ag "xargs" ASK "$R" 'echo main | xargs git push origin'
git -C "$R" worktree add -q -b topic "$TMP/한글 경로"
run "external worktree protected" ASK "$TMP/한글 경로" 'git push origin main'
ag "external worktree protected" ASK "$TMP/한글 경로" 'git push origin main'
run "external worktree safe" PASS "$TMP/한글 경로" 'git push origin topic'

if [ "$USE_RUST" = "1" ]; then
  # Fable Track 2 verified bypasses (10/10) + false positives & heredocs (7/7) + alias & dry-run
  run "bypass pu\$()sh"                   ASK  "$R" 'git pu$()sh origin main'
  run "bypass pu\${Z}sh"                  ASK  "$R" 'git pu${Z}sh origin main'
  run "bypass pus''h"                     ASK  "$R" "git pus''h origin main"
  run "bypass IFS push"                   ASK  "$R" 'git${IFS}push${IFS}origin${IFS}main'
  run "bypass brace {main,x}"             ASK  "$R" 'git push origin {main,x}'
  run "bypass var subcmd"                 ASK  "$R" 'X=push; git $X origin main'
  run "bypass -c push.default=matching"   ASK  "$R" 'git -c push.default=matching push'
  run "bypass jj substring:ai"            ASK  "$R" 'jj git push -b substring:ai'
  run "bypass jj regex:^mai"              ASK  "$R" 'jj git push -b regex:^mai'
  run "bypass jj --named main=@"          ASK  "$R" 'jj git push --named main=@'
  run "fp git add && commit push"         PASS "$R" 'git add -A && git commit -m "fix push guard"'
  run "fp grep push; ls"                  PASS "$R" 'grep -rn "push" src; ls'
  run "fp echo git push main"             PASS "$R" 'echo "git push origin main"'
  run "fp git log | grep push && status"  PASS "$R" 'git log --oneline | grep push && git status'
  run "fp git stash push"                 PASS "$R" 'git stash push -m wip'
  run "fp quoted heredoc cat"             PASS "$R" "cat <<'EOF' > /tmp/r.md${NL}# report${NL}git push origin main${NL}eval xargs alias.p${NL}EOF"
  run "fp quoted heredoc python3"         PASS "$R" "python3 - <<'EOF'${NL}c = 'eval \"git push origin main\"'${NL}EOF"
  run "dry-run --dry-run main"            PASS "$R" 'git push --dry-run origin main'
  run "dry-run -n main"                   PASS "$R" 'git push -n origin main'
  git -C "$R" config alias.p push
  run "configured alias.p main"           ASK  "$R" 'git p origin main'
  run "configured alias.p feature"        PASS "$R" 'git p origin feature/x'
fi

if [ "$fail" -ne 0 ]; then
  echo "FAILED: $fail / $total" >&2
  exit 1
fi
echo "OK: $total / $total ask-protected-push.sh cases passed"
