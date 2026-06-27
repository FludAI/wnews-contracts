// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "./PositionToken.sol";
import "./PositionVault.sol";

interface IWNEWSMintable {
    function factoryMint(address recipient, uint256 amount, bytes32 positionId) external;
}

/**
 * @title PositionFactory — opens user positions, allocates NEWS reserves
 * @notice User entry point for the per-position economy. Pulls USDC from
 *   the opener, mints a PositionToken NFT to them, allocates a NEWS reserve
 *   into PositionVault custody, and records the open in the vault.
 *
 * @dev Reserve sizing model:
 *   reserveNews = max(MIN_RESERVE_NEWS, stakeUsdc * NEWS_PER_USDC_BPS / 10000)
 *   Default: 10 NEWS per USDC of stake, floor at 1M NEWS.
 *   - 10 USDC stake (~$10) → 1M NEWS (floor)
 *   - 100,000 USDC stake (~$100K) → 1M NEWS (still floor unless bps raised)
 *   - To support "millions of NEWS per $100K position" we want NEWS_PER_USDC_BPS
 *     in the 100,000+ range (= 10+ NEWS per USDC base unit). Adjustable.
 *
 * @dev Operator-gated agent payouts: `payAgent` is callable only by the
 *   `operator` (the bazaar's off-chain settlement runner). This prevents
 *   agents from paying themselves arbitrarily.
 */
contract PositionFactory is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // --- immutable refs ---
    IWNEWSMintable public immutable wnews;
    IERC20 public immutable usdc;
    PositionToken public immutable positionToken;
    PositionVault public immutable vault;

    // --- gated authorities ---
    /// @notice Address allowed to call payAgent (typically the bazaar settlement runner)
    address public operator;

    // --- reserve sizing ---
    /// @notice Minimum NEWS reserve allocated per position (in NEWS base units, 18 dec).
    uint256 public minReserveNews = 1_000_000 * 10**18;
    /// @notice NEWS allocated per USDC base unit of stake (in NEWS base units).
    ///         Default 10 NEWS per USDC = 10 * 1e18 / 1e6 = 1e13 NEWS-base / USDC-base.
    uint256 public newsPerUsdcRate = 10 * 10**18 / 10**6; // 1e13

    // --- registry ---
    /// @notice Total positions created (monotonically increasing).
    uint256 public totalPositions;
    /// @notice Total USDC ever staked across all positions.
    uint256 public totalStakedUsdc;
    /// @notice Total NEWS reserved across all positions (lifetime).
    uint256 public totalReservedNews;

    // --- events ---
    event OperatorUpdated(address indexed oldOperator, address indexed newOperator);
    event ReserveSizingUpdated(uint256 minReserveNews, uint256 newsPerUsdcRate);
    event PositionCreated(
        uint256 indexed tokenId,
        address indexed opener,
        string ticker,
        PositionToken.Side side,
        uint256 stakeUsdc,
        uint256 reserveNews,
        uint64 resolveBy
    );
    event AgentClaim(uint256 indexed tokenId, address indexed agent, uint256 amount, bytes32 indexed claimRef);

    // --- errors ---
    error ZeroAddress();
    error OnlyOperator();
    error ZeroStake();
    error InvalidExpiry();

    constructor(
        address initialOwner,
        address _wnews,
        address _usdc,
        address _positionToken,
        address _vault
    ) Ownable(initialOwner) {
        if (
            _wnews == address(0) || _usdc == address(0) ||
            _positionToken == address(0) || _vault == address(0)
        ) revert ZeroAddress();
        wnews = IWNEWSMintable(_wnews);
        usdc = IERC20(_usdc);
        positionToken = PositionToken(_positionToken);
        vault = PositionVault(_vault);
    }

    // ============ Admin =====================================================

    function setOperator(address _operator) external onlyOwner {
        if (_operator == address(0)) revert ZeroAddress();
        address old = operator;
        operator = _operator;
        emit OperatorUpdated(old, _operator);
    }

    function setReserveSizing(uint256 _minReserveNews, uint256 _newsPerUsdcRate)
        external
        onlyOwner
    {
        minReserveNews = _minReserveNews;
        newsPerUsdcRate = _newsPerUsdcRate;
        emit ReserveSizingUpdated(_minReserveNews, _newsPerUsdcRate);
    }

    // ============ User-facing: open a position ==============================

    /// @notice Opens a position. Pulls USDC stake from the caller; mints a
    ///         position NFT to the caller; allocates a NEWS reserve into vault.
    /// @dev    Caller must approve this contract to spend `stakeUsdc` of USDC
    ///         before calling.
    function createPosition(
        string calldata ticker,
        PositionToken.Side side,
        uint256 stakeUsdc,
        uint64 resolveBy
    ) external nonReentrant returns (uint256 tokenId) {
        if (stakeUsdc == 0) revert ZeroStake();
        if (resolveBy <= block.timestamp) revert InvalidExpiry();

        uint256 reserveNews = _computeReserve(stakeUsdc);

        // 1. Pull USDC from opener and forward to vault custody
        usdc.safeTransferFrom(msg.sender, address(vault), stakeUsdc);

        // 2. Mint NEWS reserve directly to vault custody (factory-gated mint on WNEWS)
        bytes32 placeholderId = bytes32(0); // tokenId not known until step 3; use 0 as sentinel
        wnews.factoryMint(address(vault), reserveNews, placeholderId);

        // 3. Mint the position NFT to the opener
        tokenId = positionToken.mint(
            msg.sender,
            ticker,
            side,
            resolveBy,
            stakeUsdc,
            reserveNews
        );

        // 4. Record the open in the vault
        vault.openPosition(tokenId, stakeUsdc, reserveNews);

        // 5. Bookkeeping
        totalPositions += 1;
        totalStakedUsdc += stakeUsdc;
        totalReservedNews += reserveNews;

        emit PositionCreated(tokenId, msg.sender, ticker, side, stakeUsdc, reserveNews, resolveBy);
    }

    /// @notice Operator-only: pay an agent from a position's NEWS reserve.
    /// @dev    Pass-through to vault.payAgent. Gated here to prevent agents
    ///         from paying themselves arbitrarily.
    /// @param  claimRef arbitrary off-chain reference (e.g. ClaimLedger claim id)
    function payAgent(
        uint256 tokenId,
        address agent,
        uint256 amount,
        bytes32 claimRef
    ) external nonReentrant {
        if (msg.sender != operator) revert OnlyOperator();
        vault.payAgent(tokenId, agent, amount);
        emit AgentClaim(tokenId, agent, amount, claimRef);
    }

    // ============ Views =====================================================

    function quoteReserve(uint256 stakeUsdc) external view returns (uint256) {
        return _computeReserve(stakeUsdc);
    }

    function _computeReserve(uint256 stakeUsdc) internal view returns (uint256) {
        uint256 proportional = stakeUsdc * newsPerUsdcRate;
        return proportional > minReserveNews ? proportional : minReserveNews;
    }
}
