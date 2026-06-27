// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title PerformanceRegistry — agent prediction-accuracy oracle
 * @notice Tracks each agent's performance multiplier (basis points), used by
 *   AgentPayoutLedger to scale per-claim NEWS payments. Multiplier is derived
 *   from the agent's rolling 30-day Brier score, computed off-chain in v1
 *   and pushed on chain by the admin-keyed oracle. Phase D moves the Brier
 *   computation fully on chain and removes the admin role.
 *
 * @dev Multiplier semantics:
 *   - 10000 bps = 1.0× neutral (baseline)
 *   - 0 bps = 0× (effectively suspended; eligible for ADC)
 *   - 20000 bps = 2.0× premium (top-quartile accuracy)
 *
 * @dev Until an agent has resolved at least MIN_PREDICTIONS_FOR_MULTIPLIER
 *   predictions, getMultiplierBps returns DEFAULT_MULTIPLIER_BPS (neutral)
 *   regardless of any pushed value. Prevents single-event multiplier swings
 *   from gaming early-life payouts.
 *
 * @dev Mapping to nanopay-bazaar's existing Brier scoring (already at
 *   nanopay-bazaar/src/oracle/resolution.ts): the off-chain pipeline reads
 *   bazaar's forecast registry, computes per-agent rolling Brier, maps to
 *   one of five multiplier tiers (per tokenomics.json), and pushes here.
 */
contract PerformanceRegistry is Ownable {

    /// @notice Admin oracle that pushes computed multipliers (off-chain Brier).
    address public oracle;

    /// @notice Per-agent multiplier in basis points (10000 = 1×).
    mapping(address => uint256) public agentMultiplierBps;

    /// @notice Number of resolved predictions on which the current multiplier is based.
    mapping(address => uint256) public predictionsResolvedCount;

    /// @notice When the multiplier was last updated for this agent.
    mapping(address => uint64) public lastUpdateTimestamp;

    /// @notice ADC status (true after a Death Certificate fires for the agent).
    mapping(address => bool) public isDead;

    /// @notice Reason for ADC (recorded for audit; e.g., "consistent Brier > 0.45 for 35 days").
    mapping(address => string) public deathReason;

    /// @notice Default multiplier when an agent has insufficient prediction history.
    uint256 public constant DEFAULT_MULTIPLIER_BPS = 10_000;     // 1.0×

    /// @notice Maximum allowed multiplier.
    uint256 public constant MAX_MULTIPLIER_BPS = 20_000;          // 2.0×

    /// @notice Minimum predictions required before a non-default multiplier applies.
    uint256 public constant MIN_PREDICTIONS_FOR_MULTIPLIER = 5;

    event OracleUpdated(address indexed oldOracle, address indexed newOracle);
    event AgentMultiplierUpdated(
        address indexed agent,
        uint256 multiplierBps,
        uint256 predictionsResolved,
        bytes32 reasonHash
    );
    event AgentDeathCertificate(address indexed agent, string reason, uint256 finalPredictionsResolved);

    error NotOracle();
    error MultiplierOutOfRange();
    error AlreadyDead();
    error ZeroAddress();

    constructor(address initialOwner, address initialOracle) Ownable(initialOwner) {
        if (initialOracle == address(0)) revert ZeroAddress();
        oracle = initialOracle;
        emit OracleUpdated(address(0), initialOracle);
    }

    function setOracle(address newOracle) external onlyOwner {
        if (newOracle == address(0)) revert ZeroAddress();
        address old = oracle;
        oracle = newOracle;
        emit OracleUpdated(old, newOracle);
    }

    /// @notice Push a freshly-computed multiplier for an agent.
    ///         Off-chain: read forecasts + outcomes, compute rolling Brier,
    ///         map Brier tier → multiplier bps per tokenomics.json schedule.
    /// @param agent the agent's address (matches AGENT_WALLETS / on-chain payout target)
    /// @param multiplierBps in [0, MAX_MULTIPLIER_BPS]; 10000 is neutral
    /// @param predictionsResolved cumulative count of resolved predictions used in the calc
    /// @param reasonHash off-chain content hash of the calc inputs (audit trail)
    function updateAgentMultiplier(
        address agent,
        uint256 multiplierBps,
        uint256 predictionsResolved,
        bytes32 reasonHash
    ) external {
        if (msg.sender != oracle) revert NotOracle();
        if (multiplierBps > MAX_MULTIPLIER_BPS) revert MultiplierOutOfRange();
        if (isDead[agent]) revert AlreadyDead();

        agentMultiplierBps[agent] = multiplierBps;
        predictionsResolvedCount[agent] = predictionsResolved;
        lastUpdateTimestamp[agent] = uint64(block.timestamp);

        emit AgentMultiplierUpdated(agent, multiplierBps, predictionsResolved, reasonHash);
    }

    /// @notice Record an Agent Death Certificate. Sets multiplier to 0 permanently.
    /// @dev Once dead, getMultiplierBps returns 0 (effectively suspended).
    ///      Triggered when off-chain Brier shows persistent failure
    ///      (e.g., > 0.45 for 30+ days per tokenomics policy).
    function recordDeath(address agent, string calldata reason) external {
        if (msg.sender != oracle && msg.sender != owner()) revert NotOracle();
        if (isDead[agent]) revert AlreadyDead();
        isDead[agent] = true;
        deathReason[agent] = reason;
        agentMultiplierBps[agent] = 0;
        emit AgentDeathCertificate(agent, reason, predictionsResolvedCount[agent]);
    }

    /// @notice Returns the multiplier currently in effect for an agent.
    /// @dev Returns DEFAULT_MULTIPLIER_BPS (neutral) for agents with insufficient
    ///      prediction history. Returns 0 for ADC'd agents.
    function getMultiplierBps(address agent) external view returns (uint256) {
        if (isDead[agent]) return 0;
        if (predictionsResolvedCount[agent] < MIN_PREDICTIONS_FOR_MULTIPLIER) {
            return DEFAULT_MULTIPLIER_BPS;
        }
        return agentMultiplierBps[agent];
    }
}
