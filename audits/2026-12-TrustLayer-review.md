# TrustLayer: security review

- Repository: https://github.com/Hamad-pk/TrustLayer
- Commit: `e018fbbfac8f39bbff83d6554e4b37469ff6875c` (main, 2026-11-29)
- Scope: `src/TrustLayer.sol`. The frontend was reviewed where it carries a security duty: terms
  verification, withdraw recipient, evidence checking, and action gating.
- Reviewer: Hosam Mansour (Wojack)
- Date: 2026-12-03 (revised 2026-12-04: I-04 precondition, harness scope and forced ETH after the author's review;
  then a reviewer self-check that corrected the method statement, I-03, I-04 and the reproduction caveats)
- Type: informal review. This is not a formal audit and gives no guarantee.

## Summary

I found **no vulnerability in the contract**. The in-depth pass added an executable model of
the specification and ran the contract against it. The contract matched it on 400,000 random calls with
no divergence. Each call came from a random caller (the right role, a wrong role, or an outsider), with
invalid inputs and time jumps that land on the exact deadline boundaries.

Four informational notes, none involving loss of credited funds:

| ID | Title | Kind |
|---|---|---|
| I-01 | The withdraw recipient keeps the old wallet after a wallet switch | Frontend |
| I-02 | The silence table says `submit` is available "any time" in `RevisionRequested` | Docs |
| I-03 | The client chooses when the freelancer's submission clock starts; proposals never expire | Design, with a test |
| I-04 | The "one milestone per ruling" collusion bound assumes the client calls `endAfterCurrent` before further unwanted milestones settle | Docs / trust model |

## Method

1. Read the specification first: `SECURITY.md`, every file in `docs/`, and decisions D-01..D-25.
2. Wrote a threat model and a coverage matrix in which every entry point and actor is checked or tied to a
   documented decision.
3. Ran a gate-based coverage checklist: closure checks, state edges, actor classes, value flow, failure
   enumeration, and guard consistency.
4. **Spec-model differential fuzzing** (new: `test/audit/ModelHandler.sol`, `test/audit/ModelDiff.invariant.t.sol`,
   `test/audit/ModelBoundaries.t.sol`):
   - I wrote the reference model from the transition table (T-01..T-17) and D-06/D-25. It is not a
     clean-room model: I had already read `src/TrustLayer.sol` during the first pass of this review. So a
     shared misreading of the spec in both the code and my model would not be caught. The model's value is
     that it states each rule in a second, independent form and checks every transition against it under
     random callers and boundary timing. Spec constants are re-declared in the harness, not read from the
     contract. The terms hash is recomputed in the harness, not taken from `computeTermsHash()`.
   - For every action, the model predicts whether the call must succeed. After every call, whether it
     succeeded or reverted, the harness compares every field of the `Agreement` struct returned by
     `getAgreement` against the model, in every status. It also compares `milestoneStatus` and
     `milestoneAmount` for every milestone, and checks that a `withdraw` paid the recipient the exact credit.
   - Callers are random across all four roles, other participants, and an outsider.
   - Eight addresses are shared across agreements, so one address is a client in one agreement and an
     arbiter in another.
   - Inputs are deliberately invalid: wrong terms hashes, zero hashes, wrong `msg.value`, invalid creation
     arguments, and allocations above the milestone amount.
   - Creation boundaries: 0 and 21 milestones (invalid), 20 milestones (maximum valid), a total of
     `2^128` (one above the limit, must revert) and a total of exactly `2^128 - 1` (valid).
     `test/audit/ModelBoundaries.t.sol` drives the two valid boundaries deterministically through funding,
     every settlement and withdrawal, checked against the model at every step.
   - Time jumps land at deadline-1, deadline and deadline+1 for every phase and for both arbiter windows.
   - A second invariant asserts `address(this).balance == model liabilities` exactly. This harness never sends
     forced ETH, so the equality is exact by construction. Forced ETH is covered separately by the existing
     suite: `test_forcedEth_isStrandedAndHarmless` in `test/Adversarial.t.sol`, and the original handler's
     `forceEth` action, checked by `invariant_ACC4_exactBalanceIdentity` (balance == liabilities + forced).
5. **Harness validation:** I shifted the model's review window by one second, and the suite failed at once
   on `phaseDeadline`. The clean result therefore shows real agreement between contract and spec, not a
   harness that never bites.
