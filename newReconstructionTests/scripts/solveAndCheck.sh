#!/bin/bash

#Solve a benchmark and immediately reconstruct the proof in Isabelle.
#Prints one line "RESULT_JSON: {...}" per solver config to stdout, everything else goes to stderr.
#Before that it prints "SOLVING_START: <config>" and, once solving finished, "SOLVING_JSON: {...}". If the task
#is killed (e.g. by the benchexec memory limit), evaluate.py can tell from these whether solving or checking was running.
#Proofs and logs are written to a temporary directory that is deleted at the end. With -k they are kept in the
#current (slurm job) directory, together with a copy of the problem.

#Binaries (can be overridden from the environment for local testing)
#CVC5_HOME=${CVC5_HOME:-~/Sources/cvc5/build/bin/cvc5}
CVC5_HOME=${CVC5_HOME:-/barrett/scratch/lachnitt/Binaries/cvc5/build/bin/cvc5}
VERIT_HOME=${VERIT_HOME:-/barrett/scratch/lachnitt/Binaries/verit/veriT}
#smt_check runs $ISABELLE_HOME/bin/isabelle, so it has to be exported
export ISABELLE_HOME=${ISABELLE_HOME:-/barrett/scratch/lachnitt/Binaries/dist-Isabelle_07-Oct-2026/Isabelle_07-Oct-2026/}

#The checker: smt_check (Isabelle/Scala, starts a JVM for every check, ~20 s of start-up) or
#IsabelleCheckExternal/fast_check/check.sh (Poly/ML started directly from the heap, ~1 s). Both take the same
#options and print the same result tuples. check.sh also prints the replay time measured inside ML, which is
#stored as replay_time_s. Make the heap and the Poly/ML capture once outside slurm by running one check by hand.
CHECK_SMT_PATH=${CHECK_SMT_PATH:-/barrett/scratch/lachnitt/Binaries/isabelle-integration-evaluation/IsabelleCheckExternal/lib/Tools/smt_check}
#Isabelle keeps heaps, settings and registered components in $USER_HOME/.isabelle (for a distribution in
#$USER_HOME/.isabelle/<ISABELLE_IDENTIFIER>). The heaps have to be built there once beforehand, see check_heap.
export USER_HOME=${USER_HOME:-/barrett/scratch/lachnitt/Binaries/IsabelleSetUp/}
#$ISABELLE_HOME/bin/isabelle build -n -v -o build_debug -b SMTCheckExternal

#Defaults for options
declare -a configs=("cvc5" "verit")
override_configs=false
solve_timeout=300
check_timeout=350
declare_options=""
library="N/A"
memory_limit=""
keep=0
only_solving=0
#After the timeout, timeout sends SIGTERM. Processes still running kill_after seconds later get SIGKILL.
kill_after=10

Help()
{
   # Display Help
   echo "Run a solver on a benchmark and reconstruct the proof with Isabelle smt_check"
   echo "Usage: $0 [options] <base_dir> <benchmark.smt2>"
   echo "base_dir is the benchmark folder, paths in the output are relative to it"
   echo
   echo "options:"
   echo "c     Solver config (cvc5, verit, cpc, cvc5_solving, verit_solving). Can give several arguments with -c (default: cvc5 and verit)"
   echo "t     Set timeout for solving and producing proof (default $solve_timeout)"
   echo "T     Set timeout for reconstruction in Isabelle (default $check_timeout)"
   echo "o     Set declare options for smt_check"
   echo "l     Set library name"
   echo "m     Set memory limit for the solver in MB (default: no limit)"
   echo "k     Keep proofs, logs and a copy of the problem in the current directory (default: delete them)"
   echo "s     Only solve, do not reconstruct the proofs in Isabelle"
   echo "h     Print this Help."
   echo
}

while getopts ":hksc:t:T:o:l:m:" option; do
   case $option in
      h) # display Help
         Help
         exit;;
      c)
      # On first -c, clear default array
      if [ "$override_configs" = false ]; then
        configs=()
        override_configs=true
      fi
      configs+=("$OPTARG")
      ;;
      t) solve_timeout=$OPTARG;;
      T) check_timeout=$OPTARG;;
      o) declare_options=$OPTARG;;
      l) library=$OPTARG;;
      m) memory_limit=$OPTARG;;
      k) keep=1;;
      s) only_solving=1;;
     \?) # Invalid option
         echo "Error: Invalid option" >&2
         exit 1;;
   esac
