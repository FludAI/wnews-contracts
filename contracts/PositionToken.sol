// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import "@openzeppelin/contracts/access/Ownable.sol";

/**
 * @title PositionToken — ERC-721 collection of user positions
 * @notice Each token in this collection represents a single (ticker × side)
 *   position opened by a user via the PositionFactory. The token IS the
 *   position; transferring it transfers ownership of the position's USDC
 *   stake claim, reserve, and eventual settlement payout.
 *
 * @dev Architecture choice: single collection (one contract, many tokens)
 *   rather than one-contract-per-position. Cheaper to mint and standard
 *   for NFT infra/marketplaces. Per-token metadata stored in mappings.
 *
 * @dev Lifecycle:
 *   1. Factory mints token to the opener via `mint()` (only callable by factory)
 *   2. Token is transferable while status == ACTIVE (secondary market exit)
 *   3. Vault calls `setStatus()` on resolution — transitions away from ACTIVE
 *   4. Once status != ACTIVE, transfers are frozen (permanent record)
 *
 * @dev The user has NO authority to trigger a status change. Burns happen
 *   only via Vault, which is gated to a resolver address. This eliminates
 *   the "close losers strategically to manipulate the curve" attack.
 */
contract PositionToken is ERC721, Ownable {

    enum Side { LONG, SHORT }
    enum Status { ACTIVE, RESOLVED_WIN, RESOLVED_LOSS, RESOLVED_VOID, EXPIRED }

    struct PositionMeta {
        string ticker;            // e.g. "TIVC"
        Side side;
        address opener;
        uint64 openedAt;
        uint64 resolveBy;
        uint256 stakeUsdc;        // user's stake in USDC base units (6 dec)
        uint256 reserveNewsAtOpen; // initial NEWS reserve allocated to this position
        Status status;
    }

    /// @notice tokenId → metadata. Public mapping for read access.
    mapping(uint256 tokenId => PositionMeta) public positions;

    /// @notice Next tokenId to mint. Increments by 1 per mint.
    uint256 public nextTokenId = 1;

    /// @notice The factory that's allowed to mint new positions.
    address public factory;

    /// @notice The vault that's allowed to update position status (resolve).
    address public vault;

    event PositionMinted(
        uint256 indexed tokenId,
        address indexed opener,
        string ticker,
        Side side,
        uint256 stakeUsdc,
        uint256 reserveNewsAtOpen,
        uint64 resolveBy
    );
    event PositionStatusChanged(uint256 indexed tokenId, Status indexed oldStatus, Status indexed newStatus);
    event FactoryUpdated(address indexed oldFactory, address indexed newFactory);
    event VaultUpdated(address indexed oldVault, address indexed newVault);

    error OnlyFactory();
    error OnlyVault();
    error ZeroAddress();
    error NotActive();
    error InvalidTransition();
    error TokenDoesNotExist();

    constructor(address initialOwner)
        ERC721("PeakSaaS Position", "POSITION")
        Ownable(initialOwner)
    {}

    function setFactory(address _factory) external onlyOwner {
        if (_factory == address(0)) revert ZeroAddress();
        address old = factory;
        factory = _factory;
        emit FactoryUpdated(old, _factory);
    }

    function setVault(address _vault) external onlyOwner {
        if (_vault == address(0)) revert ZeroAddress();
        address old = vault;
        vault = _vault;
        emit VaultUpdated(old, _vault);
    }

    /// @notice Factory-only: mint a new position token to the opener.
    function mint(
        address opener,
        string calldata ticker,
        Side side,
        uint64 resolveBy,
        uint256 stakeUsdc,
        uint256 reserveNewsAtOpen
    ) external returns (uint256 tokenId) {
        if (msg.sender != factory) revert OnlyFactory();

        tokenId = nextTokenId++;
        positions[tokenId] = PositionMeta({
            ticker: ticker,
            side: side,
            opener: opener,
            openedAt: uint64(block.timestamp),
            resolveBy: resolveBy,
            stakeUsdc: stakeUsdc,
            reserveNewsAtOpen: reserveNewsAtOpen,
            status: Status.ACTIVE
        });

        _mint(opener, tokenId);

        emit PositionMinted(tokenId, opener, ticker, side, stakeUsdc, reserveNewsAtOpen, resolveBy);
    }

    /// @notice Vault-only: update a position's status (resolve / expire).
    /// @dev Only ACTIVE → terminal-state transitions allowed; no reversals.
    function setStatus(uint256 tokenId, Status newStatus) external {
        if (msg.sender != vault) revert OnlyVault();
        if (_ownerOf(tokenId) == address(0)) revert TokenDoesNotExist();

        PositionMeta storage p = positions[tokenId];
        if (p.status != Status.ACTIVE) revert InvalidTransition();
        if (newStatus == Status.ACTIVE) revert InvalidTransition();

        Status old = p.status;
        p.status = newStatus;
        emit PositionStatusChanged(tokenId, old, newStatus);
    }

    /// @notice Returns the position's status. Useful for off-chain readers
    ///         and integrations that need to know "is this still tradeable?"
    function statusOf(uint256 tokenId) external view returns (Status) {
        if (_ownerOf(tokenId) == address(0)) revert TokenDoesNotExist();
        return positions[tokenId].status;
    }

    /// @dev Override transfer hook to freeze transfers once status changes
    ///      away from ACTIVE. Mints (from == address(0)) and burns
    ///      (to == address(0)) bypass this check.
    function _update(address to, uint256 tokenId, address auth)
        internal
        override
        returns (address)
    {
        address from = _ownerOf(tokenId);
        if (from != address(0) && to != address(0)) {
            // Real transfer (not mint, not burn) — must be ACTIVE.
            if (positions[tokenId].status != Status.ACTIVE) revert NotActive();
        }
        return super._update(to, tokenId, auth);
    }
}