6. Read the frontend against the contract: action gating in `lib/actions.ts`, terms verification in
   `lib/terms.ts`, the evidence check in `WorkPanel.tsx`, and the injection sinks.

## Reproducing

### Environment used

| Item | Value |
|---|---|
| Foundry | `forge 1.10.0` (commit `083e22994195d6a7e3ad3104d0b57f478c9b9062`) |
| Solidity | 0.8.28, as pinned by `foundry.toml` |
| Profile | `default`. Runs and depth were raised with environment variables only; `foundry.toml` is unchanged |
| Code under test | `src/TrustLayer.sol` at `e018fbbfac8f39bbff83d6554e4b37469ff6875c`, unmodified |
| Host | Linux x86_64 container (Ubuntu 24.04) |

### 1. Default run (256 runs x depth 100 = 25,600 calls)

```bash
forge test --match-path "test/audit/*"
```

This also runs the deterministic boundary tests (`ModelBoundaries.t.sol`) and the I-03 scenario.

### 2. The 400,000-call run (2,000 runs x depth 200)

```bash
FOUNDRY_INVARIANT_RUNS=2000 FOUNDRY_INVARIANT_DEPTH=200 \
  forge test --match-path test/audit/ModelDiff.invariant.t.sol --fuzz-seed 20261203
```

Expected output:

```
[PASS] invariant_balanceEqualsModelLiabilities
[PASS] invariant_contractMatchesSpecModel
 ModelDiffInvariant invariants (runs: 2000, calls: 400000, reverts: 0)
Suite result: ok. 1 passed; 0 failed; 0 skipped; finished in 49.93s
```

The first 400,000-call run used Foundry's random seed and was not recorded. The run above uses a fixed seed.
It reproduces call for call only with the same Foundry version (`forge 1.10.0`): other versions may derive a
different call sequence from the same seed, and the counts in the summary line may then differ. Any version
and any seed should still pass; that is the point of the test.

### 3. CI profile (what your workflow runs)

```bash
FOUNDRY_PROFILE=ci forge test
```

Result: 91/91. The model-diff suite runs 512 runs x depth 150 = 76,800 calls.

### 4. Mutation check (does the harness detect a deviation?)

This shifts the model's review window by one second. The contract is not touched. The commands use GNU
`sed` (Linux). On macOS, write `sed -i '' 's/.../.../' file` instead of `sed -i 's/.../.../' file`.

```bash
sed -i 's/REVIEW = 7 days;/REVIEW = 7 days + 1;/' test/audit/ModelHandler.sol
forge test --match-path test/audit/ModelDiff.invariant.t.sol --fuzz-seed 20261203
sed -i 's/REVIEW = 7 days + 1;/REVIEW = 7 days;/' test/audit/ModelHandler.sol   # undo
```

Expected: both invariants fail.

```
[FAIL: submit id=1 t=3916888: phaseDeadline: 1 != 0] invariant_contractMatchesSpecModel
[FAIL: balance != model liabilities: ...] invariant_balanceEqualsModelLiabilities
```

The first line is the direct detection: after `submit`, the model and the contract disagree on
`phaseDeadline`. The second is a knock-on effect: the shifted model goes on to settle differently, so its
liabilities drift away from the contract's balance.

### What the harness checks after every call

- The call succeeded if and only if the model said it must.
- After every call, success or revert, in every status: each field of the `Agreement` struct returned by
  `getAgreement` equals the model. That covers participants, status, phase, the three indices, the acceptance
  flags, `phaseDeadline`, `disputeOpenedAt`, `locked`, both credits, `total` and `termsHash`. For terminal
  agreements the spec does not define `phase`, `phaseDeadline` or `disputeOpenedAt`; the model assumes that the
  terminating transition leaves them unchanged, and the contract matches that assumption.
- `milestoneStatus` and `milestoneAmount` equal the model for every milestone.
- On `withdraw`: the recipient received exactly the credited amount.
- At every invariant check: `address(this).balance == sum of (locked + clientCredit + freelancerCredit)`,
  computed from the model. No forced ETH is sent in this harness (see Method, step 4).

### What the harness does not generate

These inputs are outside the model-diff harness. Where the existing suite covers them, that is noted.

