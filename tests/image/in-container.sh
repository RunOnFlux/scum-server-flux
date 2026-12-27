#!/bin/bash
# shellcheck disable=SC2016  # wait_for conditions are single-quoted and eval-ed later, on purpose
# Runs INSIDE the image (tests/test-image.sh). The repository's tests/ folder is mounted at /t
# and scripts/ at /s.
set -uo pipefail
export LC_ALL=C

pass=0
fail=0
check() { # description, expected, actual
  if [ "$2" = "$3" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s\n  expected: [%s]\n  actual:   [%s]\n' "$1" "$2" "$3"
  fi
}
status() { "$@" >/dev/null 2>&1; echo $?; }
wait_for() {
  local _
  for _ in $(seq 1 $(($2 * 5))); do
    eval "$1" && return 0
    sleep 0.2
  done
  return 1
}

# --- What the scripts need is in the image -----------------------------------------------------
for tool in steamcmd python3 wine wineboot wineserver pgrep pkill tail tar; do
  check "${tool} is installed" "0" "$(status command -v "${tool}")"
done
check "wine is the pinned build" "0" "$(status bash -c 'wine --version | grep -q "wine-10.0"')"
check "and it has fsync" "0" "$(status bash -c 'wine --version | grep -q "Fsync"')"
check "flux-scum is on the PATH" "0" "$(status command -v flux-scum)"
check "flux-scum starts (usage)" "64" "$(status flux-scum)"
for script in flux-entrypoint.sh flux-lib.sh; do
  check "${script} parses" "0" "$(status bash -n "/opt/flux/${script}")"
done
check "the image's scripts are the repository's" "0" "$(status diff -r --exclude=__pycache__ /s /opt/flux)"
check "the unit tests pass with the image's Python" "0" "$(status bash -c 'cd /tmp && rm -rf repo && mkdir repo && cp -r /s repo/scripts && cp -r /t repo/tests && cd repo && ./tests/test-flux.sh')"

# --- The supervisor, around a stand-in Steam and a stand-in server -----------------------------
# steamcmd "installs" the exe (the first call fails with "Missing configuration" like a fresh
# SteamCMD does); wine runs a stand-in that behaves like the server where it matters: it prints the
# "Global Stats" line once its world is loaded, keeps SCUM.db open in WAL mode and commits to it,
# writes a login log, listens on port + 2 (TCP), and ends AT ONCE on SIGINT.
mkdir -p /usr/local/bin /opt/standin
cat >/usr/local/bin/steamcmd <<'STUB'
#!/bin/bash
dir=""
for a in "$@"; do [ "${prev:-}" = "+force_install_dir" ] && dir="$a"; prev="$a"; done
echo "$*" >>/tmp/steamcmd-calls
# The public branch, as app_info_print prints it (/tmp/.public-build holds the buildid; none = no answer).
case " $* " in *" +app_info_print "*)
  [ -f /tmp/.public-build ] && printf '"branches"\n{\n\t"public"\n\t{\n\t\t"buildid"\t\t"%s"\n\t}\n}\n' "$(cat /tmp/.public-build)"
  exit 0 ;;
