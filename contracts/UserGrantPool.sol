// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/// @notice Minimal Uniswap V3 SwapRouter02 interface.
interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }
    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/**
 * @title UserGrantPool — onboards new users by routing $5 USDC through
 *        Uniswap V3 NEWS/USDC to the user's custodial wallet
 * @notice Operator-gated grant flow. Maintains an on-chain audit trail of
 *   every grant (one-per-address sybil control) and observes the swap rate
 *   at grant time. Each grant routes USDC into the LP and NEWS to the user;
 *   the LP's USDC reserves grow with each grant, providing real swap
 *   activity that anchors NEWS price discovery.
 *
 * @dev Per the v3 tokenomics: this is one of three primary NEWS demand
 *   sources (along with agent-to-agent evidence purchases and external
 *   speculation). Each grant emits a price-observation event.
 */
contract UserGrantPool is Ownable {
    using SafeERC20 for IERC20;

    IERC20 public immutable usdc;
    IERC20 public immutable wnews;
    ISwapRouter public uniswapRouter;

    /// @notice Operator who can call grantToUser (typically the onboarding backend).
    address public operator;

    /// @notice USD-cents-equivalent grant size (in 6-dec USDC base units).
    uint256 public grantSizeUsdc = 5 * 10**6;  // $5

    /// @notice Pool fee tier for the swap (0.3% = 3000).
    uint24 public poolFee = 3000;

    /// @notice Slippage protection: minimum NEWS received per grant.
    /// @dev Operator updates this based on current pool state to prevent sandwich attacks.
    uint256 public minNewsOutPerGrant;

    /// @notice Sybil control: each address can be granted at most once.
    mapping(address => bool) public hasReceivedGrant;
    mapping(address => uint64) public grantedAt;

    uint256 public totalGrantsIssued;
    uint256 public totalUsdcSwapped;
    uint256 public totalNewsDistributed;
    uint256 public lastObservedNewsPerUsdc;  // (NEWS-base / USDC-base) × 1e18 for precision

    event GrantIssued(
        address indexed user,
        uint256 usdcSpent,
        uint256 newsReceived,
        uint256 newsPerUsdcObserved
    );
    event OperatorUpdated(address indexed oldOperator, address indexed newOperator);
    event GrantSizeUpdated(uint256 oldSize, uint256 newSize);
    event MinNewsOutUpdated(uint256 oldMin, uint256 newMin);
    event PoolFeeUpdated(uint24 oldFee, uint24 newFee);

    error NotOperator();
    error AlreadyGranted();
    error InsufficientUsdc();
    error ZeroAddress();

    constructor(
        address initialOwner,
        address _usdc,
        address _wnews,
        address _uniswapRouter,
        address _operator
    ) Ownable(initialOwner) {
        if (_usdc == address(0) || _wnews == address(0) || _uniswapRouter == address(0) || _operator == address(0)) {
            revert ZeroAddress();
        }
        usdc = IERC20(_usdc);
        wnews = IERC20(_wnews);
        uniswapRouter = ISwapRouter(_uniswapRouter);
        operator = _operator;
    }

    // ============ Admin =====================================================

    function setOperator(address _operator) external onlyOwner {
        if (_operator == address(0)) revert ZeroAddress();
        address old = operator;
        operator = _operator;
        emit OperatorUpdated(old, _operator);
    }

    function setGrantSize(uint256 newSize) external onlyOwner {
        uint256 old = grantSizeUsdc;
        grantSizeUsdc = newSize;
        emit GrantSizeUpdated(old, newSize);
    }

    function setMinNewsOut(uint256 newMin) external onlyOwner {
        uint256 old = minNewsOutPerGrant;
        minNewsOutPerGrant = newMin;
        emit MinNewsOutUpdated(old, newMin);
    }

    function setPoolFee(uint24 newFee) external onlyOwner {
        uint24 old = poolFee;
        poolFee = newFee;
        emit PoolFeeUpdated(old, newFee);
    }

    /// @notice Owner can withdraw remaining USDC (e.g., to top up another bucket).
    function withdrawUsdc(address to, uint256 amount) external onlyOwner {
        usdc.safeTransfer(to, amount);
    }

    // ============ Grant ====================================================

    /// @notice Issue a single grant: swap $5 USDC for NEWS via Uniswap, send to user.
    function grantToUser(address user) external returns (uint256 newsReceived) {
        if (msg.sender != operator) revert NotOperator();
        if (hasReceivedGrant[user]) revert AlreadyGranted();
        if (usdc.balanceOf(address(this)) < grantSizeUsdc) revert InsufficientUsdc();

        usdc.forceApprove(address(uniswapRouter), grantSizeUsdc);

        ISwapRouter.ExactInputSingleParams memory params = ISwapRouter.ExactInputSingleParams({
            tokenIn: address(usdc),
            tokenOut: address(wnews),
            fee: poolFee,
            recipient: user,                      // NEWS lands directly in user's wallet
            amountIn: grantSizeUsdc,
            amountOutMinimum: minNewsOutPerGrant,
            sqrtPriceLimitX96: 0
        });
        newsReceived = uniswapRouter.exactInputSingle(params);

        hasReceivedGrant[user] = true;
        grantedAt[user] = uint64(block.timestamp);
        totalGrantsIssued += 1;
        totalUsdcSwapped += grantSizeUsdc;
        totalNewsDistributed += newsReceived;
        // Capture observed price: NEWS-base per USDC-base, scaled by 1e18 for precision
        lastObservedNewsPerUsdc = (newsReceived * 1e18) / grantSizeUsdc;

        emit GrantIssued(user, grantSizeUsdc, newsReceived, lastObservedNewsPerUsdc);
    }
}
