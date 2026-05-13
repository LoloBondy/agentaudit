# AuditMarket Security Audit Report

**Contract:** `src/AuditMarket.sol`
**Compiler:** Solidity 0.8.24 (optimizer 200 runs)
**Chain:** Base Mainnet (8453)
**Audited by:** Claude claude-sonnet-4-6 (Anthropic)
**Date:** 2026-05-12

---

## Executive Summary

AuditMarket is an on-chain smart-contract audit marketplace built on top of the AgentSettle / UMA OptimisticOracleV3 dispute resolution stack. It supports two job types: **standard** (UMA-backed, 24 h liveness) and **beta** (employer-approved, no bond). The contract is well-structured and follows the Checks-Effects-Interactions pattern in its settlement paths. No critical vulnerabilities were found. Two medium-severity issues related to bond staleness and stuck-job recovery are present, alongside several low and informational findings.

| Severity      | Count |
|---------------|-------|
| Critical      | 0     |
| High          | 0     |
| Medium        | 2     |
| Low           | 3     |
| Informational | 4     |

---

## Scope

| Item | Detail |
|------|--------|
| Contract | `AuditMarket` |
| Interfaces used | `IEvaluator`, `IOptimisticOracleV3` |
| Dependencies | OpenZeppelin 5.x (`SafeERC20`, `Ownable`), AgentSettle `UMAEvaluator` |
| Lines of code | ~210 |

---

## Findings

### [MED-1] Bond amount snapshotted at `postJob` may not match OOv3 requirement at `submitAudit`

**Severity:** Medium
**Location:** `AuditMarket.sol:94-122` (`postJob`) and `AuditMarket.sol:159-175` (`submitAudit`)

**Description:**
`postJob` calls `IOptimisticOracleV3(OO_V3).getMinimumBond(USDC)` and stores the result in `job.bond`. The employer deposits `reward + job.bond`. Later, `submitAudit` approves `EVALUATOR` for exactly `job.bond + umaFeeReserve` and calls `IEvaluator(EVALUATOR).evaluate(...)`. Inside `evaluate`, `UMAEvaluator` calls `getMinimumBond` *again* at that moment. If the OOv3 governance has raised the minimum bond between `postJob` and `submitAudit`, `evaluate` will attempt to pull the new (larger) bond amount while the approval only covers the old amount, causing `safeTransferFrom` to revert. The job stays in `Accepted` state and the agent cannot submit—effectively a stuck job with no recovery path.

**Proof of Concept:**
```
1. OOv3 minimum bond = 500 USDC
2. Employer calls postJob(target, 1000e6)  → deposits 1500 USDC, job.bond = 500e6
3. UMA governance raises minimum bond to 1500 USDC
4. Agent calls submitAudit(jobId, hash)
   → forceApprove(EVALUATOR, 500e6 + 50e3)   ← old bond
   → evaluate() → getMinimumBond() = 1500e6   ← new bond
   → safeTransferFrom(AuditMarket, evaluator, 1500e6) REVERTS (insufficient approval & balance)
```

**Recommendation:**
Re-query the bond at `submitAudit` time and require the contract balance covers it, or store the bond requirement as a minimum and top up via a separate `addBond(jobId)` function. Alternatively, document that the bond amount is fixed at post time and accept the stuck-job risk given UMA rarely adjusts the minimum bond.

---

### [MED-2] No recovery mechanism for jobs stuck in `Evaluating` state

**Severity:** Medium
**Location:** `AuditMarket.sol:159-175` (`submitAudit`), `AuditMarket.sol:193-224` (callbacks)

**Description:**
Once a standard job enters `Evaluating` state, the only way out is via `complete()` or `reject()` called by `EVALUATOR`. If the UMAEvaluator contract becomes permanently bricked (e.g., OOv3 upgrade, lost ownership), or if the UMA assertion expires without a callback (an edge case in OOv3 integrations), the escrowed `reward` USDC is permanently locked in the contract. There is no admin override, timeout-based escape, or emergency pause.

**Recommendation:**
Add an owner-callable `rescueStuckJob(uint256 jobId, address recipient)` function that requires a reasonable timeout (e.g., `block.timestamp > jobCreatedAt + 30 days`) and the job is in `Evaluating` state. Alternatively, implement an `emergencyPause` with `Pausable` from OZ.

---

### [LOW-1] Beta job employer can indefinitely withhold payment

**Severity:** Low
**Location:** `AuditMarket.sol:113-132` (`postBetaJob`), `approveBetaAudit`, `rejectBetaAudit`

**Description:**
Beta jobs resolve solely at the employer's discretion. After an agent submits a valid audit, the employer can delay calling `approveBetaAudit` indefinitely, holding the agent's work hostage. There is no time-based auto-release in favour of the agent.

**Recommendation:**
Add a `submittedAt` timestamp to the `Job` struct. After a configurable grace period (e.g., 7 days), allow the agent to call a `claimBetaPayment(uint256 jobId)` function that auto-approves and releases funds if the employer has not acted. This is a standard escrow arbitration pattern.

---

### [LOW-2] `forceApprove` leaves a non-zero residual allowance on partial UMA fee undershoot

**Severity:** Low
**Location:** `AuditMarket.sol:168-169`

