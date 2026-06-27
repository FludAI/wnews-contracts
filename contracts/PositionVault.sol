// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import "./PositionToken.sol";

interface IWNEWS {
    function burnFromVault(uint256 amount, bytes32 positionId) external;
    function transfer(address to, uint256 amount) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

/**
 * @title PositionVault — USDC escrow + NEWS reserve custody, per position
 * @notice Holds the USDC stake (escrow) and NEWS reserve for every position
 *   minted by PositionFactory. Pays agents from the reserve as work is done.
 *   On oracle-driven resolution, pays USDC to the position-token owner and
 *   burns the unspent NEWS reserve, subject to a per-epoch rate limit.
 *
 * @dev Key authorities:
 *   - factory: opens positions, calls payAgent on agent claims
 *   - resolver: calls resolve() — the ONLY way a status changes
 *   - users: have NO direct authority. They can transfer their position
 *     token (ERC-721) on the secondary market but cannot trigger a burn.
 *
 * @dev Burn rate-limiting:
 *   - Cap = `burnLimitBps / 10000` of WNEWS.totalSupply() per epoch (24h)
 *   - Excess burns queue in `pendingBurn`; `drainPendingBurn()` processes
 *     them across subsequent epochs (anyone can call to advance the queue)
 */
contract PositionVault is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // --- immutable refs ---
    IWNEWS public immutable wnews;
    IERC20 public immutable usdc;
    PositionToken public immutable positionToken;

    // --- gated authorities ---
    address public factory;
    address public resolver;

    // --- per-position state ---
    struct PositionState {
        uint256 stakedUsdc;            // amount escrowed at open
        uint256 reserveNewsTotal;      // initial NEWS allocation
        uint256 reserveNewsRemaining;  // decremented as agents are paid
        uint64 openedAt;
        bool exists;
    }
    /// @notice tokenId → state
    mapping(uint256 => PositionState) public positions;

    // --- burn rate limit ---
    /// @notice Burn cap as basis points of WNEWS.totalSupply per epoch. 100 = 1%.
    uint16 public burnLimitBps = 100;
    /// @notice Epoch length (seconds). Default 24h.
    uint64 public epochSeconds = 1 days;

    /// @notice Current epoch (block.timestamp / epochSeconds, snapshotted).
    uint64 public currentEpoch;
    /// @notice NEWS already burned in `currentEpoch`.
    uint256 public burnedThisEpoch;
    /// @notice NEWS queued for future burn across subsequent epochs.
    uint256 public pendingBurn;

    // --- treasury ---
    /// @notice USDC held from losing positions, available to fund winning payouts
    ///         beyond a single position's own stake (pari-mutuel pooling).
    uint256 public treasuryUsdc;

    // --- events ---
    event FactoryUpdated(address indexed oldFactory, address indexed newFactory);
    event ResolverUpdated(address indexed oldResolver, address indexed newResolver);
    event PositionOpened(uint256 indexed tokenId, uint256 stakedUsdc, uint256 reserveNews);
    event AgentPaid(uint256 indexed tokenId, address indexed agent, uint256 amount);
    event PositionResolved(
        uint256 indexed tokenId,
        PositionToken.Status outcome,
        address indexed payee,
        uint256 payoutUsdc,
        uint256 newsBurnedNow,
        uint256 newsQueuedForBurn
    );
    event PendingBurnDrained(uint256 amount, uint256 remaining);
    event BurnLimitUpdated(uint16 newBps);

    // --- errors ---
    error OnlyFactory();
    error OnlyResolver();
    error ZeroAddress();
    error PositionNotFound();
    error PositionAlreadyExists();
    error InsufficientReserve();
    error InsufficientUsdcForPayout();
    error PositionNotActive();
    error InvalidOutcome();
    error InvalidBps();

    constructor(
        address initialOwner,
        address _wnews,
        address _usdc,
        address _positionToken
    ) Ownable(initialOwner) {
        if (_wnews == address(0) || _usdc == address(0) || _positionToken == address(0)) {
            revert ZeroAddress();
        }
        wnews = IWNEWS(_wnews);
        usdc = IERC20(_usdc);
        positionToken = PositionToken(_positionToken);
        currentEpoch = uint64(block.timestamp / epochSeconds);
    }