done
shift $((OPTIND - 1))

if [[ "$#" -ne 2 ]]; then
  Help >&2
  exit 1
fi

if ! [[ -d "$1" ]]; then
  echo "Error: $1 is not a directory" >&2
  exit 1
fi
input_dir=$(realpath "$1")

#Benchmark metadata. A relative benchmark path is interpreted relative to base_dir
input_file=$2
if ! [[ "$input_file" =~ ^/ ]]; then
  input_file="$input_dir/$input_file"
fi
if ! [[ -f "$input_file" ]]; then
  echo "Error: benchmark $input_file not found" >&2
  exit 1
fi
input_file=$(realpath "$input_file")
path="${input_file#$input_dir/}"
raw_name=$(basename -- "$input_file")
raw_name="${raw_name%.*}"

#Children are run in the background and waited for, so that on SIGTERM/SIGINT (e.g. scancel or a
#slurm timeout) the traps run immediately instead of after the child finishes.
#timeout passes the signal on to the solver/Isabelle.
child_pid=""
run_child() {
  "$@" &
  child_pid=$!
  wait "$child_pid"
  local return_value=$?
  child_pid=""
  return $return_value
}
on_signal() {
  [[ -n "$child_pid" ]] && kill -TERM "$child_pid" 2> /dev/null && wait "$child_pid"
  exit "$1"
}
trap 'on_signal 143' TERM
trap 'on_signal 130' INT

