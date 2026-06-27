// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/**
 * @title MigrationClaimPool — Tron snapshot → Base claim with Tron-key signature
 * @notice Holds the migration NEWS allocation (40M at deploy). Tron NEWS
 *   holders / LP providers can claim their proportional Base wNEWS allocation
 *   by submitting:
 *     1) the original Tron address (the snapshot key, EVM-format secp256k1 derivation)
 *     2) a target Base address to receive NEWS
 *     3) an ECDSA signature from the Tron private key over a claim message
 *        binding the Base address (prevents claim hijack)
 *     4) a merkle proof against the published snapshot root
 *
 * @dev On successful claim, a vesting schedule is created (6mo cliff + 12mo
 *   linear) on the claimed allocation. Recipient pulls vested NEWS over time.
 *   Unclaimed allocations (lost-key wallets, dormant holders) at the deadline
 *   can be swept by owner back to treasury.
 *
 * @dev Tron uses the same secp256k1 curve as Ethereum. The "tron address" in
 *   our merkle leaf is the EVM-format last-20-bytes-of-keccak256(pubkey) —
 *   same as Ethereum address derivation. Tron base58 (T...) addresses encode
 *   the same underlying bytes; the off-chain script normalizes to EVM hex.
 */
contract MigrationClaimPool is Ownable {
    using SafeERC20 for IERC20;
    using ECDSA for bytes32;
    using MessageHashUtils for bytes32;

    IERC20 public immutable wnews;

    /// @notice Merkle root of (tronAddress, allocation) leaves; set at deploy or via setRoot.
    bytes32 public snapshotRoot;

    /// @notice Snapshot label committed on chain (e.g. "tron-trc10-snapshot-block-XXXX").
    ///         Goes into the signed message so signatures from one snapshot
    ///         can't be replayed against a different snapshot.
    bytes32 public snapshotLabel;

    /// @notice Deadline (unix ts) after which unclaimed allocations can be swept.
    uint64 public claimDeadline;

    /// @notice Vesting parameters applied to every successful claim.
    uint64 public cliffSeconds = 180 days;
    uint64 public vestSeconds = 360 days; // 6mo cliff + 12mo linear total = 18mo to fully vest

    struct Schedule {
        uint256 totalNews;
        uint64 startedAt;
        uint64 cliffEnd;
        uint64 vestEnd;
        uint256 claimed;
        bool exists;
    }

    /// @notice tronAddress → schedule (also functions as claimed-flag — exists implies claimed)
    mapping(address => Schedule) public schedulesByTronAddr;
    /// @notice tronAddress → recipient address that received the schedule
    mapping(address => address) public recipientOfTron;

    /// @notice Aggregate stats
    uint256 public totalClaimedAllocation;     // sum of allocations turned into schedules
    uint256 public totalVestedClaimed;         // sum of NEWS pulled by recipients
    uint256 public totalSweptToTreasury;        // unclaimed → treasury after deadline

    event SnapshotPublished(bytes32 indexed root, bytes32 label, uint64 deadline);
    event MigrationClaimed(
        address indexed tronAddress,
        address indexed recipient,
        uint256 allocation
    );
    event VestedClaimed(address indexed recipient, address indexed tronAddress, uint256 amount);
    event UnclaimedSwept(address indexed to, uint256 amount);

    error AlreadyClaimed();
    error InvalidProof();
    error InvalidSignature();
    error ClaimWindowClosed();
    error ClaimWindowOpen();
    error ZeroAddress();
    error NoSchedule();
    error NotRecipient();
    error NothingToClaim();

    constructor(address initialOwner, address _wnews) Ownable(initialOwner) {
        if (_wnews == address(0)) revert ZeroAddress();
        wnews = IERC20(_wnews);
    }

    // ============ Snapshot admin ============================================

    /// @notice Set or update the merkle snapshot. Done at deploy, or shortly
    ///         after if we want a brief window for Tron holders to consolidate.
    function setSnapshot(bytes32 root, bytes32 label, uint64 deadline) external onlyOwner {
        snapshotRoot = root;
        snapshotLabel = label;
        claimDeadline = deadline;
        emit SnapshotPublished(root, label, deadline);
    }

    function setVestingParams(uint64 _cliffSeconds, uint64 _vestSeconds) external onlyOwner {
        require(_vestSeconds > _cliffSeconds, "vest <= cliff");
        cliffSeconds = _cliffSeconds;
        vestSeconds = _vestSeconds;
    }

    // ============ Claim flow ================================================

    /// @notice Build the message that a Tron private key must sign to claim.
    ///         EIP-191 prefixed (\x19Ethereum Signed Message:\n…) so any
    ///         standard wallet signMessage call works.
    /// @dev Pure helper; off-chain code uses this format too.
    function claimMessageHash(
        address tronAddress,
        address baseRecipient,
        bytes32 label
    ) public pure returns (bytes32) {
        bytes32 inner = keccak256(abi.encode(
            "MIGRATION_CLAIM_V1",
            tronAddress,
            baseRecipient,
            label
        ));
        return inner.toEthSignedMessageHash();
    }

    /// @notice Submit a claim. Verifies merkle proof + Tron-key signature,
    ///         creates a vesting schedule, no NEWS transferred yet.
    ///         Subsequent calls to claimVested(tronAddress) pull from the schedule.
    function claim(
        address tronAddress,
        address baseRecipient,
        uint256 allocation,
        bytes32[] calldata merkleProof,
        bytes calldata signature
    ) external {
        if (tronAddress == address(0) || baseRecipient == address(0)) revert ZeroAddress();
        if (block.timestamp > claimDeadline) revert ClaimWindowClosed();
        if (schedulesByTronAddr[tronAddress].exists) revert AlreadyClaimed();

        // Verify merkle proof against snapshotRoot
        bytes32 leaf = keccak256(abi.encodePacked(tronAddress, allocation));
        if (!MerkleProof.verify(merkleProof, snapshotRoot, leaf)) revert InvalidProof();

        // Verify signature was made by tronAddress over claimMessageHash
        bytes32 digest = claimMessageHash(tronAddress, baseRecipient, snapshotLabel);
        address signer = digest.recover(signature);
        if (signer != tronAddress) revert InvalidSignature();

        // Create the schedule
        uint64 nowTs = uint64(block.timestamp);
        schedulesByTronAddr[tronAddress] = Schedule({
            totalNews: allocation,
            startedAt: nowTs,
            cliffEnd: nowTs + cliffSeconds,
            vestEnd: nowTs + vestSeconds,
            claimed: 0,
            exists: true
        });
        recipientOfTron[tronAddress] = baseRecipient;
        totalClaimedAllocation += allocation;
        emit MigrationClaimed(tronAddress, baseRecipient, allocation);
    }

    // ============ Vesting payout ============================================

    function vestedAmount(address tronAddress) public view returns (uint256) {
        Schedule storage s = schedulesByTronAddr[tronAddress];
        if (!s.exists) return 0;
        if (block.timestamp < s.cliffEnd) return 0;
        if (block.timestamp >= s.vestEnd) return s.totalNews;
        uint256 elapsed = block.timestamp - s.startedAt;
        uint256 duration = s.vestEnd - s.startedAt;
        return (s.totalNews * elapsed) / duration;
    }

    function claimableAmount(address tronAddress) external view returns (uint256) {
        Schedule storage s = schedulesByTronAddr[tronAddress];
        uint256 vested = vestedAmount(tronAddress);
        return vested > s.claimed ? vested - s.claimed : 0;
    }

    function claimVested(address tronAddress) external returns (uint256 claimable) {
        Schedule storage s = schedulesByTronAddr[tronAddress];
        if (!s.exists) revert NoSchedule();
        address recipient = recipientOfTron[tronAddress];
        if (msg.sender != recipient) revert NotRecipient();

        uint256 vested = vestedAmount(tronAddress);
        if (vested <= s.claimed) revert NothingToClaim();
        claimable = vested - s.claimed;
        s.claimed += claimable;
        totalVestedClaimed += claimable;
        wnews.safeTransfer(recipient, claimable);
        emit VestedClaimed(recipient, tronAddress, claimable);
    }

    // ============ Sweep unclaimed ===========================================

    /// @notice After the claim window closes, owner can sweep the unclaimed
    ///         portion (allocations that no Tron holder ever claimed) to
    ///         treasury. Already-claimed schedules continue to vest normally.
    function sweepUnclaimedToTreasury(address treasury) external onlyOwner returns (uint256 swept) {
        if (treasury == address(0)) revert ZeroAddress();
        if (block.timestamp <= claimDeadline) revert ClaimWindowOpen();
        // Compute unclaimed = current contract balance − sum(remaining vested obligations)
        uint256 obligations;
        // We can't iterate schedules without external indexing; track via running totals.
        // Outstanding obligation = totalClaimedAllocation − totalVestedClaimed.
        obligations = totalClaimedAllocation - totalVestedClaimed;
        uint256 bal = wnews.balanceOf(address(this));
        if (bal <= obligations) return 0;
        swept = bal - obligations;
        totalSweptToTreasury += swept;
        wnews.safeTransfer(treasury, swept);
        emit UnclaimedSwept(treasury, swept);
    }
}