esac
[ -n "${dir}" ] || exit 0
if [ ! -f /tmp/.first-failed ]; then touch /tmp/.first-failed; echo "ERROR! Failed to install app '3792580' (Missing configuration)"; exit 8; fi
mkdir -p "${dir}/steamapps" "${dir}/SCUM/Binaries/Win64"
: >"${dir}/SCUM/Binaries/Win64/SCUMServer.exe"
acf="${dir}/steamapps/appmanifest_3792580.acf"
# Like the real one on 2026-11-23 after a redeploy (depotcache gone): with a record present and the flag set, it fails with 0x6.
if [ -f "${acf}" ] && [ -f /tmp/.stub-0x6 ]; then echo "Error! App '3792580' state is 0x6 after update job."; exit 8; fi
# Like the real one on 2026-11-11: with a record present it says "up to date" whatever Steam's public build is.
if [ -f "${acf}" ]; then echo "Success! App '3792580' already up to date."; exit 0; fi
printf '"AppState"\n{\n\t"buildid"\t\t"%s"\n}\n' "$(cat /tmp/.public-build 2>/dev/null || echo 100)" >"${acf}"
printf ' Update state (0x61) downloading, progress: 25.00 (3900000000 / 15600000000)\r Update state (0x61) downloading, progress: 50.00 (7800000000 / 15600000000)\r'
sleep "${STANDIN_STEAM_SECONDS:-0}"
touch /tmp/.installed; echo "Success! App '3792580' fully installed."
STUB
cat >/opt/standin/SCUMServer.exe <<'GAME'
#!/usr/bin/env python3
# Named like the server so the supervisor finds it by its exe name.
import os, signal, socket, sqlite3, sys, threading, time
cmd = " ".join(sys.argv[1:])
def arg(name, default=""):
    for a in sys.argv[1:]:
        if a.lower().startswith("-%s=" % name.lower()):
            return a.split("=", 1)[1]
    return default
port, maxp = int(arg("port", "7777")), int(arg("MaxPlayers", "64"))
saved = "/mnt/scum/server/SCUM/Saved"
ini = os.path.join(saved, "Config", "WindowsServer", "ServerSettings.ini")
first = os.path.join(saved, ".standin-ran")
if os.environ.get("STANDIN_FIRST_RESET") and not os.path.exists(first):
    # The real game's first run on an install rewrites the file with its own defaults (measured 2026-11-15).
    t = open(ini, newline="").read().replace("scum.ServerName=" + os.environ.get("SCUM_SERVER_NAME", ""), "scum.ServerName=SCUM Server")
    t = t.replace("scum.ServerPassword=" + os.environ.get("SCUM_PASSWORD", ""), "scum.ServerPassword=")
    open(ini, "w", newline="").write(t)
    open(first, "w").write("1")
name = ""
for line in open(ini, encoding="utf-8-sig"):
    if line.startswith("scum.ServerName="):
        name = line.strip().split("=", 1)[1]
print("LogInit: Command Line:  " + cmd, flush=True)
print("LogConfig: Setting CVar [[scum.ServerName:%s]]" % name, flush=True)
print("LogStreaming: Display: ULevelStreaming::RequestLevel(/Game/x) is flushing async loading", flush=True)
print("env DISPLAY=%s" % os.environ.get("DISPLAY", "unset"), flush=True)
print("name=%s maxp=%d port=%d" % (name, maxp, port), flush=True)
signal.signal(signal.SIGINT, lambda *_: os._exit(0))   # Wine: an immediate ExitProcess, no shutdown code
os.makedirs(os.path.join(saved, "SaveFiles", "Logs"), exist_ok=True)
os.makedirs(os.path.join(saved, "Logs"), exist_ok=True)
open(os.path.join(saved, "Logs", "SCUM.log"), "w").write("LogInit: started\n")
db = os.path.join(saved, "SaveFiles", "SCUM.db")
c = sqlite3.connect(db, check_same_thread=False)
c.execute("PRAGMA journal_mode=WAL")
c.executescript("CREATE TABLE IF NOT EXISTS user(id TEXT,name TEXT,last_login_time TEXT,is_banned INTEGER);"
                "CREATE TABLE IF NOT EXISTS user_profile(id INTEGER);CREATE TABLE IF NOT EXISTS prisoner(id INTEGER);"
                "CREATE TABLE IF NOT EXISTS tick(n INTEGER);"
                "CREATE TABLE IF NOT EXISTS elevated_users(user_id TEXT NOT NULL, PRIMARY KEY(user_id));")
c.commit()
def commits():
    n = 0
    while True:
        n += 1
        c.execute("INSERT INTO tick VALUES (?)", (n,)); c.commit()
        time.sleep(0.2)