#Prints the current time in ns for measuring wall times. Uses the monotonic clock: unlike date +%s%N it does not
#jump when the system time is adjusted (e.g. by NTP), which gives wrong (even negative) times.
#Decided once, mixing both clocks in one measurement would be meaningless.
if perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 1 2> /dev/null; then
  now_ns() { perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%.0f\n", clock_gettime(CLOCK_MONOTONIC) * 1e9'; }
else
  echo "Warning: perl with Time::HiRes not found, measuring wall times with date (not monotonic)" >&2
  now_ns() { date +%s%N; }
fi

#Like run_child, and sets cpu_time to the CPU time (user + sys, in s) used by the child and its children, or to ""
#if it could not be measured. Unlike the wall time, this does not count time spent waiting, e.g. for the file system.
#The first argument is a temporary file for the output of time.
#The 2>/dev/null suppresses bash's message if the child is killed by a signal
cpu_time=""
run_child_cpu() {
  local time_file=$1
  shift
  local TIMEFORMAT='%3U %3S' user sys
  { time { run_child "$@"; } 2> /dev/null; } 2> "$time_file"
  local return_value=$?
  cpu_time=""
  if read -r user sys < "$time_file" && [[ -n "$sys" ]]; then
    #time uses the decimal separator of the locale
    cpu_time=$(awk -v u="${user/,/.}" -v s="${sys/,/.}" 'BEGIN { printf "%.3f", u + s }')
  fi
  rm -f "$time_file"
  return $return_value
}

#With -k, work in the current directory and copy the problem there, so problem and proofs are together.
#Otherwise (or if the current directory is not writable, e.g. in a slurm sandbox) work in a temporary
#directory that is removed on exit.
if [[ $keep -eq 1 ]] && ! [[ -w "$PWD" ]]; then
  echo "Warning: $PWD is not writable, using a temporary directory that is removed at the end" >&2
  keep=0
fi
if [[ $keep -eq 1 ]]; then
  cp "$input_file" . || echo "Warning: cannot copy $input_file to $PWD" >&2
else
  work_dir=$(mktemp -d "${TMPDIR:-/tmp}/solveAndCheck.XXXXXX") || exit 1
  trap 'rm -rf "$work_dir"' EXIT
  cd "$work_dir" || exit 1
fi

declare_options_str=()
if ! [[ -z "$declare_options" ]]; then
  declare_options_str=(-o "$declare_options")
fi

#------------------------------------------------------------------------------------
#-------------------------------------Solving----------------------------------------
#------------------------------------------------------------------------------------

#Run the solver with timeout and memory limit, stdout goes to $proof_file
run_solver() {
  local stderr_file=$1
  shift
  if [[ -n "$memory_limit" ]]; then
    ulimit -v $((memory_limit * 1024)) || exit 125
  fi
  exec timeout -k "$kill_after" "$solve_timeout" "$@" < /dev/null > "$proof_file" 2> "$stderr_file"
}

#True if timeout ran out: 124, or 137 (SIGKILL) if the process did not stop on SIGTERM within kill_after
#Arguments: return value, elapsed time in ns, timeout in seconds
is_timeout() {
  [ "$1" -eq 124 ] || { [ "$1" -eq 137 ] && awk -v t="$2" -v limit="$3" 'BEGIN { exit !(t >= limit * 1e9) }'; }
}

#Sets: proof_file, proof_producing, solving_outcome, solving_status, solving_signal, solving_time, solving_cpu_time,
#nr_of_lines
solve() {
  local config=$1
  local stderr_file="${raw_name}_${config}.stderr"
  proof_file="${raw_name}_${config}.alethe"
  proof_producing=1
  nr_of_lines=""
  solving_signal=""

  local cmd
  case "$config" in
    cvc5)
      cmd=("$CVC5_HOME" --proof-prune-input --proof-mode=full-proof-strict --proof-format-mode=alethe --dump-proofs --produce-proofs --proof-granularity=dsl-rewrite --proof-alethe-define-skolems --proof-elim-subtypes --full-saturate-quant --no-stats --sat-random-seed=1 --lang=smt2 "$input_file");;
    cpc)
      proof_file="${raw_name}_${config}.proof"
      cmd=("$CVC5_HOME" --proof-prune-input --proof-mode=full-proof-strict --proof-format-mode=cpc --dump-proofs --produce-proofs --proof-granularity=dsl-rewrite --proof-elim-subtypes --full-saturate-quant --no-stats --sat-random-seed=1 --lang=smt2 "$input_file");;
    verit)
      cmd=("$VERIT_HOME" --print-cvc5-numbers --proof=- --proof-prune --proof-merge --proof-define-skolems --disable-banner --proof-with-sharing -s "$input_file");;
    cvc5_solving)
      proof_producing=0
      cmd=("$CVC5_HOME" --full-saturate-quant --no-stats --sat-random-seed=1 --lang=smt2 "$input_file");;
    verit_solving)
      proof_producing=0
      cmd=("$VERIT_HOME" --disable-banner -s "$input_file");;
    *)
      echo "Error: invalid solver config $config" >&2
      return 1;;
  esac

  if ! [[ -x "${cmd[0]}" ]]; then
    echo "Error: solver binary ${cmd[0]} for config $config not found" >&2
    return 1
  fi

  local start_time end_time
  start_time=$(now_ns)
  #Check this here, the error would be hidden by the 2>/dev/null below
  if ! { : > "$proof_file" && : > "$stderr_file"; }; then
    echo "Error: cannot create output files in $PWD" >&2
    return 1
  fi

  run_child_cpu "${raw_name}_${config}_solving.time" run_solver "$stderr_file" "${cmd[@]}"
  local return_value=$?
  end_time=$(now_ns)
  solving_time=$((end_time - start_time))
  solving_cpu_time=$cpu_time

  #The solver has to print sat, unsat or unknown in the first line, everything else is an error
  local first_line
  first_line=$(head -n 1 "$proof_file" | tr -d '[:space:]')
  if is_timeout $return_value $solving_time "$solve_timeout"; then
    solving_outcome=-1
    solving_status="timeout"
    #With 137 timeout killed itself together with the solver, so the CPU time of the solver is lost
    if [ $return_value -eq 137 ]; then solving_cpu_time=""; fi
  elif grep -q -i -E "bad_alloc|out of memory|cannot allocate" "$stderr_file"; then
    solving_outcome=-1
    solving_status="memout"
  elif [ $return_value -gt 128 ]; then
    solving_outcome=-1
    solving_status="killed"
    solving_signal=$((return_value - 128))
  elif ! [ $return_value -eq 0 ]; then
    solving_outcome=-1
    solving_status="error"
  elif grep -q "(error " "$proof_file" "$stderr_file"; then
    solving_outcome=-4
    solving_status="error"
  elif [[ $first_line == "unsat" ]]; then
    solving_outcome=0
    solving_status="unsat"
    if [[ $proof_producing -eq 1 ]]; then
      nr_of_lines=$(grep -c -E "^\((assume|step|anchor)" "$proof_file") # ignore define-fun
    fi
  elif [[ $first_line == "sat" ]]; then
    solving_outcome=-2
    solving_status="sat"
  elif [[ $first_line == "unknown" ]]; then
    solving_outcome=-3
    solving_status="unknown"
  else
    solving_outcome=-4
    solving_status="error"
  fi
}

