// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title TreasuryVault — multi-bucket NEWS treasury with per-bucket epoch limits
 * @notice Holds NEWS for protocol operating expenses across distinct sub-buckets
 *   (dev fund, marketing, hosting, bug bounty). Each bucket has its own size,
 *   withdrawal limit per epoch, and assigned governor (initially owner;
 *   transferable to multi-sig or DAO). Per-bucket auditability: every
 *   withdrawal emits an event with the bucket id.
 *
 * @dev Bucket types are added/sized by owner at deploy time via `createBucket`.
 *   Once created, a bucket's allocation is a hard cap on total NEWS that can
 *   ever be withdrawn from it; per-epoch limits throttle the rate.
 *
 * @dev This contract is intentionally simple — no time-locks, no veto periods,
 *   no upgrade machinery. The discipline lives in (a) the per-bucket epoch
 *   limit (anti-grief), (b) the bucket governor's behavior (multi-sig in
 *   practice), and (c) the on-chain audit trail (events for every move).
 */
contract TreasuryVault is Ownable {
    using SafeERC20 for IERC20;

    IERC20 public immutable wnews;

    /// @notice Epoch length in seconds. 30 days by default.
    uint64 public constant EPOCH_SECONDS = 30 days;

    struct Bucket {
        bytes32 name;             // e.g. keccak256("dev"), keccak256("marketing")
        uint256 totalAllocation;  // hard cap on lifetime withdrawals from this bucket
        uint256 withdrawnTotal;   // running total ever withdrawn
        uint256 perEpochLimit;    // max NEWS withdrawable in any single epoch
        uint256 withdrawnThisEpoch;
        uint64 currentEpoch;
        address governor;         // who can call withdraw() for this bucket
        bool exists;
    }

    /// @notice bucket id (caller-supplied, e.g. keccak256("dev")) → bucket state.
    mapping(bytes32 => Bucket) public buckets;

    /// @notice Aggregate stats.
    uint256 public totalDeposited;
    uint256 public totalWithdrawn;

    event Deposited(address indexed from, uint256 amount);
    event BucketCreated(
        bytes32 indexed bucketId,
        bytes32 name,
        uint256 totalAllocation,
        uint256 perEpochLimit,
        address governor
    );
    event BucketGovernorUpdated(bytes32 indexed bucketId, address indexed oldGovernor, address indexed newGovernor);
    event Withdrawn(
        bytes32 indexed bucketId,
        address indexed governor,
        address indexed to,
        uint256 amount,
        string memo
    );

    error ZeroAddress();
    error BucketExists();
    error BucketNotFound();
    error NotGovernor();
    error AllocationExhausted();
    error EpochLimitExceeded();

    constructor(address initialOwner, address _wnews) Ownable(initialOwner) {
        if (_wnews == address(0)) revert ZeroAddress();
        wnews = IERC20(_wnews);
    }

    // ============ Funding ===================================================

    /// @notice Anyone can deposit NEWS to the contract; only owner-tracked
    ///         buckets can withdraw. Deposits aren't bucketed — they pool here
    ///         and individual buckets draw against the pool subject to their
    ///         allocation cap. (Practically: deposit equal to sum of bucket
    ///         allocations at deploy.)
    function deposit(uint256 amount) external {
        wnews.safeTransferFrom(msg.sender, address(this), amount);
        totalDeposited += amount;
        emit Deposited(msg.sender, amount);
    }

    // ============ Bucket admin ==============================================

    /// @notice Create a new bucket. Only owner.
    /// @param bucketId arbitrary id; convention is keccak256(bucketName).
    /// @param name human-readable label committed on chain for indexing.
    /// @param totalAllocation hard cap on lifetime NEWS withdrawn from this bucket.
    /// @param perEpochLimit max NEWS withdrawable in any single 30-day epoch.
    /// @param governor address authorized to call withdraw() for this bucket.
    function createBucket(
        bytes32 bucketId,
        bytes32 name,
        uint256 totalAllocation,
        uint256 perEpochLimit,
        address governor
    ) external onlyOwner {
        if (governor == address(0)) revert ZeroAddress();
        if (buckets[bucketId].exists) revert BucketExists();
        buckets[bucketId] = Bucket({
            name: name,
            totalAllocation: totalAllocation,
            withdrawnTotal: 0,
            perEpochLimit: perEpochLimit,
            withdrawnThisEpoch: 0,
            currentEpoch: uint64(block.timestamp / EPOCH_SECONDS),
            governor: governor,
            exists: true
        });
        emit BucketCreated(bucketId, name, totalAllocation, perEpochLimit, governor);
    }

    /// @notice Owner may transfer governor for any bucket (e.g. to a multi-sig).
    function setBucketGovernor(bytes32 bucketId, address newGovernor) external onlyOwner {
        if (newGovernor == address(0)) revert ZeroAddress();
        Bucket storage b = buckets[bucketId];
        if (!b.exists) revert BucketNotFound();
        address old = b.governor;
        b.governor = newGovernor;
        emit BucketGovernorUpdated(bucketId, old, newGovernor);
    }

    // ============ Withdraw ==================================================

    /// @notice Bucket governor pulls NEWS from their bucket. Subject to
    ///         per-epoch limit and lifetime allocation cap.
    /// @param bucketId target bucket
    /// @param to recipient (e.g. dev contractor wallet, marketing fund address)
    /// @param amount NEWS to withdraw
    /// @param memo human-readable purpose; goes to event log for off-chain audit
    function withdraw(
        bytes32 bucketId,
        address to,
        uint256 amount,
        string calldata memo
    ) external {
        if (to == address(0)) revert ZeroAddress();
        Bucket storage b = buckets[bucketId];
        if (!b.exists) revert BucketNotFound();
        if (msg.sender != b.governor) revert NotGovernor();

        // Roll over epoch counter if crossed
        uint64 nowEpoch = uint64(block.timestamp / EPOCH_SECONDS);
        if (nowEpoch != b.currentEpoch) {
            b.currentEpoch = nowEpoch;
            b.withdrawnThisEpoch = 0;
        }

        if (b.withdrawnTotal + amount > b.totalAllocation) revert AllocationExhausted();
        if (b.withdrawnThisEpoch + amount > b.perEpochLimit) revert EpochLimitExceeded();

        b.withdrawnTotal += amount;
        b.withdrawnThisEpoch += amount;
        totalWithdrawn += amount;
        wnews.safeTransfer(to, amount);
        emit Withdrawn(bucketId, b.governor, to, amount, memo);
    }

    // ============ Views =====================================================

    function bucketRemaining(bytes32 bucketId) external view returns (uint256) {
        Bucket storage b = buckets[bucketId];
        if (!b.exists) return 0;
        return b.totalAllocation - b.withdrawnTotal;
    }

    function bucketEpochRemaining(bytes32 bucketId) external view returns (uint256) {
        Bucket storage b = buckets[bucketId];
        if (!b.exists) return 0;
        uint64 nowEpoch = uint64(block.timestamp / EPOCH_SECONDS);
        if (nowEpoch != b.currentEpoch) return b.perEpochLimit;
        return b.withdrawnThisEpoch >= b.perEpochLimit ? 0 : b.perEpochLimit - b.withdrawnThisEpoch;
    }
}
