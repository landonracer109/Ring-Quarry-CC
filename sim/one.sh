#!/bin/bash
# Runs ONE simulator scenario in its own output folder and prints PASS, or
# FAIL with the reasons. The argument is one line: "VAR=x VAR2=y | args".
# (Used by suite.sh to run many scenarios at once.)
#   LUAJIT=/path/to/luajit   if it isn't on your PATH
#   KEEP=1                   keep the output folder of a failed run (sim/out/)
cd "$(dirname "$0")" || exit 1
export MSYS_NO_PATHCONV=1 MSYS2_ENV_CONV_EXCL='*' # (Git Bash: hands values over unchanged)
LUAJIT=${LUAJIT:-luajit}
line="$1"
envs="${line%%|*}"
args="${line#*|}"
mkdir -p out
dir=$(mktemp -d out/run.XXXXXX)
out=$(env $envs SIM_OUT="$dir/" timeout "${SIM_TIMEOUT:-1800}" "$LUAJIT" ccsim.lua $args 2>&1)
[ $? -eq 124 ] && out="$out
    ^ HUNG (over ${SIM_TIMEOUT:-1800} s real time)"
if echo "$out" | grep -q "RESULT: PASS"; then
  echo "PASS"
  rm -rf "$dir"
else
  printf 'FAIL [%s] %s\n%s\n' "$envs" "$args" "$(echo "$out" | grep -E '\^|luajit|left:|not reported:' | grep -v 'not reported: 0' | head -6)"
  if [ -n "$KEEP" ]; then echo "    kept in sim/$dir"; echo "$out" > "$dir/report.txt"; else rm -rf "$dir"; fi
fi