#------------------------------------------------------------------------------------
#-------------------------------------Checking---------------------------------------
#------------------------------------------------------------------------------------

#Read a tuple printed by Isabelle that may be split across lines, e.g.
#   ("RESULT_CODE",
#    0) (line 126 of "...")
#Reads continuation lines from stdin until the closing paren and joins them.
read_tuple() {
  local tuple=$1 cont_line
  while [[ "$tuple" != *")"* ]]; do
    IFS= read -r cont_line || break
    tuple="$tuple $cont_line"
  done
  echo "$tuple"
}

#The smt_check tool builds its session if the heap is missing. This takes longer than the checking timeout,
#so the build gets killed, no heap is written and every job starts again. Instead, fail without running Isabelle.
#This only checks that the heap exists, not that it is up to date (rebuild after changing IsabelleCheckExternal).
heap_session=SMTCheckExternal
check_heap() {
  if [[ -z "$ISABELLE_HOME" ]]; then
    echo "Error: ISABELLE_HOME is not set" >&2
    return 1
  fi
  local heaps heaps_system
  heaps=$("$ISABELLE_HOME/bin/isabelle" getenv -b ISABELLE_HEAPS)
  heaps_system=$("$ISABELLE_HOME/bin/isabelle" getenv -b ISABELLE_HEAPS_SYSTEM)
  if ! compgen -G "$heaps/*/$heap_session" > /dev/null && ! compgen -G "$heaps_system/*/$heap_session" > /dev/null; then
    echo "Error: no $heap_session heap in $heaps or $heaps_system. Build it once outside slurm with" >&2
    echo "  USER_HOME=$USER_HOME $ISABELLE_HOME/bin/isabelle build -b $heap_session" >&2
    return 1
  fi
}

#Run smt_check with timeout, stdout and stderr go to the log file
#Arguments: config, log file
run_checker() {
  exec timeout -k "$kill_after" "$check_timeout" "$CHECK_SMT_PATH" -t "Complex_Main" "${declare_options_str[@]}" -s "$1" -i "$input_file" -p "$PWD/$proof_file" < /dev/null > "$2" 2>&1
}

#Sets: checking_outcome, checking_status, checking_signal, checking_time, checking_cpu_time, replay_time, error_rule,
#error_msg. replay_time (seconds, the replay alone, timed inside ML) is only set by fast_check/check.sh.
check() {
  local config=$1
  local log_file="${raw_name}_${config}_isabelle.log"
  #No spying, it is not used and would slow down the reconstruction
  unset ISABELLE_SMT_CVC_SPY
  checking_outcome=10
  checking_signal=""
  replay_time=""
  error_rule=""
  error_msg=""

  local start_time end_time
  start_time=$(now_ns)
  run_child_cpu "${raw_name}_${config}_checking.time" run_checker "$config" "$log_file"
  local return_value=$?
  end_time=$(now_ns)
  checking_time=$((end_time - start_time))
  checking_cpu_time=$cpu_time

  local line tuple tmp
  while IFS= read -r line; do
    case "$line" in
      '("RESULT_CODE"'*)
        tuple=$(read_tuple "$line")
        checking_outcome=$(echo "$tuple" | grep -oP '"RESULT_CODE",\s*\K-?\d+')
        ;;
      '("RESULT_MSG"'*)
        tuple=$(read_tuple "$line")
        error_msg=$(echo "$tuple" | grep -oP '"RESULT_MSG",\s*"\K.*?(?="\))' | tr -s '[:space:]' ' ' | sed 's/ *$//')
        line="$tuple"
        ;;
      "[cfg isabelle]"*)
        #Summary line of fast_check/check.sh: ... replay_s=<seconds> ...
        replay_time=$(echo "$line" | grep -oP 'replay_s=\K[0-9.]+')
        ;;
    esac
    if [[ -z "$error_rule" && "$line" == *"Error replaying step"* ]]; then
      tmp="${line#*Error replaying step }"
      tmp="${tmp#"${tmp%%[![:space:]]*}"}"
      error_rule="${tmp%%[,)\"[:space:]]*}"
    fi
  done < "$log_file"

  #Without RESULT_CODE, check_smt failed with an exception that smt_check_external.ML does not handle.
  #Keep Isabelle's first error line, the log itself is usually deleted with the job directory.
  if [[ -z "$error_msg" ]] && ! grep -q '^("RESULT_CODE"' "$log_file"; then
    error_msg=$(grep -m 1 '^\*\*\* ' "$log_file" | sed 's/^\*\*\* *//' | cut -c 1-300)
  fi

  #Codes are set in IsabelleCheckExternal/ML/smt_check_external.ML; 8 and 9 only by fast_check/isa-driver.ML
  case "$checking_outcome" in
    0) checking_status="success";;
    1) checking_status="isabelle_error";;
    2) checking_status="unknown_type";;
    3) checking_status="bad_term";;
    4|5) checking_status="parse_error";;
    6) checking_status="replay_error";;
    7) checking_status="replay_timeout";;
    8) checking_status="memout";;
    9) checking_status="crash";;
    *)
      if is_timeout $return_value $checking_time "$check_timeout"; then
        checking_status="timeout"
        #With 137 timeout killed itself together with Isabelle, so the CPU time of Isabelle is lost
        if [ $return_value -eq 137 ]; then checking_cpu_time=""; fi
      elif [ $return_value -gt 128 ]; then
        checking_status="killed"
        checking_signal=$((return_value - 128))
      else
        checking_status="no_result"
      fi;;
  esac
}

