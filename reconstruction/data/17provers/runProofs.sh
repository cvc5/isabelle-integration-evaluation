#!/bin/bash

SCRIPT_DIR="/barrett/scratch/lachnitt/Binaries/isabelle-integration-evaluation/reconstruction/scripts/"
BENCH_PATH="/barrett/scratch/lachnitt/Binaries/isabelle-integration-evaluation/certificates/data/17provers/"
REC_PATH="/barrett/scratch/lachnitt/Binaries/isabelle-integration-evaluation/reconstruction/data/17provers/"
cd $REC_PATH

declare -a logics=("SMT2_0016" "SMT2_0032" "SMT2_0064" "SMT2_0128" "SMT2_0256" "SMT2_0512" "SMT2_1024")

declare -a configs=("verit" "cvc5")

#------------------------------------------------------------------------------------
#-------------------------------------Read Input-------------------------------------
#------------------------------------------------------------------------------------

#Default values for options
timeout=350
partition=amd

# Flag to detect if -l or -c was used
override_logics=false
override_logics=false
override_configs=false
name=""
declare_options=""

Help()
{
   # Display Help
   echo "Runs Isabelle on all proofs  unless option -l  is used"
   echo
   echo "options:"
   echo "l     Run on specific logic (e.g., QF_LRA). Can give several arguments with -l"
   echo "c     Set the config (verit or cvc5)"
   echo "t     Set timeout for slurm (each separate call to slurm has to use this timeout not this script itself)"
   echo "p     Override partition for calls to slurm"
   echo "o     Override the Isabelle options. Should be given as a string without spaces, e.g., \"smt_spy_cvc,rare_rec_mode=5\""
   echo "n     name, prepend to usual name"
   echo "h     Print this Help."
   echo
}

while getopts ":hp:t:l:c:o:n:" option; do
   case $option in
      h) # display Help
         Help
         exit;;
      l)
      if [ -z "$OPTARG" ]; then
        echo "Error: -l requires a non-empty argument"
        exit 1
      fi
      # On first -l, clear default array
      if [ "$override_logics" = false ]; then
        logics=()
        override_logics=true
      fi
      logics+=("$OPTARG")
      ;;
      c)
      # On first -c, clear default array
      if [ "$override_configs" = false ]; then
        configs=()
        override_configs=true
      fi
      if [ -z "$OPTARG" ]; then
        echo "Error: -c requires a non-empty argument"
        exit 1
      fi
      configs+=("$OPTARG")
      ;;
      p)
      if [ -z "$OPTARG" ]; then
        echo "Error: -p requires a non-empty argument"
        exit 1
      fi
      partition=$OPTARG;;
      t)
      if [ -z "$OPTARG" ]; then
        echo "Error: -t requires a non-empty argument"
        exit 1
      fi
      timeout=$OPTARG;;
      o) declare_options="$OPTARG";;
      n) name="$OPTARG";;
     \?) # Invalid option
         echo "Error: Invalid option"
         exit;;
   esac
done

declare_options_str=""
if ! [[ -z "$declare_options" ]]; then
  declare_options_str="-o ""$declare_options"
fi
echo "ee $declare_options_str"

for l in "${logics[@]}"
do
   echo "$l"
   CURRENT_DIR="${REC_PATH}$l/"
   cd $CURRENT_DIR
   CURRENT_BENCH_DIR="${BENCH_PATH}$l/"
   CURRENT_BENCH_PROBLEM_DIR="${BENCH_PATH}$l/$l/"
   for c in "${configs[@]}"
   do
     CURRENT_BENCH_CSV_FILE="${BENCH_PATH}$l/proofs/${c}_alethe.csv"
     CURRENT_BENCH_PROOF_DIR="${BENCH_PATH}$l/proofs/${c}_alethe/"
     RUN_OUTPUT_DIR=$name${c}_alethe_tmp
     mkdir -p $RUN_OUTPUT_DIR

     output=$(${SCRIPT_DIR}/checkSlurmWrapper.sh -p $partition -t $timeout $declare_options_str $CURRENT_BENCH_CSV_FILE $CURRENT_BENCH_PROOF_DIR $CURRENT_BENCH_PROBLEM_DIR $RUN_OUTPUT_DIR $l $c)
     echo $output
   done
done