threading.Thread(target=commits, daemon=True).start()
log = os.path.join(saved, "SaveFiles", "Logs", "login_%s.log" % time.strftime("%Y%m%d%H%M%S"))
if os.environ.get("STANDIN_LOGIN"):
    # The real game's logs are UTF-16LE with no byte-order mark (measured).
    open(log, "wb").write("\r\n2026.10.28-10.00.00: '1.2.3.4 76561198000000001:Alice(1)' logged in at: X=1 Y=2 Z=3\r\n".encode("utf-16-le"))
time.sleep(float(os.environ.get("STANDIN_BOOT", "1.5")))   # the real one needs ~70 s
srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("0.0.0.0", port + 2)); srv.listen(5)
print("LogNet: GameNetDriver IpNetDriver_1 IpNetDriver listening on port %d" % port, flush=True)
def stats():
    # The real console shows no "Global Stats"; the game's own log file does.
    while True:
        with open(os.path.join(saved, "Logs", "SCUM.log"), "a") as f:
            f.write("LogSCUM: Global Stats: 199.3ms (  5.0FPS)\n")
        time.sleep(1)
threading.Thread(target=stats, daemon=True).start()
while True:
    conn, _ = srv.accept(); conn.close()
GAME
chmod +x /usr/local/bin/steamcmd /opt/standin/SCUMServer.exe
cat >/usr/local/bin/wine <<'STUB'
#!/bin/bash
exec /opt/standin/"$1" "${@:2}"
STUB
chmod +x /usr/local/bin/wine
cat >/usr/local/bin/wineboot <<'STUB'
#!/bin/bash
mkdir -p "${WINEPREFIX}/drive_c"
STUB
chmod +x /usr/local/bin/wineboot
export PATH="/usr/local/bin:${PATH}"

data=/mnt/scum/data
srv=/mnt/scum/server
export FLUX_RESTART_BACKOFF=1 FLUX_UPDATE_CHECK_MINUTES=0 SCUM_SERVER_NAME="Image Test" SCUM_MAX_PLAYERS=4 \
  SCUM_GAME_PORT=31000 SCUM_PASSWORD=hunter2 FLUX_SNAPSHOT_MINUTES=0 STANDIN_LOGIN=1 FLUX_PROGRESS_SECONDS=1 STANDIN_STEAM_SECONDS=3
/opt/flux/flux-entrypoint.sh >/tmp/entry.log 2>&1 &
entry=$!
check "the server comes up (its world is loaded)" "0" "$(status wait_for 'grep -q "\"running\"" ${data}/flux/state.json 2>/dev/null' 40)"
check "a fresh SteamCMD's first failure is retried without validate" "0" "$(grep -c validate /tmp/steamcmd-calls)"
check "and it took two installs" "2" "$(grep -c app_update /tmp/steamcmd-calls)"
check "each attempt is logged when it starts" "2" "$(grep -c 'steam: attempt [12]/5 started' /tmp/entry.log)"
check "the download's progress is in the log" "0" "$(status grep -q 'steam: attempt 2/5: downloading 50.0% (7.3 of 14.5 GB)' /tmp/entry.log)"
check "the Wine prefix is made on the install volume" "0" "$(status test -d "${srv}/flux-wine/drive_c")"
check "no virtual display is started" "1" "$(status pgrep -x Xvfb)"
check "and the server gets none" "1" "$(grep -c 'env DISPLAY=unset' /tmp/entry.log)"
check "the settings file is on the data volume" "0" "$(status test -f "${data}/Config/WindowsServer/ServerSettings.ini")"
check "through the link" "${data}/Config/WindowsServer" "$(readlink "${srv}/SCUM/Saved/Config/WindowsServer")"
check "the name reached the server" "1" "$(grep -c 'name=Image Test maxp=4 port=31000' /tmp/entry.log)"
check "and the status" "Image Test" "$(flux-scum status | python3 -c 'import json,sys;print(json.load(sys.stdin)["serverName"])')"
check "the port is the environment's" "31000" "$(flux-scum status | python3 -c 'import json,sys;print(json.load(sys.stdin)["ports"]["game"])')"
check "players come from the login log" "Alice" "$(flux-scum status | python3 -c 'import json,sys;print(json.load(sys.stdin)["players"][0]["name"])')"
check "the container log has no level streaming or config echoes" "0" "$(grep -c -E '^(LogStreaming|LogConfig)' /tmp/entry.log)"
check "but the game's lines reach it" "1" "$(grep -c 'listening on port 31000' /tmp/entry.log)"
check "the password is not on the command line" "0" "$(grep -c hunter2 /tmp/entry.log)"
check "the password is in the settings file" "1" "$(tr -d '\r' <"${data}/Config/WindowsServer/ServerSettings.ini" | grep -c '^scum.ServerPassword=hunter2$')"
check "the game log is on the install volume" "0" "$(status test -s "${srv}/flux-logs/current.log")"
check "the ready check passes (port + 2 accepts)" "0" "$(status flux-scum ready)"
check "a snapshot of the live save works with the game writing to it" "0" "$(status flux-scum snapshot)"
check "and is a database that opens" "ok" "$(python3 -c 'import sqlite3;print(sqlite3.connect("'"${data}"'/SaveFiles/SCUM.db").execute("pragma quick_check").fetchone()[0])')"