#------------------------------------------------------------------------------------
#-------------------------------------Main-------------------------------------------
#------------------------------------------------------------------------------------

failed=0
heap_ok=1
for config in "${configs[@]}"; do
  if [[ $only_solving -eq 0 ]] && [[ "$config" == "cvc5" || "$config" == "verit" ]]; then
    check_heap || { heap_ok=0; failed=1; }
    break
  fi
done

for config in "${configs[@]}"; do
  echo "SOLVING_START: $config"
  if ! solve "$config"; then
    failed=1
    continue
  fi

  #Times are given in seconds, rounded to milliseconds. time_s is the wall time, cpu_time_s the CPU time
  #(user + sys, Isabelle uses several threads so it can be larger than time_s)
  solving_json=$(jq -cn --arg s "$solving_status" --argjson o "$solving_outcome" --argjson t "$solving_time" \
    --arg u "$solving_cpu_time" --arg n "$nr_of_lines" --arg g "$solving_signal" \
    '{status: $s, outcome: $o, time_s: (($t / 1e6 | round) / 1e3)}
     + (if $u == "" then {} else {cpu_time_s: ($u | tonumber)} end)
     + (if $n == "" then {} else {nr_of_lines: ($n | tonumber)} end)
     + (if $g == "" then {} else {signal: ($g | tonumber)} end)')
  echo "SOLVING_JSON: $(jq -cn --arg c "$config" --argjson solving "$solving_json" '{config: $c, solving: $solving}')"

  checking_json='{"status":"skipped"}'
  if [[ $only_solving -eq 1 ]]; then
    :
  elif [[ $solving_outcome -eq 0 ]] && [[ "$config" == "cvc5" || "$config" == "verit" ]] && [[ $heap_ok -eq 0 ]]; then
    checking_json='{"status":"no_heap"}'
  elif [[ $solving_outcome -eq 0 ]] && [[ "$config" == "cvc5" || "$config" == "verit" ]]; then
    check "$config"
    checking_json=$(jq -cn --arg s "$checking_status" --argjson o "$checking_outcome" --argjson t "$checking_time" \
      --arg u "$checking_cpu_time" --arg p "$replay_time" --arg r "$error_rule" --arg m "$error_msg" \
      --arg g "$checking_signal" \
      '{status: $s, outcome: $o, time_s: (($t / 1e6 | round) / 1e3)}
       + (if $u == "" then {} else {cpu_time_s: ($u | tonumber)} end)
       + (if $p == "" then {} else {replay_time_s: ($p | tonumber)} end)
       + (if $g == "" then {} else {signal: ($g | tonumber)} end)
       + (if $r == "" then {} else {error_rule: $r} end)
       + (if $m == "" then {} else {error_msg: $m} end)')
  fi

  result=$(jq -cn --arg b "$raw_name" --arg p "$input_file" --arg rp "$path" --arg l "$library" --arg c "$config" \
    --argjson solving "$solving_json" --argjson checking "$checking_json" \
    '{benchmark_name: $b, benchmark_path: $p, relative_benchmark_path: $rp, library_name: $l, config: $c,
      solving: $solving, checking: $checking}')
  echo "RESULT_JSON: $result"
done

exit $failed