    // ============ Admin =====================================================

    function setFactory(address _factory) external onlyOwner {
        if (_factory == address(0)) revert ZeroAddress();
        address old = factory;
        factory = _factory;
        emit FactoryUpdated(old, _factory);
    }

    function setResolver(address _resolver) external onlyOwner {
        if (_resolver == address(0)) revert ZeroAddress();
        address old = resolver;
        resolver = _resolver;
        emit ResolverUpdated(old, _resolver);
    }

    function setBurnLimitBps(uint16 _bps) external onlyOwner {
        if (_bps > 10_000) revert InvalidBps();
        burnLimitBps = _bps;
        emit BurnLimitUpdated(_bps);
    }

    // ============ Factory-gated =============================================

    /// @notice Called by factory at position open. Records escrow + reserve.
    /// @dev    USDC must be transferred to this contract before this call
    ///         (factory pulls from opener via transferFrom, then forwards).
    /// @dev    NEWS reserve must be minted to this contract by WNEWS.factoryMint
    ///         before this call.
    function openPosition(
        uint256 tokenId,
        uint256 stakedUsdc,
        uint256 reserveNews
    ) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (positions[tokenId].exists) revert PositionAlreadyExists();

        positions[tokenId] = PositionState({
            stakedUsdc: stakedUsdc,
            reserveNewsTotal: reserveNews,
            reserveNewsRemaining: reserveNews,
            openedAt: uint64(block.timestamp),
            exists: true
        });