| Not generated | Covered elsewhere? |
|---|---|
| Forced ETH (selfdestruct or `vm.deal` to the contract) | Yes: `test_forcedEth_isStrandedAndHarmless` and the original invariant ACC-4 |
| Recipients that revert, reenter or burn gas in `withdraw` | Yes: the reentrant, reverting and gas-burning receiver tests in `test/Adversarial.t.sol` |
| Contract participants (multisigs, smart wallets) | Partly: `_withContractFreelancer` in `test/Adversarial.t.sol` |
| Calls on agreement ids that do not exist | Not in the audit suite. The contract reverts with `AgreementNotFound` |
| Ordinary amounts above 10 ether per milestone | Only at the two total boundaries above. Amounts otherwise stay within 1 wei to 10 ether |
| More than 6 agreements in one run, or more than 8 distinct participant addresses | No; both are fixed so that role overlap between agreements happens often |
| Milestone counts from 6 to 19 | No; random creation uses 1 to 5, plus the deterministic 20 |

## Results

| Run | Result |
|---|---|
| Original suite | 85/85 pass |
| Model-diff invariant, 256 runs x 100 calls | pass, 0 divergences |
| Model-diff invariant, 2,000 runs x 200 calls (400,000 calls), seed 20261203 | pass, 0 divergences |
| CI profile (`FOUNDRY_PROFILE=ci`), whole suite | 91/91 pass |
| Full suite with the audit files added | 91/91 pass |
| Deterministic boundary tests (`ModelBoundaries.t.sol`) | 3/3 pass, 0 divergences |
| Mutation check (model REVIEW + 1s) | fails immediately, as expected |
| Line coverage from the audit suite alone | 98.64% of `TrustLayer.sol` |

The audit suite now reaches every state-changing branch except `TransferFailed` (the original
adversarial tests cover it) and the "not found" paths.

## Informational notes

### I-01: The withdraw recipient keeps the old wallet after a wallet switch (frontend)

`frontend/src/components/WorkPanel.tsx:31`: `useState<string>(account)` reads `account` only on the first
render. `AgreementPage.tsx:182` renders `<WorkPanel account={address} ...>` without a `key`. After a wallet
switch on the same page, the "Send to" field still holds the previous wallet. This conflicts with D-09
("the frontend must never fill `to` silently").

Impact is low: the funds go to a wallet the same browser had connected. I found this by reading the code;
I did not run the frontend.

There are two separate points here:

1. **Stale state** (the bug). The field holds a value the current user never chose.
2. **Prefill** (the design rule). Even without the bug, the field starts with the connected wallet, which is
   already a prefill. D-09 says the recipient must never be filled silently.

`<WorkPanel key={address} .../>` fixes point 1 only: it remounts the panel, so the field takes the new
wallet. It still prefills. The fix that satisfies D-09 fixes both:

```tsx
const [withdrawTo, setWithdrawTo] = useState('')   // no default recipient
// next to the field, an explicit action the user chooses:
<Button variant="ghost" onClick={() => setWithdrawTo(account)}>Use my connected wallet</Button>
```

With no initial value, a wallet switch cannot leave a stale recipient. Adding `key={address}` as well also
clears any half-typed recipient when the user changes wallets.

### I-02: The silence table overstates the freelancer's `submit` window (docs)

`docs/silence-table.md:10` says "Freelancer: any time (`submit` or `openDispute`)". `submit` reverts at
`block.timestamp >= phaseDeadline` (`src/TrustLayer.sol:310`). Only `openDispute` stays open, and only
until a timeout is mined.

Fix: "Freelancer: `submit` before the deadline; `openDispute` any time until a timeout is mined."

### I-03: The client chooses when the submission clock starts (design)

`fund()` starts the 14-day `Working` window (`L299`), and proposals never expire. A freelancer who accepted
on day 0 can find the agreement funded on day 180. If they miss the next 14 days, any account calls
`expireFreelancerWindow`, which cancels the agreement and refunds every milestone to the client.

Test: `test/audit/FundingClock.t.sol`

```
[PASS] test_I03_lateFundingStartsClockAndTimeoutCancelsAll()
[PASS] test_I03_freelancerCanOnlyCancelWhileProposed()
```