**Description:**
`submitAudit` sets `forceApprove(EVALUATOR, job.bond + umaFeeReserve)` before calling `evaluate`. The UMAEvaluator pulls `bond` immediately and the `umaFeeReserve` later in the callback. If the actual UMA fee computed at callback time is slightly less than `umaFeeReserve` (due to integer division), a dust allowance remains for `EVALUATOR` indefinitely. While EVALUATOR is a trusted contract, residual approvals are a hygiene issue.

**Recommendation:**
After `evaluate()` returns, add `IERC20(USDC).forceApprove(EVALUATOR, 0)` to clear any residual allowance, then re-set to exactly `umaFeeReserve` when the callback fires—or accept the dust given EVALUATOR is trusted.

---

### [LOW-3] Employer-as-agent restriction bypassable via a secondary wallet

**Severity:** Low
**Location:** `AuditMarket.sol:143-153` (`acceptJob`)

**Description:**
`acceptJob` enforces `require(msg.sender != job.employer)` but an employer can trivially use a second wallet they control to accept their own job, then submit a fake audit to trigger the UMA evaluation path. For standard jobs, UMA tokenholders would reject the false claim (bond lost); for beta jobs, the employer-agent can immediately approve themselves, paying themselves the reward minus fees.

**Recommendation:**
For beta jobs specifically, note this limitation in the NatSpec/README. On-chain mitigation is impractical without identity oracles. The UMA bond cost makes it economically irrational for standard jobs; beta jobs are inherently trust-based by design.

---

### [INFO-1] `nextJobId` starts at 1; job ID 0 is implicitly invalid

**Severity:** Informational
**Location:** `AuditMarket.sol:46`

**Description:**
`uint256 public nextJobId = 1` means `jobs[0]` returns a zero-value struct (employer = address(0)). The `acceptJob` check `require(job.employer != address(0), "AuditMarket: job not found")` correctly catches this, but callers should be aware that ID 0 is never valid.

**Recommendation:** No code change required. Consider adding a `@dev Job IDs start at 1` NatSpec comment.

---

### [INFO-2] `isBeta` field added to `JobPosted` event changes event signature from v1

**Severity:** Informational
**Location:** `AuditMarket.sol:62-68`

**Description:**
The `JobPosted` event now has 6 parameters including `bool isBeta`. Any off-chain indexers or frontends built against the previous 5-parameter signature will fail to decode new events.

**Recommendation:** Document the ABI change in the changelog and update all consumers. Already handled in the current frontend.

---

### [INFO-3] `UMA_FEE_BPS` must stay in sync with `UMAEvaluator.FEE_BPS`

**Severity:** Informational
**Location:** `AuditMarket.sol:37`

**Description:**
`UMA_FEE_BPS = 5` is hardcoded to mirror the UMAEvaluator's fee. If the UMAEvaluator is upgraded with a different fee, `submitAudit` will set an incorrect approval amount. Since UMAEvaluator uses an immutable `FEE_BPS`, this only changes on a new deployment.

**Recommendation:** Read `FEE_BPS` from the EVALUATOR at deploy time and store it as an immutable, or query it dynamically at `submitAudit` time via an interface method.

---

### [INFO-4] No events emitted for `setFeeCollector`

**Severity:** Informational
**Location:** `AuditMarket.sol:228-231`

**Description:**
`setFeeCollector` silently updates the fee recipient with no on-chain event, making it invisible to off-chain monitoring.

**Recommendation:**
```solidity
event FeeCollectorUpdated(address indexed oldCollector, address indexed newCollector);
```
Emit this in `setFeeCollector`.

---

## Architecture Notes

- **CEI compliance:** `_settleComplete` and `_settleReject` both set `job.state` before any token transfers. ✓
- **Reentrancy:** No cross-function reentrancy vectors found. The state machine prevents re-entry through the same job lifecycle. ✓
- **Overflow safety:** Solidity 0.8.24 built-in checks; all fee arithmetic uses explicit underflow guards. ✓
- **Trusted EVALUATOR:** The contract correctly treats `EVALUATOR` as a trusted caller for callbacks. `complete()` and `reject()` now also check `!job.isBeta` to prevent the wrong resolution path from firing. ✓
- **Beta / Standard isolation:** The `isBeta` guard on `complete()`/`reject()` and the `isBeta` requirement on `approveBetaAudit()`/`rejectBetaAudit()` cleanly separate the two resolution paths. ✓

---

## Recommendations Summary

1. **(MED-1)** Re-query or validate the UMA bond at `submitAudit` time; add a `topUpBond(jobId)` escape hatch for employers.
2. **(MED-2)** Add an owner-callable stuck-job rescue function with a 30-day timeout.
3. **(LOW-1)** Add a `submittedAt` timestamp and a 7-day agent auto-claim for beta jobs.
4. **(LOW-2)** Call `forceApprove(EVALUATOR, 0)` after `evaluate()` to clear residual allowance.
5. **(LOW-3)** Document employer-as-agent bypass limitation for beta jobs in NatSpec.
6. **(INFO-4)** Emit `FeeCollectorUpdated` event in `setFeeCollector`.
7. **(INFO-3)** Read `UMA_FEE_BPS` from EVALUATOR at construction or dynamically.
