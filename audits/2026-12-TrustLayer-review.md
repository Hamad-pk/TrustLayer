# TrustLayer: security review

- Repository: https://github.com/Hamad-pk/TrustLayer
- Commit: `e018fbbfac8f39bbff83d6554e4b37469ff6875c` (main, 2026-11-29)
- Scope: `src/TrustLayer.sol`. The frontend was reviewed where it carries a security duty: terms
  verification, withdraw recipient, evidence checking, and action gating.
- Reviewer: Hosam Mansour (Wojack)
- Date: 2026-12-03
- Type: informal review. This is not a formal audit and gives no guarantee.

## Summary

I found **no vulnerability in the contract**. The in-depth pass added an independent executable model of
the specification and ran the contract against it. The contract matched it on 400,000 random calls with
no divergence. Each call came from a random caller (the right role, a wrong role, or an outsider), with
invalid inputs and time jumps that land on the exact deadline boundaries.

Four informational notes, none involving loss of credited funds:

| ID | Title | Kind |
|---|---|---|
| I-01 | The withdraw recipient keeps the old wallet after a wallet switch | Frontend |
| I-02 | The silence table says `submit` is available "any time" in `RevisionRequested` | Docs |
| I-03 | The client chooses when the freelancer's submission clock starts; proposals never expire | Design, with a test |
| I-04 | The "one milestone per ruling" collusion bound assumes the client reacts within each review window | Docs / trust model |

## Method

1. Read the specification first: `SECURITY.md`, every file in `docs/`, and decisions D-01..D-25.
2. Wrote a threat model and a coverage matrix in which every entry point and actor is checked or tied to a
   documented decision.
3. Ran a gate-based coverage checklist: closure checks, state edges, actor classes, value flow, failure
   enumeration, and guard consistency.
4. **Spec-model differential fuzzing** (new: `test/audit/ModelHandler.sol`, `test/audit/ModelDiff.invariant.t.sol`):
   - I wrote a reference model from the transition table (T-01..T-17) and D-06/D-25 without reading the
     implementation. Spec constants are re-declared in the harness, not read from the contract.
   - For every action, the model predicts whether the call must succeed. If it succeeds, the model also
     predicts every resulting storage field, the `milestoneStatus` view of each milestone, and the exact
     ETH the recipient receives.
   - Callers are random across all four roles, other participants, and an outsider.
   - Eight addresses are shared across agreements, so one address is a client in one agreement and an
     arbiter in another.
   - Inputs are deliberately invalid: wrong terms hashes, zero hashes, wrong `msg.value`, invalid creation
     arguments, and allocations above the milestone amount.
   - Time jumps land at deadline-1, deadline and deadline+1 for every phase and for both arbiter windows.
   - A second invariant asserts `address(this).balance == model liabilities` exactly.
5. **Harness validation:** I shifted the model's review window by one second, and the suite failed at once
   on `phaseDeadline`. The clean result therefore shows real agreement between contract and spec, not a
   harness that never bites.
6. Read the frontend against the contract: action gating in `lib/actions.ts`, terms verification in
   `lib/terms.ts`, the evidence check in `WorkPanel.tsx`, and the injection sinks.

## Reproducing

```bash
forge test --match-path "test/audit/*"
```

## Results

| Run | Result |
|---|---|
| Original suite | 85/85 pass |
| Model-diff invariant, 256 runs x 100 calls | pass, 0 divergences |
| Model-diff invariant, 2,000 runs x 200 calls (400,000 calls) | pass, 0 divergences |
| Full suite with the audit files added | 88/88 pass |
| Mutation check (model REVIEW + 1s) | fails immediately, as expected |
| Line coverage from the audit suite alone | 98.64% of `TrustLayer.sol` |

The audit suite reaches every state-changing branch except three: `TotalTooLarge` and `TransferFailed`
(the original unit tests cover both) and the "not found" paths.

## Informational notes

### I-01: The withdraw recipient keeps the old wallet after a wallet switch (frontend)

`frontend/src/components/WorkPanel.tsx:31`: `useState<string>(account)` reads `account` only on the first
render. `AgreementPage.tsx:182` renders `<WorkPanel account={address} ...>` without a `key`. After a wallet
switch on the same page, the "Send to" field still holds the previous wallet. This conflicts with D-09
("the frontend must never fill `to` silently").

Impact is low: the funds go to a wallet the same browser had connected. I found this by reading the code;
I did not run the frontend.

Fix: `<WorkPanel key={address} .../>`, or start the field empty and offer a "use my wallet" button.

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
D-06 and D-13 document the fixed windows and the timeout, but not that the counterparty picks the start.

Options:
- Document it, and have the UI alert the freelancer when `AgreementFunded` is emitted.
- Add a funding deadline to the proposal.
- Start the clock from a freelancer `start()` call.

### I-04: The collusion bound assumes an active client (docs)

`docs/actors-and-trust.md` bounds "Freelancer + arbiter colluding" to "one milestone per ruling" because
"the client ends the agreement after the current one". That bound needs the client to act within each
7-day review window.

A client who stops responding can be drained one milestone at a time. The freelancer submits, waits 7
days, and opens a dispute, and the colluding primary arbiter rules in the same block. That is about 7 days
per milestone.

This follows from two documented assumptions: arbiter honesty, and the arbitration path for a silent
client (`silence-table.md:20`). No code change is implied. The actors table should state the precondition,
for example: "bounded to one milestone per ruling, provided the client disputes or ends the agreement
within each review window".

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

1. Fix I-01 and I-02, and add the precondition sentence for I-04. All three are small edits.
2. Decide on I-03.
3. Consider adopting the model-diff harness into CI. It checks the transition table directly, with random
   callers, which the current handler does not do: it always calls with the correct role.
4. Get a full external audit before any mainnet deployment.
