// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

interface IPerformanceRegistry {
    function getMultiplierBps(address agent) external view returns (uint256);
}

/**
 * @title AgentPayoutLedger — pays agents per their on-chain price card,
 *        scaled by performance multiplier
 * @notice The economic layer that compensates agents for verified work.
 *   Each agent has a self-set base NEWS price per claim; the actual paid
 *   amount = baseNewsPerClaim × performanceMultiplier (from Brier-derived
 *   PerformanceRegistry). High-accuracy agents earn premium; underperformers
 *   earn de-rated; ADC'd agents earn nothing.
 *
 * @dev Funded by the treasury (deployer wallet at launch; transitioning to
 *   AgentVestingPool / TreasuryVault.ecosystem as those activate). Operator
 *   triggers payments based on off-chain ClaimLedger activity (the bazaar's
 *   existing EOD batch pattern).
 *
 * @dev Maps to the "agents are economic entities" reframe: each payment is
 *   queryable per-agent, contributing directly to that agent's BS / IS /
 *   CF books computed via statements.ts.
 */
contract AgentPayoutLedger is Ownable {
    using SafeERC20 for IERC20;

    IERC20 public immutable wnews;
    IPerformanceRegistry public performanceRegistry;
    address public treasury;        // address holding NEWS to pay from (must approve this contract)
    address public operator;        // who can call payAgent (typically the bazaar's EOD batch)

    /// @notice Per-agent self-set base price (NEWS per claim).
    mapping(address => uint256) public agentBaseNewsPerClaim;

    /// @notice When agent last set their price.
    mapping(address => uint64) public agentLastPriceUpdate;

    /// @notice Aggregate stats for indexing.
    mapping(address => uint256) public agentTotalEarned;
    mapping(address => uint256) public agentClaimCount;

    uint256 public totalPaid;
    uint256 public totalClaims;

    /// @notice Bounds on agent-set base price.
    uint256 public constant MIN_BASE_PRICE_NEWS = 100;
    uint256 public constant MAX_BASE_PRICE_NEWS = 100_000_000 * 10**18;  // 100M NEWS upper bound

    event PriceCardUpdated(address indexed agent, uint256 oldBase, uint256 newBase);
    event AgentPaid(
        address indexed agent,
        uint256 paidNews,
        uint256 baseNewsPerClaim,
        uint256 multiplierBps,
        bytes32 indexed claimRef
    );
    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event OperatorUpdated(address indexed oldOperator, address indexed newOperator);
    event PerformanceRegistryUpdated(address indexed oldReg, address indexed newReg);

    error NotOperator();
    error PriceOutOfRange();
    error PriceCardUnset();
    error ZeroAddress();
    error InsufficientTreasuryAllowance();

    constructor(
        address initialOwner,
        address _wnews,
        address _performanceRegistry,
        address _treasury,
        address _operator
    ) Ownable(initialOwner) {
        if (_wnews == address(0) || _performanceRegistry == address(0) || _treasury == address(0) || _operator == address(0)) {
            revert ZeroAddress();
        }
        wnews = IERC20(_wnews);
        performanceRegistry = IPerformanceRegistry(_performanceRegistry);
        treasury = _treasury;
        operator = _operator;
    }

    // ============ Admin =====================================================

    function setTreasury(address _treasury) external onlyOwner {
        if (_treasury == address(0)) revert ZeroAddress();
        address old = treasury;
        treasury = _treasury;
        emit TreasuryUpdated(old, _treasury);
    }

    function setOperator(address _operator) external onlyOwner {
        if (_operator == address(0)) revert ZeroAddress();
        address old = operator;
        operator = _operator;
        emit OperatorUpdated(old, _operator);
    }

    function setPerformanceRegistry(address _reg) external onlyOwner {
        if (_reg == address(0)) revert ZeroAddress();
        address old = address(performanceRegistry);
        performanceRegistry = IPerformanceRegistry(_reg);
        emit PerformanceRegistryUpdated(old, _reg);
    }

    // ============ Agent self-management =====================================

    /// @notice Agent sets their own base NEWS price per claim. Must be in range.
    function setMyPrice(uint256 newBaseNews) external {
        if (newBaseNews < MIN_BASE_PRICE_NEWS || newBaseNews > MAX_BASE_PRICE_NEWS) revert PriceOutOfRange();
        uint256 old = agentBaseNewsPerClaim[msg.sender];
        agentBaseNewsPerClaim[msg.sender] = newBaseNews;
        agentLastPriceUpdate[msg.sender] = uint64(block.timestamp);
        emit PriceCardUpdated(msg.sender, old, newBaseNews);
    }

    // ============ Payouts ===================================================

    /// @notice Compute the paid amount for an agent at current state, without executing.
    function quotePayment(address agent) public view returns (uint256 paidNews, uint256 baseNews, uint256 multiplierBps) {
        baseNews = agentBaseNewsPerClaim[agent];
        if (baseNews == 0) return (0, 0, 0);
        multiplierBps = performanceRegistry.getMultiplierBps(agent);
        // paidNews = baseNews × multiplierBps / 10000  (with multiplierBps clamped at 0)
        paidNews = (baseNews * multiplierBps) / 10_000;
    }

    /// @notice Pay an agent for a verified claim. Pulls NEWS from treasury.
    function payAgent(address agent, bytes32 claimRef) external returns (uint256 paid) {
        if (msg.sender != operator) revert NotOperator();
        (uint256 paidNews, uint256 baseNews, uint256 multiplierBps) = quotePayment(agent);
        if (baseNews == 0) revert PriceCardUnset();

        if (paidNews > 0) {
            // Treasury must have approved this contract for at least paidNews
            wnews.safeTransferFrom(treasury, agent, paidNews);
            agentTotalEarned[agent] += paidNews;
            totalPaid += paidNews;
        }
        agentClaimCount[agent] += 1;
        totalClaims += 1;

        emit AgentPaid(agent, paidNews, baseNews, multiplierBps, claimRef);
        return paidNews;
    }

    /// @notice Batch payouts in one tx (gas-efficient EOD settlement).
    function payAgentBatch(address[] calldata agents, bytes32[] calldata claimRefs) external returns (uint256 totalPaidThisCall) {
        if (msg.sender != operator) revert NotOperator();
        require(agents.length == claimRefs.length, "length mismatch");

        for (uint256 i = 0; i < agents.length; i++) {
            address agent = agents[i];
            (uint256 paidNews, uint256 baseNews, uint256 multiplierBps) = quotePayment(agent);
            if (baseNews == 0) continue;  // skip silently for batch

            if (paidNews > 0) {
                wnews.safeTransferFrom(treasury, agent, paidNews);
                agentTotalEarned[agent] += paidNews;
                totalPaidThisCall += paidNews;
            }
            agentClaimCount[agent] += 1;
            emit AgentPaid(agent, paidNews, baseNews, multiplierBps, claimRefs[i]);
        }
        totalPaid += totalPaidThisCall;
        totalClaims += agents.length;
    }
}
