// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

/// @notice Mock SwapRouter02 that implements the exactInputSingle interface
///         used by UserGrantPool. Performs a fixed-rate swap: 10,000 NEWS
///         per 1 USDC at launch (1e16 base-unit ratio).
contract MockSwapRouter {
    using SafeERC20 for IERC20;

    /// @notice rate stored as NEWS-base-units per USDC-base-unit.
    /// @dev Default: 10,000 NEWS per 1 USDC at launch.
    ///   1 USDC = 1e6 USDC-base; 10,000 NEWS = 1e22 NEWS-base; ratio = 1e16.
    uint256 public newsBasePerUsdcBase = 10_000_000_000_000_000;  // 1e16

    address public newsToken;

    constructor(address _newsToken) {
        newsToken = _newsToken;
    }

    function setRate(uint256 newRate) external {
        newsBasePerUsdcBase = newRate;
    }

    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external returns (uint256 amountOut) {
        IERC20(params.tokenIn).safeTransferFrom(msg.sender, address(this), params.amountIn);
        // amountOut (NEWS-base) = amountIn (USDC-base) × rate (NEWS-base per USDC-base)
        // Adjust for the fact that rate semantic includes the decimal-difference factor (1e12).
        // For 5e6 USDC-base × 1e16 = 5e22 NEWS-base = 50,000 NEWS ✓
        // But we need to apply the natural-decimal scale adjustment: divide by 1e12 (NEWS dec - USDC dec = 12).
        // No wait — the rate already encodes base-unit ratio so just multiply.
        // 5e6 × 1e16 = 5e22 ✓
        amountOut = params.amountIn * newsBasePerUsdcBase;
        // The above gives 5e6 × 1e16 = 5e22 NEWS-base, which is 50,000 NEWS at 18 decimals. ✓
        require(amountOut >= params.amountOutMinimum, "slippage");
        IERC20(params.tokenOut).safeTransfer(params.recipient, amountOut);
    }
}

/// @notice Mock Uniswap V3 pool that returns canned slot0() and observe() data.
///         BetRegistry uses these to compute NEWS-per-USDC for bet pricing.
contract MockUniswapV3Pool {
    uint160 public mockSqrtPriceX96;
    bool public observeReverts;
    int56 public mockTickCumulativeDelta;     // tickCumulative[1] - tickCumulative[0]

    constructor() {
        // Default: launch sqrt-price = sqrt(price ratio = 1e16) × 2^96 = 1e8 × 2^96
        // (matches our 10K NEWS per 1 USDC at 18-dec / 6-dec = 1e16 base-unit ratio)
        mockSqrtPriceX96 = uint160(uint256(100_000_000) * (uint256(1) << 96));
        observeReverts = true;  // simulate "first 30min after deploy" by default
    }

    function setSqrtPriceX96(uint160 sp) external { mockSqrtPriceX96 = sp; }
    function setObserveReverts(bool reverts) external { observeReverts = reverts; }
    function setMockTickCumulativeDelta(int56 d) external { mockTickCumulativeDelta = d; }

    function slot0() external view returns (
        uint160 sqrtPriceX96,
        int24 tick,
        uint16 observationIndex,
        uint16 observationCardinality,
        uint16 observationCardinalityNext,
        uint8 feeProtocol,
        bool unlocked
    ) {
        return (mockSqrtPriceX96, 0, 0, 1, 1, 0, true);
    }

    function observe(uint32[] calldata secondsAgos) external view returns (
        int56[] memory tickCumulatives,
        uint160[] memory secondsPerLiquidityCumulativeX128
    ) {
        if (observeReverts) {
            revert("OLD");  // mimic Uniswap's "OLD" revert when window exceeds observation history
        }
        tickCumulatives = new int56[](secondsAgos.length);
        secondsPerLiquidityCumulativeX128 = new uint160[](secondsAgos.length);
        // tickCumulatives[0] = older (e.g., -1800s ago)
        // tickCumulatives[1] = current (0s ago)
        // delta = tickCumulatives[1] - tickCumulatives[0]
        tickCumulatives[0] = 0;
        tickCumulatives[1] = mockTickCumulativeDelta;
    }
}