# A restart through the panel: the stop takes a snapshot first, and the new name is in the settings file.
start="$(date +%s.%N)"
flux-scum set-settings '{"values": {"scum.ServerName": "Second Name"}}' >/dev/null
rm -f "${data}/SaveFiles/SCUM.db" "${data}/SaveFiles/snapshot.json"
flux-scum restart >/dev/null
check "a panel restart starts again with the new setting" "0" "$(status wait_for '[ "$(flux-scum status | python3 -c "import json,sys;d=json.load(sys.stdin);print(d[\"state\"],d[\"generation\"],d[\"serverName\"])")" = "running 2 Second Name" ]' 40)"
check "the stop made a snapshot" "0" "$(status test -f "${data}/SaveFiles/SCUM.db")"
check "the restart was not counted as a crash" "0" "$(grep -c 'restarts within' /tmp/entry.log)"
check "an up-to-date install is not retried" "0" "$(grep -c 'steamcmd failed' /tmp/entry.log | awk '{print ($1 > 1) ? 1 : 0}')"

# A restore through the panel's command.
wait_for 'grep -q "\"running\"" ${data}/flux/state.json' 20
check "the panel's backup answers one JSON document, forced but not kept" "True False" "$(flux-scum backup "test" force | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["ok"], d["keep"])')"
check "the supervisor's own start backup is logged" "1" "$(grep -c -E 'backup [0-9]{8}-[0-9]{6}-scum.tar.gz \(start' /tmp/entry.log | awk '{print ($1 > 0) ? 1 : 0}')"
check "status tells the hub what this image can do" "True" "$(flux-scum status | python3 -c 'import json,sys;d=json.load(sys.stdin);print("gamelog" in d["capabilities"] and bool(d["imageVersion"]))')"
check "gamelog and list-add work inside the image" "True True" "$(flux-scum gamelog admin | python3 -c 'import json,sys;print(json.load(sys.stdin)["ok"])') $(flux-scum list-add admins 76561198000000042 | python3 -c 'import json,sys;print(json.load(sys.stdin)["changed"])')"
check "an elevated user is taken while the game runs" "True" "$(flux-scum list-add elevated 76561198000000043 | python3 -c 'import json,sys;print(json.load(sys.stdin)["changed"])')"
backup="$(flux-scum backups | python3 -c 'import json,sys;print(json.load(sys.stdin)["backups"][0]["name"])')"
check "restore restarts the running server" "True" "$(flux-scum restore "${backup}" | python3 -c 'import json,sys;print(json.load(sys.stdin)["restarting"])')"
check "and the third start restored it" "0" "$(status wait_for '[ "$(flux-scum status | python3 -c "import json,sys;print(json.load(sys.stdin)[\"generation\"])")" = 3 ]' 40)"
check "and says so" "True" "$(python3 -c 'import json;print(json.load(open("'"${data}"'/flux/last-restore.json"))["ok"])')"

