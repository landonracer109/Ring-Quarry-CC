#!/bin/bash
# The ring quarry's test set, run on all cores at once.
#   bash suite.sh            everything
#   bash suite.sh quick      no restart / crash sweeps
#   bash suite.sh sweeps     only the restart / crash sweeps
#   bash suite.sh load       one full-size 16-lane run, with its load numbers
#   bash suite.sh list       only show the scenarios
# Set from outside:
#   JOBS=8                   how many at once (normally: all cores)
#   LUAJIT=/c/luajit/luajit.exe   where LuaJIT is (normally: on the PATH)
#   KEEP=1                   keep the logs of failed runs in sim/out/
# Works in Git Bash on Windows. Prints failures only, then "N of M failed".
cd "$(dirname "$0")" || exit 1
JOBS=${JOBS:-$(nproc 2>/dev/null || echo "${NUMBER_OF_PROCESSORS:-4}")}
export LUAJIT=${LUAJIT:-luajit}
mode=${1:-full}
"$LUAJIT" -v >/dev/null 2>&1 || { echo "Can't run LuaJIT ('$LUAJIT'). Set it: LUAJIT=/path/to/luajit bash suite.sh"; exit 2; }

if [ "$mode" = load ]; then
  mkdir -p out/load
  SIM_OUT=out/load/ SIM_STATS=1 SIM_WALL=3000 SIM_MONITOR=8x6 exec "$LUAJIT" ccsim.lua 16 128 ${2:-1}
fi

basic() {
  echo "SIM_X= | 4 20 1"
  echo "SIM_X= | 4 24 2"
  echo "SIM_X= | 4 24 3"
  echo "SIM_X= | 4 60 1"
  for seed in 2 3 4 5 6 7 8 9; do echo "SIM_SEED=$seed | 4 24 2"; done
  echo "SIM_DIGSLOT1=1 | 4 24 2"
  # uneven bedrock, special blocks and caves: many more than usual
  for seed in 1 2 3 4 5 6; do echo "SIM_SPECIAL=0.03 SIM_SEED=$seed | 4 24 2"; done
  echo "SIM_SPECIAL=0.08 | 4 24 1"
  echo "SIM_COBBLE=1 SIM_SEED=3 | 4 24 2"
  # never-dig, unbreakable and too-hard blocks right where the lanes go in, travel and end
  echo "SIM_PLACE=1,-1,0=minecraft:chest;2,-3,1=othermod:titanite_ore;0,-4,3=minecraft:spawner;4,0,1=somemod:odd_box | 4 24 1"
  echo "SIM_PLACE=4,-2,3=minecraft:chest;4,-3,2=minecraft:chest;4,0,0=minecraft:spawner;5,0,0=computercraft:monitor_advanced;4,-1,0=allthemodium:allthemodium_ore | 4 24 1"
  # valuable cargo, no trash can, other fuel, a fuel chest that runs empty
  echo "SIM_ORES=0.3 | 4 24 2"
  echo "SIM_NOTRASH=1 | 4 24 1"
  echo "SIM_FUEL=coal | 4 24 2"
  echo "SIM_FUELCHEST=8@2500 SIM_SEE=fuel_chest_is_empty | 4 24 2"
  echo "SIM_NOOUTPUT=0-900 SIM_SEE=no_chest_above | 4 24 1"
  # chunks: too few allowed, one not loaded for a while (before / while they're in it)
  echo "SIM_MAXCHUNKS=8 SIM_EXPECT=refused SIM_SEE=need_9_chunks | 4 24 1"
  echo "SIM_MAXCHUNKS=9 SIM_EXPECT=refused | 4 24 2"
  echo "SIM_UNLOADED=1,1@0-900 SIM_SEE=(1,1)_isn't_loaded | 4 24 1"
  echo "SIM_UNLOADED=1,0@200-1500 | 4 24 1"
  echo "SIM_UNLOADED=0,1@600-1200 | 4 24 2"
  echo "SIM_UNLOADED=1,1@0-4000 SIM_STOP=900 | 4 24 1"
  echo "SIM_CLAIMED=300-900 SIM_SEE=not_allowed_to_dig | 4 24 1"
  # already mined chunks, stop, recall, a second run, settings, logs, update
  echo "SIM_PREMINED=0,1;1,1 | 4 24 1"
  for t in 150 400 700; do echo "SIM_STOP=$t SIM_AGAIN=2500 | 4 24 1"; done
  for t in 150 400 700; do echo "SIM_RECALL=$t SIM_AGAIN=2500 | 4 24 1"; done
  echo "SIM_TOUCH=30:SET,32:+1#3,34:SAVE,300:LOG | 4 24 1"
  echo "SIM_DEPLOY=1 | 4 24 1"
  echo "SIM_DEPLOY=1 SIM_UPDATE=100 | 4 24 1"
  # things in the way, attacking off and on; GPS gone; clock frozen; lost messages
  echo "SIM_MOB=lane1@300@200,lane2@500@100 | 4 24 1"
  echo "SIM_ATTACK=1 SIM_MOB=lane1@300,lane2@500 | 4 24 1"
  echo "SIM_NOGPS=0-300 SIM_START=900 | 4 24 1"
  echo "SIM_NOGPS=450-1000 SIM_EVENTS=all@500 | 4 24 1"
  echo "SIM_FROZENCLOCK=1 | 4 24 1"
  echo "SIM_FROZENCLOCK=1 SIM_EVENTS=all@500 | 4 24 1"
  for seed in 1 2 3; do echo "SIM_LOSE=0.1 SIM_START=1000 SIM_SEED=$seed | 4 24 1"; done
  # the real size
  echo "SIM_MONITOR=8x6 | 16 128 1"
  echo "SIM_MONITOR=8x6 SIM_EVENTS=all@4000,all@9000 | 16 128 1"
  echo "SIM_MONITOR=8x6 SIM_EVENTS=crash@5000 SIM_CRASHMODE=chunks | 16 128 1"
}