        emit PositionOpened(tokenId, stakedUsdc, reserveNews);
    }

    /// @notice Called by factory when an agent earns NEWS for work on this position.
    /// @dev    Decrements remaining reserve; transfers NEWS to the agent.
    function payAgent(uint256 tokenId, address agent, uint256 amount)
        external
        nonReentrant
    {
        if (msg.sender != factory) revert OnlyFactory();
        PositionState storage p = positions[tokenId];
        if (!p.exists) revert PositionNotFound();
        if (positionToken.statusOf(tokenId) != PositionToken.Status.ACTIVE) revert PositionNotActive();
        if (amount > p.reserveNewsRemaining) revert InsufficientReserve();

        p.reserveNewsRemaining -= amount;
        // Vault custody → agent
        if (!wnews.transfer(agent, amount)) revert InsufficientReserve();

        emit AgentPaid(tokenId, agent, amount);
    }

    // ============ Resolver-gated ============================================

    /// @notice Called by resolver to settle a position. Pays USDC to the
    ///         position-token owner (or treasury, depending on outcome) and
    ///         burns the unspent NEWS reserve subject to rate limit.
    /// @param  outcome must be one of: RESOLVED_WIN, RESOLVED_LOSS,
    ///         RESOLVED_VOID, EXPIRED. ACTIVE is not a valid resolution.
    /// @param  payoutUsdc is the gross USDC the position owner receives.
    ///         For WIN: typically stake + winnings (must be <= vault's USDC balance).
    ///         For LOSS: typically 0 (treasury keeps the stake).
    ///         For VOID/EXPIRED: typically refund of stake.
    function resolve(
        uint256 tokenId,
        PositionToken.Status outcome,
        uint256 payoutUsdc
    ) external nonReentrant {
        if (msg.sender != resolver) revert OnlyResolver();
        if (outcome == PositionToken.Status.ACTIVE) revert InvalidOutcome();

        PositionState storage p = positions[tokenId];
        if (!p.exists) revert PositionNotFound();
        if (positionToken.statusOf(tokenId) != PositionToken.Status.ACTIVE) revert PositionNotActive();

        address payee = positionToken.ownerOf(tokenId);

        // --- USDC settlement ---
        if (payoutUsdc > 0) {
            if (usdc.balanceOf(address(this)) < payoutUsdc) revert InsufficientUsdcForPayout();
            usdc.safeTransfer(payee, payoutUsdc);
        }
        // Whatever's left of this position's USDC stake (after payout) flows to treasury
        if (p.stakedUsdc > payoutUsdc) {
            unchecked { treasuryUsdc += (p.stakedUsdc - payoutUsdc); }
        }
        // (If payoutUsdc > stakedUsdc, the extra was funded from the global vault USDC pool —
        //  the surplus is implicitly drawn from prior LOSS contributions. We don't deduct
        //  treasury here; payouts above stake are funded by overall vault liquidity. v1.)

        // --- NEWS burn (rate-limited) ---
        uint256 reserveLeft = p.reserveNewsRemaining;
        p.reserveNewsRemaining = 0;
        (uint256 burnedNow, uint256 queued) = _burnRateLimited(reserveLeft, bytes32(tokenId));

        // --- Token status transition ---
        positionToken.setStatus(tokenId, outcome);

        emit PositionResolved(tokenId, outcome, payee, payoutUsdc, burnedNow, queued);
    }

    // ============ Burn rate limit ===========================================

    /// @notice Anyone can call this to drain queued burns up to the current
    ///         epoch's remaining capacity. Helpful for keeping the queue moving.
    function drainPendingBurn() external returns (uint256 drained) {
        _rolloverEpoch();
        if (pendingBurn == 0) return 0;
        uint256 cap = _epochCapRemaining();
        drained = pendingBurn < cap ? pendingBurn : cap;
        if (drained > 0) {
            pendingBurn -= drained;
            burnedThisEpoch += drained;
            wnews.burnFromVault(drained, bytes32(0));
            emit PendingBurnDrained(drained, pendingBurn);
        }
    }

    /// @dev Burns up to the epoch cap; queues excess in pendingBurn.
    function _burnRateLimited(uint256 amount, bytes32 positionId)
        internal
        returns (uint256 burnedNow, uint256 queued)
    {
        if (amount == 0) return (0, 0);
        _rolloverEpoch();
        uint256 cap = _epochCapRemaining();
        if (amount <= cap) {
            burnedNow = amount;
            burnedThisEpoch += amount;
            wnews.burnFromVault(amount, positionId);
        } else {
            burnedNow = cap;
            queued = amount - cap;
            if (cap > 0) {
                burnedThisEpoch += cap;
                wnews.burnFromVault(cap, positionId);
            }
            pendingBurn += queued;
        }
    }

    function _rolloverEpoch() internal {
        uint64 nowEpoch = uint64(block.timestamp / epochSeconds);
        if (nowEpoch != currentEpoch) {
            currentEpoch = nowEpoch;
            burnedThisEpoch = 0;
        }
    }

    function _epochCapRemaining() internal view returns (uint256) {
        // Cap is computed off WNEWS.totalSupply at call time so it scales with
        // the live supply rather than a snapshot.
        // Read totalSupply via the IWNEWS-extended interface (we use balanceOf for cheap proxy).
        // We don't have totalSupply on IWNEWS here; expand the interface inline:
        uint256 supply = _wnewsTotalSupply();
        uint256 cap = (supply * burnLimitBps) / 10_000;
        if (burnedThisEpoch >= cap) return 0;
        return cap - burnedThisEpoch;
    }

    function _wnewsTotalSupply() internal view returns (uint256) {
        // Inline call — avoids extending IWNEWS just for this.
        (bool ok, bytes memory data) = address(wnews).staticcall(abi.encodeWithSignature("totalSupply()"));
        require(ok && data.length >= 32, "wnews supply read failed");
        return abi.decode(data, (uint256));
    }

    // ============ Views =====================================================

    function positionInfo(uint256 tokenId)
        external
        view
        returns (
            uint256 stakedUsdc,
            uint256 reserveNewsTotal,
            uint256 reserveNewsRemaining,
            uint64 openedAt,
            PositionToken.Status status
        )
    {
        PositionState storage p = positions[tokenId];
        if (!p.exists) revert PositionNotFound();
        return (
            p.stakedUsdc,
            p.reserveNewsTotal,
            p.reserveNewsRemaining,
            p.openedAt,
            positionToken.statusOf(tokenId)
        );
    }

    function epochCapRemaining() external view returns (uint256) {
        return _epochCapRemaining();
    }
}
