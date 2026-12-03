#!/usr/bin/env bash
# run.sh: runs on a GitHub-hosted macOS runner (Apple hardware, passwordless sudo). Starts the MeshCentral checkout in
# $MC as a throwaway server, installs the 1.2.5 macOS agent as its LaunchDaemon with -fullinstall (as the Linux script
# does), and for the system languages en, de, fr and ru records what the agent reports (meshctrl deviceinfo --raw) and
# the output of the tools the macOS core parses, run through the agent itself so it is the LaunchDaemon's context.
# In English it also runs 3000 Russian lines through Run Commands with the upstream core ($UPSTREAM) and with $MC.
set -uo pipefail
MC="${MC:?branch checkout}"; UP="${UPSTREAM:?upstream checkout}"; OUT="${OUT:?output folder}"
DATA="$RUNNER_TEMP/mc-data"; PORT=24440; mkdir -p "$OUT" "$DATA/agents"
log() { echo "### $(date -u +%FT%TZ) $*" | tee -a "$OUT/log.txt"; }
log "runner $(sw_vers -productVersion) $(uname -m), node $(node --version)"
cd "$RUNNER_TEMP" && npm pack meshcentral@1.2.5 >/dev/null 2>&1 && tar -xzf meshcentral-1.2.5.tgz package/agents || { log "npm pack failed"; exit 1; }
for f in meshagent_osx-universal-64 meshagent_osx-x86-64 meshagent_osx-arm-64; do cp "package/agents/$f" "$DATA/agents/$f"; done
PASS="Mac-$(openssl rand -hex 9)"
cat > "$DATA/config.json" <<JSON
{ "settings": { "cert": "127.0.0.1", "port": $PORT, "aliasPort": $PORT, "redirPort": 0, "mpsPort": 0, "portBind": "127.0.0.1", "WANonly": true, "agentDownloads": { "enabled": false }, "noAgentUpdate": 1 },
  "domains": { "": { "title": "macos-locale", "newAccounts": false, "allowedOrigin": true } } }
