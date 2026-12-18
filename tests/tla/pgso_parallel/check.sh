#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
. ../lib/tlc.sh
sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
PgsoParallel current-early-start NativeEarlyStart
PgsoParallel current-safe -
PgsoParallel design-a -
PgsoParallel design-a-one-host -
PgsoParallel witness-a-groups NoGroupPartOverlap
PgsoParallel design-b -
PgsoParallel design-b-one-host -
PgsoParallel design-a-ideal -
PgsoParallel design-b-ideal -
PgsoParallel witness-a-seed NoNativeSeedOverlap
PgsoParallel witness-b-seed NoNativeSeedOverlap
PgsoParallel witness-b-training NoNativeTrainingOverlap
PgsoParallel witness-b-groups GroupsSerial
PgsoParallel mutant-dropped-native NativeBeforeAggregate
PgsoParallel mutant-missing-part PartsBeforeAggregate
PgsoParallel mutant-mixed-candidate SameCandidate
PgsoParallel mutant-duplicate-proof NoDuplicateProof
PgsoParallel mutant-noisy-measure QuietMeasures
PgsoParallel mutant-shared-host OneGroupPerHost
PgsoParallel mutant-wrong-host ConfiguredHosts
PgsoParallel mutant-no-stop StopHolds
PgsoParallel mutant-retry-cancelled RetryValid
PgsoParallel mutant-unbounded Bounded
PgsoParallel reach-aggregated NotAggregated
PgsoParallel reach-cancelled NotCancelled
PgsoParallel reach-candidate-rebuild NotCandRebuilt
PgsoParallel reach-group-failed NoFailedGroup
PgsoParallel reach-noisy-group NoNoisyGroup
PgsoParallel reach-parts-overlap NotBothPartsRunning
PgsoParallel simulate-ideal simulate $sim
PgsoParallel simulate-nonideal simulate $sim
EOF
