#!/bin/sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
. ../lib/tlc.sh
sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOS
ReleaseHandoff design -
ReleaseHandoff design-ideal -
ReleaseHandoff mutant-missing EachTargetAccepted
ReleaseHandoff mutant-unsigned OnlyTrusted
ReleaseHandoff mutant-release DryRunOnly
ReleaseHandoff mutant-shared-retry AcceptedStays
ReleaseHandoff mutant-early AllBuildsFirst
ReleaseHandoff mutant-rerun SameBundle
ReleaseHandoff mutant-coordinator-delete DiscardOnlyOnPass
ReleaseHandoff mutant-discard-failed RetainOnFailure
ReleaseHandoff mutant-shared-signers SignerIsolation
ReleaseHandoff mutant-ignore-native NativeSuccess
ReleaseHandoff reach-checked NotChecked
ReleaseHandoff reach-failed NotFailed
ReleaseHandoff reach-isolated-refusal NoIsolatedRefusal
ReleaseHandoff reach-retry-accepted NoRetriedAccept
ReleaseHandoff reach-retained NotRetained
ReleaseHandoff reach-native-failed NoNativeFailure
ReleaseHandoff simulate-ideal simulate $sim
ReleaseHandoff simulate-nonideal simulate $sim
ReleaseHandoff release-design -
ReleaseHandoff release-design-ideal -
ReleaseHandoff release-mutant-sign-early EachTargetAccepted
ReleaseHandoff release-mutant-skip-gates ProtectedGates
ReleaseHandoff release-mutant-ignore-native NativeSuccess
ReleaseHandoff release-mutant-shared-signers SignerIsolation
ReleaseHandoff release-mutant-unbound-mode ModeBound
ReleaseHandoff release-mutant-cleanup-early CleanupOrder
ReleaseHandoff release-mutant-discard-failed RetainOnFailure
ReleaseHandoff release-reach-published NotPublished
ReleaseHandoff release-reach-cleaned NotCleaned
ReleaseHandoff release-reach-native-failed NoNativeFailure
ReleaseHandoff release-simulate-ideal simulate $sim
ReleaseHandoff release-simulate-nonideal simulate $sim
EOS