check "and is in the save after the next start" "1" "$(python3 -c 'import sqlite3;print(sqlite3.connect("'"${srv}"'/SCUM/Saved/SaveFiles/SCUM.db").execute("select count(*) from elevated_users where user_id = ?", ("76561198000000043",)).fetchone()[0])')"

# A crash: restarted in place.
wait_for 'grep -q "\"running\"" ${data}/flux/state.json' 20
pkill -KILL -f '[S]CUMServer\.exe'
check "a crashed server is started again" "0" "$(status wait_for '[ "$(flux-scum status | python3 -c "import json,sys;d=json.load(sys.stdin);print(d[\"state\"],d[\"generation\"])")" = "running 4" ]' 40)"
check "and its save survived the kill (WAL recovered)" "ok" "$(python3 -c 'import sqlite3;print(sqlite3.connect("'"${srv}"'/SCUM/Saved/SaveFiles/SCUM.db").execute("pragma quick_check").fetchone()[0])')"

# A SteamCMD that says "up to date" while the public build is newer (the stale-build bug of 2026-11-11):
# the supervisor sets the record aside and installs again, and the server ends up on the public build.
echo 200 >/tmp/.public-build
flux-scum restart >/dev/null
check "a stale 'up to date' is caught and the build brought to the public one" "0" "$(status wait_for 'grep -q "server build 200" /tmp/entry.log' 40)"
check "the new build is in the record" "200" "$(awk -F'"' '$2 == "buildid" { print $4 }' "${srv}/steamapps/appmanifest_3792580.acf")"
check "the set-aside record is gone" "1" "$(status test -e "${srv}/appmanifest_3792580.acf.flux-bak")"
check "and the server is up again" "0" "$(status wait_for 'grep -q "\"running\"" ${data}/flux/state.json 2>/dev/null' 40)"
flux-scum restart >/dev/null
wait_for 'grep -c "flux-entrypoint starting" /tmp/entry.log | grep -q "^[3-9]"' 20
sleep 3
check "with the public build installed nothing is installed again" "0" "$(grep -c 'updating again as a fresh install' /tmp/entry.log | awk '{print ($1 > 1) ? 1 : 0}')"

# SteamCMD fails with "state is 0x6" (the depot manifests of the installed build are gone, the 2026-11-23
# DEIMOS case): the record is set aside once and the build is installed as a new one.
echo 300 >/tmp/.public-build
touch /tmp/.stub-0x6
: >/tmp/steamcmd-calls
flux-scum restart >/dev/null
check "a 0x6 failure ends in a fresh install of the public build" "0" "$(status wait_for 'grep -q "server build 300" /tmp/entry.log' 60)"
check "the log says why" "1" "$(grep -c "no longer serves the installed build's manifests" /tmp/entry.log | awk '{print ($1 > 0) ? 1 : 0}')"
check "the fresh install happens once" "2" "$(grep -c app_update /tmp/steamcmd-calls)"
check "and the record is the new build's" "300" "$(awk -F'"' '$2 == "buildid" { print $4 }' "${srv}/steamapps/appmanifest_3792580.acf")"
check "no set-aside copy of the record is left" "1" "$(status test -e "${srv}/steamapps/appmanifest_3792580.acf.pre-fresh")"
check "the server is up again" "0" "$(status wait_for 'grep -q "\"running\"" ${data}/flux/state.json 2>/dev/null' 40)"
check "SteamCMD's depotcache lives on the install volume" "${srv}/flux-steam/depotcache" "$(readlink /root/.local/share/Steam/depotcache)"
rm -f /tmp/.public-build /tmp/.stub-0x6

