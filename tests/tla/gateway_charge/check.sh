#!/bin/sh
# Model-check what fx counts for each AI Gateway request
# (src/gateway/gateway_charge.zig and the stream decoder in
# src/gateway/client.zig) with TLC and require each config's expected verdict.
#
# design-a.cfg is the design and must pass: a reported price is the
# Gateway's confirmed debit, `gatewayCost`, surcharges included
# (SoundPrice, SessionSum); a malformed one never becomes a price
# (MalformedNeverPriced); a valid one, zero too, always does (ConfirmedUsed);
# a request with no confirmed debit and a valid generation id stays pending
# (PendingKeepsId); each request counts once (CountedOnce); a stop after the
# finish keeps the price (StopKeepsConfirmed); and bad metadata never loses
# the reply (ReplyKept).
#
# design-b.cfg is the other design, which adds `cost` and `surchargeCost`
# when `gatewayCost` is absent. A BYOK request's cost is its upstream
# inference, so SoundPrice catches it.
#
# Each current-*.cfg is today's code, which a rule must catch:
#
#   current-no-price      every request is recorded without a price   ConfirmedUsed
#   current-drop-on-stop  a stop after the finish drops the receipt   StopKeepsConfirmed
#
# Each mutant-*.cfg plants one defect, and the rule it names must catch it:
#
#   base-cost        the price is `cost`, without surcharges          SoundPrice
#   add-surcharge    surchargeCost is added to gatewayCost again      SoundPrice
#   byok-upstream    BYOK is priced at its upstream inference         SoundPrice
#   malformed-zero   a malformed gatewayCost reads as zero            MalformedNeverPriced
#   zero-missing     a confirmed zero reads as no price               ConfirmedUsed
#   drop-id          no confirmed debit loses the pending state       PendingKeepsId
#   trust-conflict   a conflicting frame's debit is trusted           SoundPrice
#   sum-finishes     a second finish frame adds its debit again       SessionSum
#   no-dedupe        the same generation again is a new entry         CountedOnce
#   conflict-id      a conflicting request takes an earlier one's id  ConfirmedUsed
#   reject-reply     bad cost metadata fails the stream               ReplyKept
#
# simulate-ideal and simulate-nonideal run random walks with three requests.
#
# tests/tla/drivers/gateway_charge/walk.ts walks the real decoder and
# session record along the model's state graph; run it with --self-check
# after this script.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design-a mutant-base-cost
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"

tlc_verdicts "$@" <<VERDICTS
GatewayCharge design-a -
GatewayCharge design-b SoundPrice
GatewayCharge current-no-price ConfirmedUsed
GatewayCharge current-drop-on-stop StopKeepsConfirmed
GatewayCharge mutant-base-cost SoundPrice
GatewayCharge mutant-add-surcharge SoundPrice
GatewayCharge mutant-byok-upstream SoundPrice
GatewayCharge mutant-malformed-zero MalformedNeverPriced
GatewayCharge mutant-zero-missing ConfirmedUsed
GatewayCharge mutant-drop-id PendingKeepsId
GatewayCharge mutant-trust-conflict SoundPrice
GatewayCharge mutant-sum-finishes SessionSum
GatewayCharge mutant-no-dedupe CountedOnce
GatewayCharge mutant-conflict-id ConfirmedUsed
GatewayCharge mutant-reject-reply ReplyKept
GatewayCharge simulate-ideal simulate $sim
GatewayCharge simulate-nonideal simulate $sim
VERDICTS
