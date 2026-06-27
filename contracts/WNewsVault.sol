// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/**
 * @notice Interface for wNEWS token minting
 */
interface IWNEWS {
    function settlementMint(address recipient, uint256 amount, bytes32 sessionId) external;
}

/**
 * @title WNewsVault
 * @notice NTC settlement layer — mints wNEWS to users based on verified
 *   platform activity. Accepts USDC (6-decimal native Base USDC) as input
 *   and issues wNEWS at a fixed, on-chain-readable rate.
 *
 * Rate design (aligns with Uniswap V3 initial price so mint and market price agree):
 *   wnewsPerUsdcBase = 1e16  →  1 USDC (1e6 base units) mints 1e22 wNEWS base units = 10,000 wNEWS
 *   → 1 wNEWS = $0.0001
 *
 * Flow:
 * 1. Off-chain attestation/session accumulates USDC credits owed to a user
 * 2. Settler contract calls processSettlement(sessionId, user, usdcAmount)
 * 3. USDC transferred to this vault, wNEWS minted to user
 */
contract WNewsVault is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IWNEWS public wnewsToken;
    IERC20 public usdc;
    address public settler;

    /// @notice Base rate: wNEWS base units minted per 1 USDC base unit
    /// at totalWnewsDistributed = 0. Default 1e16 → 10,000 wNEWS per 1 USDC
    /// → 1 wNEWS = $0.0001 at launch. USDC is 6-decimal, wNEWS is 18-decimal,
    /// so this constant packs both the $ conversion and the decimal rescale.
    uint256 public baseRate = 1e16;

    /// @notice Curve parameter: the vault-minted supply at which the rate
    /// has halved (price has doubled). Default 10M wNEWS — the same amount
    /// minted initially to the owner for liquidity seeding. After this much
    /// has been distributed via the vault, 1 USDC mints 5,000 wNEWS instead
    /// of 10,000 (1 wNEWS = $0.0002).
    ///
    /// Rate formula (smooth bonding curve):
    ///   rate(d) = baseRate * scaleSupply / (scaleSupply + d)
    /// where d = totalWnewsDistributed (vault-minted wNEWS in 18-dec units).
    ///
    /// Monotonically decreasing. At d = scaleSupply:  rate = baseRate / 2.
    /// At d = 9 * scaleSupply (90M wNEWS):            rate = baseRate / 10.
    /// At d = 89 * scaleSupply (890M, above cap):     rate = baseRate / 90.
    /// Effectively asymptotic — price discovery stays continuous.
    uint256 public scaleSupply = 10_000_000 * 10**18;

    uint256 public totalUsdcSettled;
    uint256 public totalWnewsDistributed;

    mapping(bytes32 => Settlement) public settlements;

    struct Settlement {
        address user;
        uint256 usdcAmount;
        uint256 wnewsAmount;
        uint256 timestamp;
        bool processed;
    }

    event SettlementProcessed(bytes32 indexed sessionId, address indexed user, uint256 usdcAmount, uint256 wnewsAmount, uint256 rateAtSettlement);
    event SettlerUpdated(address indexed oldSettler, address indexed newSettler);
    event BaseRateUpdated(uint256 oldRate, uint256 newRate);
    event ScaleSupplyUpdated(uint256 oldScale, uint256 newScale);
    event TreasuryWithdrawal(address indexed token, address indexed to, uint256 amount);

    error OnlySettler();
    error SessionAlreadySettled();
    error ZeroAmount();
    error ZeroAddress();

    constructor(address _wnewsToken, address _usdc, address _owner) Ownable(_owner) {
        if (_wnewsToken == address(0) || _usdc == address(0)) revert ZeroAddress();
        wnewsToken = IWNEWS(_wnewsToken);
        usdc = IERC20(_usdc);
    }

    /// @notice Current mint rate in wNEWS-base-units per USDC-base-unit.
    /// Readable from any explorer (BaseScan, block explorers, frontends) so
    /// the bonding curve is transparent to holders.
    ///   rate(d) = baseRate * scaleSupply / (scaleSupply + d)
    function currentRate() public view returns (uint256) {
        return (baseRate * scaleSupply) / (scaleSupply + totalWnewsDistributed);
    }

    function processSettlement(bytes32 sessionId, address user, uint256 usdcAmount) external nonReentrant {
        if (msg.sender != settler && msg.sender != owner()) revert OnlySettler();
        if (usdcAmount == 0) revert ZeroAmount();
        if (user == address(0)) revert ZeroAddress();
        if (settlements[sessionId].processed) revert SessionAlreadySettled();

        uint256 rate = currentRate();
        uint256 wnewsAmount = usdcAmount * rate;

        settlements[sessionId] = Settlement({
            user: user,
            usdcAmount: usdcAmount,
            wnewsAmount: wnewsAmount,
            timestamp: block.timestamp,
            processed: true
        });
        totalUsdcSettled += usdcAmount;
        totalWnewsDistributed += wnewsAmount;

        usdc.safeTransferFrom(msg.sender, address(this), usdcAmount);
        wnewsToken.settlementMint(user, wnewsAmount, sessionId);

        emit SettlementProcessed(sessionId, user, usdcAmount, wnewsAmount, rate);
    }

    function batchProcessSettlement(
        bytes32[] calldata sessionIds,
        address[] calldata users,
        uint256[] calldata amounts
    ) external nonReentrant {
        require(sessionIds.length == users.length && users.length == amounts.length, "Array length mismatch");
        for (uint256 i = 0; i < sessionIds.length; i++) {
            _processSettlement(sessionIds[i], users[i], amounts[i]);
        }
    }

    function _processSettlement(bytes32 sessionId, address user, uint256 usdcAmount) internal {
        if (msg.sender != settler && msg.sender != owner()) revert OnlySettler();
        if (usdcAmount == 0 || user == address(0)) return;
        if (settlements[sessionId].processed) return;

        uint256 rate = currentRate();
        uint256 wnewsAmount = usdcAmount * rate;

        settlements[sessionId] = Settlement({
            user: user,
            usdcAmount: usdcAmount,
            wnewsAmount: wnewsAmount,
            timestamp: block.timestamp,
            processed: true
        });
        totalUsdcSettled += usdcAmount;
        totalWnewsDistributed += wnewsAmount;

        usdc.safeTransferFrom(msg.sender, address(this), usdcAmount);
        wnewsToken.settlementMint(user, wnewsAmount, sessionId);

        emit SettlementProcessed(sessionId, user, usdcAmount, wnewsAmount, rate);
    }

    function setSettler(address _settler) external onlyOwner {
        if (_settler == address(0)) revert ZeroAddress();
        address old = settler;
        settler = _settler;
        emit SettlerUpdated(old, _settler);
    }

    function setBaseRate(uint256 _baseRate) external onlyOwner {
        uint256 old = baseRate;
        baseRate = _baseRate;
        emit BaseRateUpdated(old, _baseRate);
    }

    function setScaleSupply(uint256 _scaleSupply) external onlyOwner {
        require(_scaleSupply > 0, "scale must be > 0");
        uint256 old = scaleSupply;
        scaleSupply = _scaleSupply;
        emit ScaleSupplyUpdated(old, _scaleSupply);
    }

    function withdrawToTreasury(address token, address to, uint256 amount) external onlyOwner {
        if (to == address(0)) revert ZeroAddress();
        IERC20(token).safeTransfer(to, amount);
        emit TreasuryWithdrawal(token, to, amount);
    }

    function getSettlement(bytes32 sessionId) external view returns (Settlement memory) {
        return settlements[sessionId];
    }

    function isSettled(bytes32 sessionId) external view returns (bool) {
        return settlements[sessionId].processed;
    }

    /// @notice Quote wNEWS for a given USDC amount at the *current* rate.
    /// Pure view — doesn't account for rate change during this settlement's
    /// mint (the curve effectively treats each settlement as atomic).
    function calculateWnewsAmount(uint256 usdcAmount) external view returns (uint256) {
        return usdcAmount * currentRate();
    }

    /// @notice Implied price in USD per 1 wNEWS at the current curve point,
    /// scaled by 1e12 for off-chain precision. 1e0 = $1, 1e6 = $1e-6, etc.
    /// At launch (d=0, baseRate=1e16): returns 1e2 → 1e2 / 1e6 = $0.0001.
    /// At d = scaleSupply:              returns 2e2 → $0.0002 (price doubled).
    function impliedPricePer1eM(uint256 precision) external view returns (uint256) {
        // rate is wNEWS-base per USDC-base; wNEWS is 18-dec, USDC is 6-dec.
        // price USD/wNEWS = 1 / (rate / 1e12) = 1e12 / rate
        // scale output by `precision` for off-chain display math
        return (precision * 1e12) / currentRate();
    }

    function vaultBalance() external view returns (uint256) {
        return usdc.balanceOf(address(this));
    }
}