sweeps() {
  echo "SIM_EVENTS=all@30 SIM_START=200 | 4 24 1"
  for t in $(seq 61 61 3000); do echo "SIM_EVENTS=all@$t | 4 24 1"; done
  for t in $(seq 65 53 1900); do echo "SIM_EVENTS=lane$((t % 4))@$t | 4 24 1"; done
  for t in $(seq 65 71 1900); do echo "SIM_EVENTS=service@$t,control@$((t + 33)) | 4 24 1"; done
  for t in $(seq 60 37 2000); do echo "SIM_EVENTS=crash@$t | 4 24 1"; done
  for t in $(seq 83 47 2000); do echo "SIM_EVENTS=crash@$t SIM_CRASHMODE=chunks | 4 24 1"; done
  for t in $(seq 330 113 2000); do echo "SIM_EVENTS=crash@$t SIM_AUTOSAVE=300 | 4 24 1"; done
  for t in $(seq 200 311 5000); do echo "SIM_EVENTS=crash@$t,crash@$((t + 200)) SIM_SEED=4 SIM_SPECIAL=0.01 | 4 24 2"; done
  # odd times that aren't in any pattern
  for t in 61.35 97.8 203.15 377.65 512.9 641.05 888.45 1003.7 1217.25 1499.95; do
    echo "SIM_EVENTS=crash@$t SIM_DIGSLOT1=1 SIM_SEED=7 | 4 24 1"
    echo "SIM_EVENTS=all@$t SIM_SEED=8 | 4 24 1"
  done
  # (restarts where the miner must trust that it never turned while mining)
  echo "SIM_EVENTS=lane3@1027 SIM_SEED=5 | 4 24 1"
  # crashes with full inventories, and near home with caves under the base
  for x in 550:44:2 2420:42:2 2760:44:2 500:87:1 1040:83:1; do
    IFS=: read -r t seed rings <<< "$x"
    echo "SIM_EVENTS=crash@$t,crash@$((t + 200)) SIM_ORES=0.4 SIM_SPECIAL=0.03 SIM_SEED=$seed | 4 24 $rings"
  done
  for t in $(seq 117 183 2900); do echo "SIM_EVENTS=crash@$t SIM_ORES=0.4 SIM_SPECIAL=0.02 SIM_SEED=$((t % 23 + 100)) | 4 24 1"; done
  for t in 300 600; do echo "SIM_STOP=$t SIM_EVENTS=crash@$((t + 60)) SIM_AGAIN=3000 | 4 24 1"; done
}

case $mode in
  quick) list=$(basic) ;;
  sweeps) list=$(sweeps) ;;
  *) list=$(basic; sweeps) ;;
esac
[ "$mode" = list ] && { echo "$list"; exit 0; }
total=$(echo "$list" | wc -l)
start=$(date +%s)
echo "$total scenarios, $JOBS at once..."
# (the long ones first, so nothing big is left for the end)
results=$({ echo "$list" | grep '| 16 '; echo "$list" | grep -v '| 16 '; } | xargs -P "$JOBS" -d '\n' -n 1 bash one.sh)
fails=$(echo "$results" | grep -c '^FAIL')
passes=$(echo "$results" | grep -c '^PASS$')
echo "$results" | grep -v '^PASS$'
echo "$fails of $total failed, $passes passed  ($(( $(date +%s) - start )) s, $JOBS at once)"
[ "$fails" -eq 0 ] && [ "$passes" -eq "$total" ]
