#!/usr/bin/env bash
# Stormbreaker: switch the VM to Gav's own VisionClaude (github.com/stormbreaker6/visionclaude)
# and apply the VM-side security settings. Safe to run more than once.
# Run as your normal user:  bash vm-update.sh
set -euo pipefail
REPO="https://github.com/stormbreaker6/visionclaude.git"
SRC="$HOME/visionclaude"
CHAN="$SRC/ClaudeVision/channel"
WORK="$HOME/stormbreaker-claude"
say() { printf '\n==> %s\n' "$*"; }

say "1/5  Point the VisionClaude folder at your own GitHub copy and download it"
cd "$SRC"
git checkout -- . || true                    # throw away the old local edits (the fork has them built in)
git remote set-url origin "$REPO"
git fetch --depth 1 origin main
git reset --hard origin/main
if grep -q "STORMBREAKER-HARDENED" "$CHAN/server.ts"; then
  echo "   OK: the hardened server is in place"
else
  echo "   STOP: server.ts in your GitHub copy is not the hardened one. Upload the kit first."; exit 1
fi

say "2/5  Install the server's libraries with Bun"
BUN="$(command -v bun || echo "$HOME/.bun/bin/bun")"
cd "$CHAN" && "$BUN" install

say "3/5  Firewall: port 18790 only reachable over Tailscale (SSH stays open on your LAN)"
sudo apt-get install -y ufw >/dev/null
sudo ufw allow OpenSSH >/dev/null
sudo ufw allow 41641/udp >/dev/null
sudo ufw allow in on tailscale0 to any port 18790 proto tcp >/dev/null
sudo ufw deny 18790/tcp >/dev/null
sudo ufw --force enable
sudo ufw status | sed -n '1,20p'

say "4/5  Claude permissions: no shell, no file edits, never auto-approve"
python3 - "$WORK/.claude/settings.local.json" <<'PY'
import json, os, sys
p = sys.argv[1]
d = json.load(open(p)) if os.path.exists(p) else {}
deny = d.setdefault("permissions", {}).setdefault("deny", [])
for rule in ["Bash", "Write", "Edit", "NotebookEdit"]:
    if rule not in deny: deny.append(rule)
os.makedirs(os.path.dirname(p), exist_ok=True)
json.dump(d, open(p, "w"), indent=2)
print("   blocked for Claude:", ", ".join(deny))
PY
sed -i 's/ --dangerously-load-development-channels/ --permission-mode dontAsk --dangerously-load-development-channels/; s/--permission-mode dontAsk --permission-mode dontAsk/--permission-mode dontAsk/' "$HOME/.local/bin/vision-start"
grep -q -- "--permission-mode dontAsk" "$HOME/.local/bin/vision-start" && echo "   vision-start now uses --permission-mode dontAsk"

say "5/5  Restart"
"$HOME/.local/bin/vision-stop" || true
sleep 2
"$HOME/.local/bin/vision-start"
cat <<'MSG'

Done. Now run:  vision-attach
Answer the development-channel prompt (option 1) if it appears, check the bottom line no longer
says "auto mode on", then leave with Ctrl-b then d.
Your token and the iPhone app settings stay the same.
MSG
