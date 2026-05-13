// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

// ── Minimal interfaces ────────────────────────────────────────────────────────

interface IEvaluator {
    function evaluate(address jobContract, uint256 jobId, bytes32 deliverableHash) external;
}

interface IOptimisticOracleV3 {
    function getMinimumBond(address currency) external view returns (uint256);
}

// ─────────────────────────────────────────────────────────────────────────────
// AuditMarket — ERC-8183 compatible smart-contract audit marketplace
//
// Two job types:
//   STANDARD — employer deposits reward + UMA OOv3 bond; resolution via UMA
//              OptimisticOracleV3 with a 24 h liveness window.
//   BETA     — employer deposits reward only (no bond); agent submits
//              deliverable; employer manually approves or rejects.
//
// Security fixes (v2):
//   MED-1: bondAmount is now owner-controlled via updateBondAmount() instead of
//          being re-queried from OOv3 on every postJob, eliminating bond-
//          staleness mismatches between postJob and submitAudit.
//   MED-2: rescueStuckJob() lets the owner recover employer funds if a standard
//          job has been stuck in Evaluating state for more than RESCUE_TIMEOUT.
// ─────────────────────────────────────────────────────────────────────────────
contract AuditMarket is Ownable {
    using SafeERC20 for IERC20;

    // ── Protocol constants ─────────────────────────────────────────────────────
    uint256 public constant PLATFORM_FEE_BPS = 200;       // 2 %
    uint256 public constant UMA_FEE_BPS      = 5;         // 0.05 %
    uint256 public constant RESCUE_TIMEOUT   = 72 hours;  // MED-2

    // ── Immutables ─────────────────────────────────────────────────────────────
    address public immutable USDC;
    address public immutable EVALUATOR; // AgentSettle UMAEvaluator
    address public immutable OO_V3;     // UMA OptimisticOracleV3 (reference only)

    // ── Mutable state ──────────────────────────────────────────────────────────
    address public feeCollector;
    uint256 public bondAmount;    // MED-1: owner-settable UMA bond for standard jobs
    uint256 public nextJobId = 1;

    enum JobState { Open, Accepted, Evaluating, Complete, Rejected, Cancelled }

    struct Job {
        address employer;
        address targetContract; // contract under audit
        uint256 reward;         // USDC payment to agent on success
        uint256 bond;           // UMA OOv3 bond locked at post time (0 for beta)
        address agent;
        JobState state;
        bool isBeta;            // true → employer-approved resolution, no UMA bond
    }

    mapping(uint256 => Job)     public jobs;
    mapping(uint256 => uint256) public jobSubmittedAt; // MED-2: submitAudit timestamp

    // ── Events ─────────────────────────────────────────────────────────────────
    event JobPosted(
        uint256 indexed jobId,
        address indexed employer,
        address indexed target,
        uint256 reward,
        uint256 bond,
        bool isBeta
    );
    event JobAccepted(uint256 indexed jobId, address indexed agent);
    event AuditSubmitted(uint256 indexed jobId, bytes32 deliverableHash);
    event JobComplete(uint256 indexed jobId, address indexed agent, uint256 agentPayout);
    event JobRejected(uint256 indexed jobId);
    event JobCancelled(uint256 indexed jobId);
    event JobRescued(uint256 indexed jobId, address indexed employer, uint256 refund);
    event BondAmountUpdated(uint256 oldAmount, uint256 newAmount);
    event FeeCollectorUpdated(address indexed oldCollector, address indexed newCollector);

    // ── Constructor ────────────────────────────────────────────────────────────
    constructor(
        address _usdc,
        address _evaluator,
        address _ooV3,
        address _feeCollector
    ) Ownable(msg.sender) {
        require(_usdc         != address(0), "AuditMarket: zero usdc");
        require(_evaluator    != address(0), "AuditMarket: zero evaluator");
        require(_ooV3         != address(0), "AuditMarket: zero ooV3");
        require(_feeCollector != address(0), "AuditMarket: zero feeCollector");
        USDC         = _usdc;
        EVALUATOR    = _evaluator;
        OO_V3        = _ooV3;
        feeCollector = _feeCollector;
        // MED-1: snapshot bond at deploy; owner can update via updateBondAmount()
        bondAmount = IOptimisticOracleV3(_ooV3).getMinimumBond(_usdc);
    }

    // ── Employer: standard job ─────────────────────────────────────────────────

    /**
     * @notice Post a standard audit job backed by UMA dispute resolution.
     * @dev    Employer deposits reward + bondAmount (set at deploy, updatable by owner).
     *         Bond is consumed by UMA; it is not returned regardless of outcome.
     */
    function postJob(address target, uint256 reward) external returns (uint256 jobId) {
        require(target != address(0), "AuditMarket: zero target");
        require(reward > 0,           "AuditMarket: zero reward");

        uint256 bond = bondAmount; // MED-1: use stored value, not live OOv3 query
        IERC20(USDC).safeTransferFrom(msg.sender, address(this), reward + bond);

        jobId = nextJobId++;
        jobs[jobId] = Job({
            employer:       msg.sender,
            targetContract: target,
            reward:         reward,
            bond:           bond,
            agent:          address(0),
            state:          JobState.Open,
            isBeta:         false
        });

        emit JobPosted(jobId, msg.sender, target, reward, bond, false);
    }

    // ── Employer: beta job ─────────────────────────────────────────────────────

    /**
     * @notice Post a BETA audit job — escrow only, no UMA bond required.
     * @dev    Resolution is manual: employer calls approveBetaAudit() or
     *         rejectBetaAudit() after the agent submits.  Any USDC amount.
     */
    function postBetaJob(address target, uint256 reward) external returns (uint256 jobId) {
        require(target != address(0), "AuditMarket: zero target");
        require(reward > 0,           "AuditMarket: zero reward");

        IERC20(USDC).safeTransferFrom(msg.sender, address(this), reward);

        jobId = nextJobId++;
        jobs[jobId] = Job({
            employer:       msg.sender,
            targetContract: target,
            reward:         reward,
            bond:           0,
            agent:          address(0),
            state:          JobState.Open,
            isBeta:         true
        });

        emit JobPosted(jobId, msg.sender, target, reward, 0, true);
    }

    /**
     * @notice Cancel an open job and return the full deposit.
     */
    function cancelJob(uint256 jobId) external {
        Job storage job = jobs[jobId];
        require(job.employer == msg.sender,    "AuditMarket: not employer");
        require(job.state    == JobState.Open, "AuditMarket: not open");

        job.state = JobState.Cancelled;
        IERC20(USDC).safeTransfer(job.employer, job.reward + job.bond);

        emit JobCancelled(jobId);
    }

    // ── Agent actions ──────────────────────────────────────────────────────────

    /**
     * @notice Accept an open job. Reserves it exclusively for msg.sender.
     */
    function acceptJob(uint256 jobId) external {
        Job storage job = jobs[jobId];
        require(job.employer != address(0),    "AuditMarket: job not found");
        require(job.state    == JobState.Open, "AuditMarket: not open");
        require(msg.sender   != job.employer,  "AuditMarket: employer cannot be agent");

        job.agent = msg.sender;
        job.state = JobState.Accepted;

        emit JobAccepted(jobId, msg.sender);
    }

    /**
     * @notice Submit the audit deliverable hash.
     * @dev    Standard jobs: triggers UMA evaluation (~24 h window).
     *         Beta jobs: sets state to Evaluating; awaits employer approval.
     */
    function submitAudit(uint256 jobId, bytes32 deliverableHash) external {
        Job storage job = jobs[jobId];
        require(job.state  == JobState.Accepted, "AuditMarket: not accepted");
        require(msg.sender == job.agent,          "AuditMarket: not agent");

        job.state = JobState.Evaluating;
        jobSubmittedAt[jobId] = block.timestamp; // MED-2: record submission time

        emit AuditSubmitted(jobId, deliverableHash);

        if (!job.isBeta) {
            uint256 umaFeeReserve = (job.reward * UMA_FEE_BPS) / 10_000;
            IERC20(USDC).forceApprove(EVALUATOR, job.bond + umaFeeReserve);
            IEvaluator(EVALUATOR).evaluate(address(this), jobId, deliverableHash);
        }
    }

    // ── Beta resolution (employer only) ───────────────────────────────────────

    /**
     * @notice Approve a beta audit — releases reward to the agent minus 2 % fee.
     */
    function approveBetaAudit(uint256 jobId) external {
        Job storage job = jobs[jobId];
        require(job.isBeta,                        "AuditMarket: not beta");
        require(msg.sender == job.employer,         "AuditMarket: not employer");
        require(job.state  == JobState.Evaluating,  "AuditMarket: wrong state");

        _settleComplete(job, jobId, 0);
    }

    /**
     * @notice Reject a beta audit — refunds full reward to the employer.
     */
    function rejectBetaAudit(uint256 jobId) external {
        Job storage job = jobs[jobId];
        require(job.isBeta,                        "AuditMarket: not beta");
        require(msg.sender == job.employer,         "AuditMarket: not employer");
        require(job.state  == JobState.Evaluating,  "AuditMarket: wrong state");

        _settleReject(job, jobId);
    }

    // ── ERC-8183 callbacks (standard jobs, EVALUATOR only) ────────────────────

    function escrowAmount(uint256 jobId) external view returns (uint256) {
        return jobs[jobId].reward;
    }

    /**
     * @notice Called by UMAEvaluator when UMA resolves as true (standard jobs only).
     */
    function complete(uint256 jobId, uint256 umaFee) external {
        require(msg.sender == EVALUATOR, "AuditMarket: not evaluator");
        Job storage job = jobs[jobId];
        require(!job.isBeta,                       "AuditMarket: beta job");
        require(job.state == JobState.Evaluating,  "AuditMarket: wrong state");

        _settleComplete(job, jobId, umaFee);
    }

    /**
     * @notice Called by UMAEvaluator when UMA resolves as false (standard jobs only).
     */
    function reject(uint256 jobId) external {
        require(msg.sender == EVALUATOR, "AuditMarket: not evaluator");
        Job storage job = jobs[jobId];
        require(!job.isBeta,                       "AuditMarket: beta job");
        require(job.state == JobState.Evaluating,  "AuditMarket: wrong state");

        _settleReject(job, jobId);
    }

    // ── Admin ──────────────────────────────────────────────────────────────────

    /**
     * @notice MED-1 fix: update the UMA bond amount used for new standard jobs.
     * @dev    Call this whenever UMA governance changes the OOv3 minimum bond.
     *         Existing jobs keep their snapshotted bond value.
     */
    function updateBondAmount(uint256 newAmount) external onlyOwner {
        emit BondAmountUpdated(bondAmount, newAmount);
        bondAmount = newAmount;
    }

    /**
     * @notice MED-2 fix: rescue a job stuck in Evaluating state after 72 hours.
     * @dev    Refunds the reward to the employer. Bond is irrecoverable once
     *         submitted to UMA OOv3, so only the reward is returned.
     *         Owner-only to prevent griefing; requires RESCUE_TIMEOUT elapsed.
     */
    function rescueStuckJob(uint256 jobId) external onlyOwner {
        Job storage job = jobs[jobId];
        require(job.state == JobState.Evaluating, "AuditMarket: not evaluating");
        require(
            block.timestamp >= jobSubmittedAt[jobId] + RESCUE_TIMEOUT,
            "AuditMarket: rescue timeout not elapsed"
        );

        job.state = JobState.Cancelled;
        uint256 refund = job.reward;
        IERC20(USDC).safeTransfer(job.employer, refund);

        emit JobRescued(jobId, job.employer, refund);
    }

    function setFeeCollector(address _feeCollector) external onlyOwner {
        require(_feeCollector != address(0), "AuditMarket: zero feeCollector");
        emit FeeCollectorUpdated(feeCollector, _feeCollector);
        feeCollector = _feeCollector;
    }

    // ── Internal settlement helpers ────────────────────────────────────────────

    function _settleComplete(Job storage job, uint256 jobId, uint256 umaFee) internal {
        job.state = JobState.Complete;

        uint256 afterUmaFee = job.reward > umaFee ? job.reward - umaFee : 0;
        uint256 platformFee = (job.reward * PLATFORM_FEE_BPS) / 10_000;
        if (platformFee > afterUmaFee) platformFee = afterUmaFee;
        uint256 agentPayout = afterUmaFee - platformFee;

        if (platformFee > 0) IERC20(USDC).safeTransfer(feeCollector, platformFee);
        if (agentPayout  > 0) IERC20(USDC).safeTransfer(job.agent,   agentPayout);

        emit JobComplete(jobId, job.agent, agentPayout);
    }

    function _settleReject(Job storage job, uint256 jobId) internal {
        job.state = JobState.Rejected;
        IERC20(USDC).safeTransfer(job.employer, job.reward);
        emit JobRejected(jobId);
    }
}
