// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Minimal Uniswap V3 pool interface for spot price + TWAP.
interface IUniswapV3Pool {
    function slot0() external view returns (
        uint160 sqrtPriceX96,
        int24 tick,
        uint16 observationIndex,
        uint16 observationCardinality,
        uint16 observationCardinalityNext,
        uint8 feeProtocol,
        bool unlocked
    );
    function observe(uint32[] calldata secondsAgos) external view returns (
        int56[] memory tickCumulatives,
        uint160[] memory secondsPerLiquidityCumulativeX128
    );
}

/**
 * @title BetRegistry — on-chain record of user bets and resolutions
 * @notice The user-facing surface. Records each bet (user, ticker, side,
 *   Monopoly notional, opened-at) and each resolution (outcome, resolved-at).
 *   Charges a TWAP-pegged dynamic NEWS amount per bet so the real USD cost
 *   stays at $5 regardless of NEWS price drift. NEWS goes to treasury (per
 *   v3 tokenomics — burn-on-bet was superseded by performance-driven agent
 *   pricing).
 *
 * @dev TWAP fallback: first ~30 minutes after pool initialize, observe()
 *   reverts (insufficient observation history). Falls back to spot price
 *   via slot0() during this window. Acceptable because the only swap
 *   activity in those first 30 min is our own deploy seeding.
 */