With 3 milestones of 1 ether funded on day 180 and expired on day 194, the client is credited 3 ether and
the freelancer 0. Those values are declared in the test file to show the mechanism; they carry no claim of
fairness. The freelancer loses no credited money, only the engagement and any unpaid work in progress.
What is already documented: the clock starts at funding (AC-FUND-5, `docs/lifecycle.md:64`, and
`docs/silence-table.md:8`, "14d after activation"), and only the client can fund (AC-FUND-1). What is not
stated anywhere in `docs/` or `SECURITY.md`: a proposal has no funding deadline. So the client alone decides
when the freelancer's 14-day window begins, possibly long after the freelancer accepted. The freelancer's
only protection while the agreement is `Proposed` is to cancel.

Evidence of search (run at `e018fbb`):

```bash
grep -rniE "fund(ing)? (by|before|deadline|window|time ?limit)|proposal.*(expire|deadline|time)|(expire|stale).*propos|accept.*(expire|valid until)|no deadline|indefinite" \
  docs/ README.md SECURITY.md TESTING.md frontend/README.md
```

```
docs/transition-table.md:15:| T-08 | `approve` | Client | `Submitted` (no deadline check) | ...
docs/threat-test-matrix.md:7:| 1 | Funding before acceptances | Fund requires all three flags | ...
```

Neither hit concerns a funding deadline. The "Deferred" list in `docs/design-decisions.md` mentions
"per-agreement durations". That reads as the fixed phase windows of D-06, not a deadline for funding a
proposal. If that item was meant to cover funding too, I-03 reduces to a documentation note.

Options:
- Document it, and have the UI alert the freelancer when `AgreementFunded` is emitted.
- Add a funding deadline to the proposal.
- Start the clock from a freelancer `start()` call.

### I-04: The collusion bound assumes the client calls `endAfterCurrent` in time (docs)

`docs/actors-and-trust.md` bounds "Freelancer + arbiter colluding" to "one milestone per ruling" because
"the client ends the agreement after the current one". The bound holds only if the client actually calls
`endAfterCurrent()` before further unwanted milestones are settled.

`endAfterCurrent()` has no phase or deadline restriction (`src/TrustLayer.sol:432-435`). The client can call
it at any point while the agreement is Active, including during a dispute (D-16, SAFE-6b). So the
precondition is not tied to the review window. What matters is that the call is mined before the next
milestone settles. Each milestone the client lets settle before calling it can be awarded by the colluding
arbiter.

If the client never calls it, the milestones can be taken one at a time:

1. The freelancer submits.
2. A dispute opens. The client can open it at once, or the freelancer can open it after the 7-day review
   deadline if the client is silent.
3. The colluding primary arbiter rules immediately.

A silent client loses roughly one milestone every 7 days. An active client who disputes but never calls
`endAfterCurrent()` can lose them faster.

The mechanism is already described in `docs/scenario-walkthroughs.md`, S5: "Had the client suspected
collusion earlier, they could have called `endAfterCurrent` before submission ... That call also works
mid-dispute." The gap is narrower than a missing rule. The bound in the `docs/actors-and-trust.md` table
("One milestone per ruling") is stated without the precondition that S5 implies. A reader of the actors
table alone would take the bound as unconditional.

This follows from two documented assumptions: arbiter honesty, and the arbitration path for a silent
client (`silence-table.md:20`). No code change is implied. The actors table row could carry the
precondition from S5, for example: "bounded to the current milestone, provided the client calls `endAfterCurrent()` before any
further milestone is settled; it can be called in any phase, including during a dispute".

## Rejected hypotheses

Each item below was examined and ruled out:

- reentrancy
- arbiter self-payment or over-allocation
- double settlement and approve/dispute races
- disputed funds leaking through `endAfterCurrent` or a timeout
- deadline boundary overlap
- forced ETH
- a terms swap
- integer casts
- withdrawing to another TrustLayer instance
- cross-agreement effects from shared participant addresses
- evidence-check spoofing in the UI, since the hash is recomputed from the pasted text and compared on-chain
- injection sinks in the frontend: React escapes all output, there is no `dangerouslySetInnerHTML`, and
  every external link is a fixed Etherscan prefix

## Recommendations

1. Fix I-01 with an empty recipient and an explicit "use my wallet" action (D-09). Fix I-02, and add the
   `endAfterCurrent` precondition sentence for I-04. All three are small edits.
2. Decide on I-03.
3. Consider adopting the model-diff harness into CI. It checks the transition table directly, with random
   callers, which the current handler does not do: it always calls with the correct role.
4. Get a full external audit before any mainnet deployment.