# A stop from Docker.
wait_for 'grep -q "\"running\"" ${data}/flux/state.json' 20
start="$(date +%s)"
kill -TERM "${entry}"
check "a stop ends the supervisor" "0" "$(status wait_for '! kill -0 ${entry} 2>/dev/null' 20)"
check "inside Docker's 10 seconds" "0" "$(status test $(($(date +%s) - start)) -le 6)"
check "and says stopped" "stopped" "$(python3 -c 'import json;print(json.load(open("'"${data}"'/flux/state.json"))["state"])')"
check "nothing of the server is left" "1" "$(status pgrep -f '[S]CUMServer\.exe')"

# A port the server cannot use is not a crash: the state says what to change and nothing restarts.
SCUM_GAME_PORT=80 /opt/flux/flux-entrypoint.sh >/tmp/entry2.log 2>&1 &
entry2=$!
check "a bad port gives the needs-fix state" "0" "$(status wait_for 'grep -q "needs-fix" ${data}/flux/state.json 2>/dev/null' 20)"
check "that names the variable" "1" "$(grep -c 'SCUM_GAME_PORT=80' ${data}/flux/state.json)"
check "and keeps the supervisor alive" "0" "$(status kill -0 ${entry2})"
kill -TERM "${entry2}"
check "a stop ends it" "0" "$(status wait_for '! kill -0 ${entry2} 2>/dev/null' 10)"

# The game's first run on a fresh install throws the settings away: they are put back, once, and the
# server starts again with them (generation 2).
rm -rf "${srv}/SCUM/Saved" "${srv}/flux-ini-pin.json" "${srv}/flux-ini-recovered" "${data}/Config" "${data}/flux" /tmp/.standin-first
STANDIN_FIRST_RESET=1 /opt/flux/flux-entrypoint.sh >/tmp/entry3.log 2>&1 &
entry3=$!
check "a reset first run is noticed and the server restarted" "0" "$(status wait_for 'grep -q "put them back" /tmp/entry3.log' 40)"
check "the second generation runs with the name and the password" "0" "$(status wait_for 'grep -q "name=Image Test maxp=4 port=31000" /tmp/entry3.log && [ "$(grep -c "flux-entrypoint starting" /tmp/entry3.log)" -ge 1 ] && grep -q "generation 2" /tmp/entry3.log' 40)"
check "the first generation did start with the reset name" "1" "$(grep -c 'name=SCUM Server maxp=4' /tmp/entry3.log)"
check "the settings file has them" "Image Test hunter2" "$(tr -d '\r' <"${data}/Config/WindowsServer/ServerSettings.ini" | sed -n 's/^scum.ServerName=//p;s/^scum.ServerPassword=//p' | tr '\n' ' ' | sed 's/ $//')"
check "the log names the keys but not the password" "0" "$(grep -c hunter2 /tmp/entry3.log)"
kill -TERM "${entry3}"
wait_for '! kill -0 ${entry3} 2>/dev/null' 20

# --- flux.log is local; the banner ----------------------------------------------------------------
check "flux.log is on the install volume" "0" "$(status test -s "${srv}/flux-logs/flux.log")"
check "and not on the synced data volume" "1" "$(status test -e "${data}/flux/flux.log")"
check "the banner is in the container output" "0" "$(status grep -q 'SCUM server image by FluxCloud - https://runonflux.com' /tmp/entry.log)"
check "and in flux.log" "0" "$(status grep -q 'Host this and 30+ other games in one click: https://runonflux.com/games' "${srv}/flux-logs/flux.log")"
check "at the container start and again for each generation" "1" "$([ "$(grep -c 'server image by FluxCloud' /tmp/entry.log)" -ge 2 ] && echo 1 || echo 0)"

printf '\n%d passed, %d failed\n' "${pass}" "${fail}"
[ "${fail}" = "0" ] || { echo '--- entrypoint log'; cat /tmp/entry.log; exit 1; }