JSON
for tree in "$MC" "$UP"; do (cd "$tree" && npm install --no-audit --no-fund > "$OUT/npm-$(basename "$tree").log" 2>&1) || { log "npm install failed in $tree"; tail -20 "$OUT/npm-$(basename "$tree").log"; exit 1; }; done
node "$MC/meshcentral.js" --datapath "$DATA" --createaccount admin --pass "$PASS" --email admin@macos-locale.example > "$OUT/createaccount.log" 2>&1
node "$MC/meshcentral.js" --datapath "$DATA" --adminaccount admin >> "$OUT/createaccount.log" 2>&1
SERVER_PID=""
start_server() { # tree
  if [ -n "$SERVER_PID" ]; then kill "$SERVER_PID"; wait "$SERVER_PID" 2>/dev/null; sleep 2; fi
  local L="$OUT/server-$(basename "$1").log"
  (cd "$1" && exec node meshcentral.js --datapath "$DATA" > "$L" 2>&1) & SERVER_PID=$!
  for i in $(seq 1 180); do grep -q "HTTPS server running" "$L" 2>/dev/null && { log "server from $(basename "$1") up"; return 0; }; sleep 1; done
  log "server from $1 did not start"; tail -30 "$L"; exit 1
}
ctl() { (cd "$MC" && node meshctrl.js "$@" --url "wss://127.0.0.1:$PORT" --loginuser admin --loginpass "$PASS"); }
node_id() { for i in $(seq 1 120); do n=$(ctl listdevices --json 2>/dev/null | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const a=JSON.parse(s).filter(x=>x.conn&1);console.log(a.length?a[0]._id:"")}catch(e){console.log("")}})'); [ -n "$n" ] && { echo "$n"; return; }; sleep 2; done; }
start_server "$MC"
ctl adddevicegroup --name macos-locale > /dev/null
MESHID=$(ctl listdevicegroups --json | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.parse(s)[0]._id.split("/")[2]))')
mkdir -p "$RUNNER_TEMP/agent" && cd "$RUNNER_TEMP/agent"
curl -sk "https://127.0.0.1:$PORT/meshagents?id=10005" -o meshagent && chmod +x meshagent
curl -sk "https://127.0.0.1:$PORT/meshsettings?id=$MESHID" -o meshagent.msh
log "agent $(file -b meshagent | cut -c1-80), msh $(grep -c . meshagent.msh) lines"
sudo ./meshagent -fullinstall --copy-msh=1 > "$OUT/install.log" 2>&1; tail -5 "$OUT/install.log" | tee -a "$OUT/log.txt"
LABEL=$(sudo launchctl list | awk 'tolower($3) ~ /mesh/ {print $3}' | head -1); log "LaunchDaemon label: ${LABEL:-none}"
NODE=$(node_id); log "agent connected as $NODE"
[ -n "$NODE" ] || { log "agent did not connect"; exit 1; }
agent_run() { # file 'commands': runs commands through the agent (Run Commands, as the LaunchDaemon)
  ctl runcommand --id "$NODE" --run "$2" --reply > "$1" 2>&1
}
russian() { # label
  agent_run "$OUT/runcommands-$1.txt" 'f=$(mktemp); for i in $(seq 1 3000); do echo "строка $i тест"; done > $f; cat $f; rm -f $f'
  python3 - "$OUT/runcommands-$1.txt" "$1" <<'PY' | tee -a "$OUT/log.txt"
import re, sys
t = open(sys.argv[1], 'rb').read().decode('utf-8', 'replace')
n = set(int(m.group(1)) for m in re.finditer(r'строка (\d+) тест', t))
print(f'run commands, 3000 Russian lines, {sys.argv[2]}: {len(n)} of 3000 lines intact')
PY
}
snapshot() { # label
  sleep 60
  ctl deviceinfo --id "$NODE" --raw > "$OUT/deviceinfo-$1.json" 2>&1
  agent_run "$OUT/agent-tools-$1.txt" 'echo "== env: LANG=$LANG AppleLanguages=$(defaults read -g AppleLanguages 2>/dev/null | tr -d "\n ")"; echo "== system_profiler SPMemoryDataType"; system_profiler SPMemoryDataType; echo "== diskutil info -all (head)"; diskutil info -all | head -40; echo "== top"; top -l 1 | grep -E "^CPU"'
  sudo -H system_profiler SPMemoryDataType > "$OUT/system_profiler-sudo-$1.txt" 2>&1
  node -e '
    const d = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
    const h = d.hardware || {}; const dw = h.darwin || {}; const id = h.identifiers || {};
    console.log("deviceinfo " + process.argv[2] + ": memory " + JSON.stringify(dw.memory || null).slice(0, 400) + " | storage " + JSON.stringify(id.storage_devices || null).slice(0, 300) + " | cpu " + JSON.stringify(id.cpu_name || null));
  ' "$OUT/deviceinfo-$1.json" "$1" 2>&1 | tee -a "$OUT/log.txt"
  sed -n '1,12p' "$OUT/agent-tools-$1.txt" | tee -a "$OUT/log.txt"
}
set_language() { # language code, locale
  sudo languagesetup -langspec "$1" > /dev/null 2>&1
  sudo defaults write /Library/Preferences/.GlobalPreferences AppleLanguages -array "$1"
  sudo defaults write /Library/Preferences/.GlobalPreferences AppleLocale "$2"
  sudo -H defaults write -g AppleLanguages -array "$1"
  sudo -H defaults write -g AppleLocale "$2"
  sudo killall cfprefsd 2>/dev/null
  [ -n "$LABEL" ] && sudo launchctl kickstart -k "system/$LABEL"
  NODE=$(node_id)
}
log "system language en (runner default)"; snapshot en
russian "branch core"
start_server "$UP"; NODE=$(node_id); russian "upstream core"; start_server "$MC"; NODE=$(node_id)
for l in de:de_DE fr:fr_FR ru:ru_RU; do log "system language ${l%%:*}"; set_language "${l%%:*}" "${l##*:}"; snapshot "${l%%:*}"; done
log done
