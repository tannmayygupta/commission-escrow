# Commission Escrow

*"The Advance That Never Shows Up" — Road to Devcon II, Build Battle Week 2, PS 1.*

A trustless escrow for artisan commissions. A collector locks payment into the contract the
moment a commission is agreed; the artisan receives it only by confirming delivery themselves;
a disputed commission can only be settled by a neutral arbiter; and if the deadline passes with
delivery never confirmed, anyone can trigger a refund back to the collector.

## Commission lifecycle

```
                 createCommission()
                (msg.value locked)
                        │
                        ▼
                  ┌───────────┐
        ┌────────▶│  Active   │◀────────┐
        │         └─────┬─────┘         │
 raiseDispute()          │         claimTimeoutRefund()
 (collector OR artisan)  │         (anyone, after deadline)
        │        confirmDelivery()      │
        │         (artisan only)        │
        ▼                │              ▼
  ┌───────────┐           │        ┌───────────┐
  │ Disputed  │           │        │ Refunded  │  (terminal)
  └─────┬─────┘           │        └───────────┘
        │                 │              ▲
 resolveDispute()         │              │
 (ARBITER_ROLE only) ─────┼──────────────┘
        │                 │   claimDisputeStalemateRefund()
        │                 │   (anyone, arbiter never acted within
        │                 │    DISPUTE_RESOLUTION_TIMEOUT)
        ▼                 ▼
  ┌───────────┐
  │ Released  │  (terminal)
  └───────────┘
```

- **`createCommission(artisan, deadline)`** — payable. `msg.value` is locked into the contract
  as `amount`; nothing else can set it. Status starts `Active`.
- **`confirmDelivery(id)`** — only the `artisan` address stored on the commission can call this.
  It flips status to `Released` *before* transferring funds (checks-effects-interactions), and
  is also wrapped in `nonReentrant`. This is the **only** path that pays the artisan — the
  collector has no function that can move funds to the artisan.
- **`raiseDispute(id)`** — either the collector or the artisan (nobody else) can flag a
  disagreement while `Active`, moving status to `Disputed` and recording `disputedAt`.
- **`resolveDispute(id, releaseToArtisan)`** — restricted to `ARBITER_ROLE` via OpenZeppelin
  `AccessControl`. Neither the collector nor the artisan holds this role, so a dispute can never
  be settled unilaterally by either side. Pays out to whichever side the arbiter decides.
- **`claimTimeoutRefund(id)`** — callable by anyone, but only pays out to the stored `collector`,
  and only once `block.timestamp > deadline` and the commission is still `Active` (never
  `Disputed` — a raised dispute must go through the arbiter, or the stalemate fallback below,
  not the plain timeout path).
- **`claimDisputeStalemateRefund(id)`** — callable by anyone, but only pays out to the stored
  `collector`, and only once a dispute has been `Disputed` for longer than
  `DISPUTE_RESOLUTION_TIMEOUT` (30 days) with no arbiter action. Closes the liveness gap where an
  unresponsive or absent arbiter could otherwise freeze funds forever.
- Every fund-moving function requires a specific starting status and immediately moves to a
  terminal one (`Released`/`Refunded`), so no commission can ever pay out twice.

## Why this satisfies the read-only-scoped checks

| # | Check | How it's satisfied |
|---|-------|---------------------|
| 1 | Escrow holds funds before work begins | `createCommission` is `payable`; `amount = msg.value` is stored and the ETH sits in the contract from that transaction. |
| 2 | Release requires confirmed delivery | Only `confirmDelivery`, callable only by the stored `artisan`, moves funds to the artisan. The collector has no override. |
| 3 | State updated before external transfer | Every fund-moving function sets `status` (and reads `amount` into a local) *before* the `.call{value:}`, plus `nonReentrant` on all of them. Proven by `test_check3_reentrancyCannotDrainContract`. |
| 4 | Timeout produces an explicit refund path | `claimTimeoutRefund` is reachable by anyone once `deadline` passes on an `Active` commission; `claimDisputeStalemateRefund` additionally covers the case where a dispute was raised but the arbiter never resolved it (see "Adversarial audit findings"). |
| 5 | Disputes aren't resolved by either party alone | `resolveDispute` requires `ARBITER_ROLE` **and** explicitly reverts (`NotIndependentArbiter`) if `msg.sender` equals that commission's own `collector` or `artisan` — enforced by the contract itself, not merely assumed from how roles happen to be assigned at deploy time. See "Adversarial audit findings" below. |
| 6 | Commission amount comes from value actually sent | `createCommission` takes no `amount` parameter — it literally cannot be set to anything other than `msg.value`. |
| 7 | No double release | Each function requires a specific non-terminal `status` and immediately advances it; a second call reverts (`NotActive`/`NotDisputed`). |
| 8 | No credentials in tracked files | Deployer key and RPC URL live only in `.env` (gitignored); `.env.example` ships placeholders only. |

## Adversarial audit findings

Before submission this contract went through an independent adversarial review against each of
the 8 scored checks. It found one real bug, since fixed:

- **`resolveDispute` did not check that the caller was distinct from the commission's own
  collector/artisan** — it only checked `ARBITER_ROLE`. Since the contract's admin can grant
  `ARBITER_ROLE` to any address (and the default deploy script even assigns admin and arbiter
  to the same deployer address unless overridden), an address that was both a commission's
  collector *and* held `ARBITER_ROLE` could create a commission, dispute it, and resolve it in
  its own favor — exactly what check 5 exists to prevent. Fixed by adding an explicit
  `msg.sender == c.collector || msg.sender == c.artisan` revert (`NotIndependentArbiter`) inside
  `resolveDispute` itself, so the distinctness guarantee no longer depends on how roles are
  assigned at deploy time. Regression tests:
  `test_check5_arbiterCannotResolveOwnCommissionAsCollector` and
  `test_check5_arbiterCannotResolveOwnCommissionAsArtisan` in `test/CommissionEscrow.t.sol`.

- **A dispute could be frozen forever if the arbiter never acted.** `raiseDispute` has no
  deadline gate, and once `Disputed`, `claimTimeoutRefund` is no longer reachable (it only fires
  from `Active`). Previously there was no fallback at all, so an unresponsive or absent arbiter
  could permanently freeze a commission's funds with neither party able to recover them — a real
  liveness/griefing gap. Fixed by adding `claimDisputeStalemateRefund`, which anyone can call
  once a dispute has sat unresolved for longer than `DISPUTE_RESOLUTION_TIMEOUT` (30 days),
  refunding the collector. Regression tests:
  `test_check5_disputeStalemateRefundsCollectorIfArbiterNeverActs`,
  `test_check5_disputeStalemateRefundCannotFireBeforeTimeout`,
  `test_check5_disputeStalemateRefundNotReachableFromActive`, and
  `test_check7_cannotClaimDisputeStalemateRefundTwice` — plus the invariant fuzz suite's handler
  now exercises this path as part of its 128,000 randomized calls.

## Beyond-brief feature: fuzz + invariant testing

Beyond the 8 example-based tests (one or more per scored check), `test/CommissionEscrow.invariant.t.sol`
runs a stateful fuzz **handler** that drives thousands of randomized sequences of
create/confirm/dispute+resolve/timeout across many commissions and callers, and checks two
system-wide invariants after every call in every run:

1. **`invariant_balanceCoversOutstandingCommissions`** — the contract's ETH balance never falls
   below the sum of amounts still locked in `Active`/`Disputed` commissions.
2. **`invariant_noCommissionPaidTwice`** — no single commission id is ever successfully paid out
   more than once, across *any* reachable sequence of calls — not just the specific sequences
   the example tests happen to construct.

This was chosen because checks 3 and 7 (state-before-transfer, no double release) are exactly
the properties an example test can miss if the fuzzer finds a call ordering the author didn't
think to write by hand. Actual captured output from `forge test --match-contract Invariant -v`:

```
Ran 1 test for test/CommissionEscrow.invariant.t.sol:CommissionEscrowInvariantTest
[PASS]
CommissionEscrowInvariantTest invariants:
[PASS] invariant_balanceCoversOutstandingCommissions
[PASS] invariant_noCommissionPaidTwice
 CommissionEscrowInvariantTest invariants (runs: 256, calls: 128000, reverts: 56)

╭----------+------------------------+-------+---------+----------╮
| Contract | Selector               | Calls | Reverts | Discards |
+================================================================+
| Handler  | confirmDelivery        | 25808 | 0       | 0        |
|----------+------------------------+-------+---------+----------|
| Handler  | createCommission       | 25568 | 56      | 0        |
|----------+------------------------+-------+---------+----------|
| Handler  | disputeAndResolve      | 25574 | 0       | 0        |
|----------+------------------------+-------+---------+----------|
| Handler  | disputeStalemateRefund | 25573 | 0       | 0        |
|----------+------------------------+-------+---------+----------|
| Handler  | timeoutRefund          | 25477 | 0       | 0        |
╰----------+------------------------+-------+---------+----------╯

Suite result: ok. 1 passed; 0 failed; 0 skipped; finished in 27.18s (27.17s CPU time)
```

256 runs × 500 calls each (128,000 total calls, `createCommission` reverts are expected —
they're the handler's own bounds rejecting a same-address collector/artisan pair), 0 invariant
violations.

## Testing

```shell
forge build
forge test          # 23 example tests (checks 1–7) + the invariant suite (24 total)
forge test -vvv      # verbose, useful for the reentrancy attack test
```

`test/CommissionEscrow.t.sol` — one or more tests named `test_checkN_*` per scored check.
`test/CommissionEscrow.invariant.t.sol` — the beyond-brief fuzz/invariant suite.
`src/mocks/MaliciousArtisan.sol` — a reentrant receiver used to prove check 3.

## Deploying to Base Sepolia

```shell
cp .env.example .env
# fill in PRIVATE_KEY (a dedicated throwaway Base Sepolia key — never a mainnet-funded key),
# BASE_SEPOLIA_RPC_URL, and optionally BASESCAN_API_KEY for verification.

forge script script/DeployCommissionEscrow.s.sol:DeployCommissionEscrow \
  --rpc-url base_sepolia --broadcast --verify
```

By default the deployer address is granted both `DEFAULT_ADMIN_ROLE` and `ARBITER_ROLE`; set
`ADMIN_ADDRESS` / `ARBITER_ADDRESS` in the environment to assign them elsewhere (e.g. a real
neutral arbiter or a multisig).

## Project layout

```
src/CommissionEscrow.sol              # the escrow contract
src/mocks/MaliciousArtisan.sol        # reentrancy-attack test double
script/DeployCommissionEscrow.s.sol   # Base Sepolia deploy script
test/CommissionEscrow.t.sol           # per-check example tests
test/CommissionEscrow.invariant.t.sol # beyond-brief: fuzz/invariant tests
```