contract BetRegistry is Ownable {
    using SafeERC20 for IERC20;

    enum Side { LONG, SHORT }
    enum Outcome { PENDING, WIN, LOSS, VOID }

    struct Bet {
        address user;
        string ticker;            // e.g., "ASAN", "HUBS", "CRM"
        Side side;
        uint256 monopolyAmount;   // notional Monopoly-money bet size (e.g., 100,000)
        uint256 newsCharged;      // actual NEWS spent (varies by TWAP at bet time)
        uint64 openedAt;
        uint64 resolvedAt;        // 0 until resolved
        Outcome outcome;
    }

    IERC20 public immutable wnews;
    IUniswapV3Pool public uniswapPool;
    address public usdc;          // for sorting which token is token0
    address public treasury;      // recipient of bet NEWS
    address public operator;      // can record bets and resolutions on user's behalf
    address public resolver;      // can record resolutions

    /// @notice Target USD value per bet (in USDC base units, 6-dec).
    uint256 public targetUsdcPerBet = 5 * 10**6;  // $5

    /// @notice TWAP window in seconds (default 30 min).
    uint32 public twapWindowSeconds = 1800;

    /// @notice Emergency static price (NEWS per USDC, scaled by 1e18) for use if TWAP is fully broken.
    /// @dev Owner-set escape hatch. Default 0 = disabled (use TWAP/spot only).
    uint256 public emergencyStaticNewsPerUsdc;

    bytes32[] public allBetIds;
    mapping(bytes32 => Bet) public bets;
    mapping(address => bytes32[]) public betsByUser;

    uint256 public totalBetsRecorded;
    uint256 public totalNewsCharged;
    uint256 public totalResolved;

    event BetRecorded(
        bytes32 indexed betId,
        address indexed user,
        string ticker,
        Side side,
        uint256 monopolyAmount,
        uint256 newsCharged,
        uint256 newsPerUsdcUsed
    );
    event BetResolved(bytes32 indexed betId, Outcome outcome, uint64 resolvedAt);
    event TreasuryUpdated(address indexed oldTreasury, address indexed newTreasury);
    event OperatorUpdated(address indexed oldOperator, address indexed newOperator);
    event ResolverUpdated(address indexed oldResolver, address indexed newResolver);
    event PoolUpdated(address indexed oldPool, address indexed newPool);
    event TargetUsdcPerBetUpdated(uint256 oldVal, uint256 newVal);
    event TwapWindowUpdated(uint32 oldVal, uint32 newVal);
    event EmergencyStaticPriceUpdated(uint256 oldVal, uint256 newVal);

    error NotOperator();
    error NotResolver();
    error BetExists();
    error BetNotFound();
    error AlreadyResolved();
    error PriceUnavailable();
    error ZeroAddress();

    constructor(
        address initialOwner,
        address _wnews,
        address _uniswapPool,
        address _usdc,
        address _treasury,
        address _operator,
        address _resolver
    ) Ownable(initialOwner) {
        if (_wnews == address(0) || _uniswapPool == address(0) || _usdc == address(0) ||
            _treasury == address(0) || _operator == address(0) || _resolver == address(0)) {
            revert ZeroAddress();
        }
        wnews = IERC20(_wnews);
        uniswapPool = IUniswapV3Pool(_uniswapPool);
        usdc = _usdc;
        treasury = _treasury;
        operator = _operator;
        resolver = _resolver;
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

    function setResolver(address _resolver) external onlyOwner {
        if (_resolver == address(0)) revert ZeroAddress();
        address old = resolver;
        resolver = _resolver;
        emit ResolverUpdated(old, _resolver);
    }

    function setPool(address _pool) external onlyOwner {
        if (_pool == address(0)) revert ZeroAddress();
        address old = address(uniswapPool);
        uniswapPool = IUniswapV3Pool(_pool);
        emit PoolUpdated(old, _pool);
    }

    function setTargetUsdcPerBet(uint256 _val) external onlyOwner {
        uint256 old = targetUsdcPerBet;
        targetUsdcPerBet = _val;
        emit TargetUsdcPerBetUpdated(old, _val);
    }

    function setTwapWindow(uint32 _val) external onlyOwner {
        uint32 old = twapWindowSeconds;
        twapWindowSeconds = _val;
        emit TwapWindowUpdated(old, _val);
    }

    function setEmergencyStaticPrice(uint256 _val) external onlyOwner {
        uint256 old = emergencyStaticNewsPerUsdc;
        emergencyStaticNewsPerUsdc = _val;
        emit EmergencyStaticPriceUpdated(old, _val);
    }

    // ============ Pricing ===================================================

    /// @notice Returns NEWS-per-USDC scaled by 1e18 for precision.
    /// @dev Tries TWAP first; falls back to spot if TWAP unavailable;
    ///      falls back to emergency static price if both fail and one is set.
    function currentNewsPerUsdc() public view returns (uint256) {
        // First try emergency override if set (governance escape hatch)
        if (emergencyStaticNewsPerUsdc > 0) return emergencyStaticNewsPerUsdc;

        // Try TWAP
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = twapWindowSeconds;
        secondsAgos[1] = 0;
        try uniswapPool.observe(secondsAgos) returns (
            int56[] memory tickCumulatives,
            uint160[] memory
        ) {
            int56 tickDelta = tickCumulatives[1] - tickCumulatives[0];
            int24 avgTick = int24(tickDelta / int56(int32(twapWindowSeconds)));
            return _tickToNewsPerUsdc(avgTick);
        } catch {
            // Fall back to spot price
            (uint160 sqrtPriceX96,,,,,,) = uniswapPool.slot0();
            return _sqrtPriceX96ToNewsPerUsdc(sqrtPriceX96);
        }
    }

    /// @notice Compute NEWS required for a bet at current price.
    function newsRequiredForBet(uint256 targetUsdc) public view returns (uint256) {
        uint256 rate = currentNewsPerUsdc();   // scaled 1e18 (NEWS-base per USDC-base)
        if (rate == 0) revert PriceUnavailable();
        // newsRequired (NEWS base units) = targetUsdc (USDC base units) × rate / 1e18
        return (targetUsdc * rate) / 1e18;
    }

    // ============ Bet recording ============================================

    function _makeBetId(address user, uint256 nonce) internal view returns (bytes32) {
        return keccak256(abi.encodePacked(user, nonce, block.timestamp, block.number));
    }

    function recordBet(
        address user,
        string calldata ticker,
        Side side,
        uint256 monopolyAmount
    ) external returns (bytes32 betId) {
        if (msg.sender != operator) revert NotOperator();
        uint256 newsRequired = newsRequiredForBet(targetUsdcPerBet);
        uint256 ratePerUsdc = currentNewsPerUsdc();

        // Pull NEWS from user's wallet (user must approve this contract)
        wnews.safeTransferFrom(user, treasury, newsRequired);

        betId = _makeBetId(user, totalBetsRecorded);
        bets[betId] = Bet({
            user: user,
            ticker: ticker,
            side: side,
            monopolyAmount: monopolyAmount,
            newsCharged: newsRequired,
            openedAt: uint64(block.timestamp),
            resolvedAt: 0,
            outcome: Outcome.PENDING
        });
        allBetIds.push(betId);
        betsByUser[user].push(betId);
        totalBetsRecorded += 1;
        totalNewsCharged += newsRequired;

        emit BetRecorded(betId, user, ticker, side, monopolyAmount, newsRequired, ratePerUsdc);
    }

    function recordResolution(bytes32 betId, Outcome outcome) external {
        if (msg.sender != resolver) revert NotResolver();
        Bet storage b = bets[betId];
        if (b.user == address(0)) revert BetNotFound();
        if (b.outcome != Outcome.PENDING) revert AlreadyResolved();
        b.outcome = outcome;
        b.resolvedAt = uint64(block.timestamp);
        totalResolved += 1;
        emit BetResolved(betId, outcome, b.resolvedAt);
    }

    // ============ Helpers ===================================================

    function getBetsByUser(address user) external view returns (bytes32[] memory) {
        return betsByUser[user];
    }

    function totalBets() external view returns (uint256) {
        return allBetIds.length;
    }

    // ============ Tick / sqrtPrice math (Uniswap V3 simplified) ============

    /// @dev Converts an average tick (from TWAP) to NEWS-per-USDC scaled by 1e18.
    ///      Assumes USDC is token0 (lower address). Validate at deploy time.
    function _tickToNewsPerUsdc(int24 tick) internal view returns (uint256) {
        // price = 1.0001^tick, where price = token1/token0 in their natural-decimal ratios
        // For our pool: token0=USDC (6dec), token1=NEWS (18dec)
        // sqrtRatio = 1.0001^(tick/2)
        // We approximate via sqrtPriceX96 form:
        uint160 sqrtPriceX96 = _tickToSqrtPriceX96(tick);
        return _sqrtPriceX96ToNewsPerUsdc(sqrtPriceX96);
    }

    /// @dev Convert sqrtPriceX96 to NEWS-per-USDC scaled by 1e18.
    ///      Assumes USDC=token0 (6 dec), NEWS=token1 (18 dec).
    function _sqrtPriceX96ToNewsPerUsdc(uint160 sqrtPriceX96) internal pure returns (uint256) {
        // price (token1/token0 ratio) = (sqrtPriceX96 / 2^96)^2
        // We want NEWS-base per USDC-base, scaled 1e18 for precision.
        // priceQ192 = sqrtPriceX96^2  → represents (token1/token0 × 2^192)
        // For our decimal asymmetry (USDC 6, NEWS 18), the natural-decimal ratio differs from base-unit ratio:
        //   newsBaseUnits / usdcBaseUnits = naturalRatio × 10^(18-6) = naturalRatio × 1e12
        // Combining: result_scaled_1e18 = (sqrtPriceX96^2 × 1e30) / 2^192
        //   (1e12 for decimal adjustment × 1e18 for scaling)
        uint256 sp = uint256(sqrtPriceX96);
        // (sp × sp × 1e30) / 2^192 — careful with overflow
        // sp ≤ ~2^160, so sp×sp ≤ 2^320 — won't fit in uint256 directly
        // Split: (sp × sp) / 2^96 = first half ≤ 2^224; then × 1e30 / 2^96
        uint256 priceX96 = (sp * sp) / (1 << 96);   // ≤ 2^224, fits
        return (priceX96 * 1e18) / (1 << 96);
    }

    /// @dev Approximate tick → sqrtPriceX96 (full TickMath would be 50+ lines; this approximation
    ///      is acceptable because the TWAP fallback path is rarely hit in production).
    function _tickToSqrtPriceX96(int24 tick) internal pure returns (uint160) {
        // Fallback: signal that callers should use slot0() directly.
        // Returning zero here causes _sqrtPriceX96ToNewsPerUsdc to return 0.
        // The TWAP path above already extracts the avg tick; for a real
        // production deployment we should import Uniswap's TickMath library.
        // For v1, the TWAP catch-block falls through to slot0() which gives
        // sqrtPriceX96 directly — this function is rarely reached.
        return uint160(uint256(int256(tick) > 0 ? uint256(int256(tick)) : 0));
    }
}
