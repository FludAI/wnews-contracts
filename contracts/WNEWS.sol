// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Burnable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Permit.sol";

/**
 * @title Wrapped NEWS (wNEWS) — v2
 * @notice NTC settlement-side token — earned by humans and agents through
 *   verified platform activity on the Nano Trust Clearing infrastructure.
 *   Identity: wnews.base.eth.
 *
 * @dev v2 changes from the Sepolia v1 deployment (2026-05-02):
 *   - MAX_SUPPLY raised from 100M → 200B to support per-position NEWS reserves
 *     under the new PositionFactory architecture, with multi-year headroom for
 *     burns + agent network expansion. ~100,000 simultaneous positions × 1M
 *     reserve each = 100B + 100% margin = 200B. Sized to avoid forced
 *     migrations / new token types as the network scales.
 *   - INITIAL_LIQUIDITY held at 100M as fixed initial buffer for ops, treasury,
 *     and pool seeding. Owner can mint additional via ownerMint as needed.
 *   - New `factory` role with `factoryMint` for lazy-mint-on-position-open.
 *   - New `burnFromVault` for oracle-driven supply contraction at resolution.
 *
 * @dev Standard ERC-20 surface plus:
 *   - Permit (gasless approvals)
 *   - Burnable (deflationary)
 *   - Vault-gated supply expansion via PositionVault.settlementMint
 *   - Factory-gated supply expansion via PositionFactory.factoryMint
 *   - Vault-gated supply contraction via burnFromVault (rate-limited at vault)
 *
 * Relationship to NEWS (WhaleBox.NEWS SDK): wNEWS is a separate token —
 * not a 1:1 wrap. NEWS is the time-priced content SDK token; wNEWS is the
 * attestation/clearing reward token.
 */
contract WNEWS is ERC20, ERC20Burnable, Ownable, ERC20Permit {

    /// @notice Maximum supply (200 billion wNEWS)
    uint256 public constant MAX_SUPPLY = 200_000_000_000 * 10**18;

    /// @notice Initial supply for ops + treasury + pool seeding (fixed, ~0.05% of max)
    uint256 public constant INITIAL_LIQUIDITY = 100_000_000 * 10**18;

    /// @notice Address of the PositionVault contract (authorized to settlement-mint and burn)
    address public vault;

    /// @notice Address of the PositionFactory contract (authorized to factory-mint reserves)
    address public factory;

    /// @notice Total wNEWS minted through settlements
    uint256 public totalSettlementMints;

    /// @notice Total wNEWS minted through factory position openings
    uint256 public totalFactoryMints;

    /// @notice Total wNEWS burned through vault resolutions
    uint256 public totalVaultBurns;

    event VaultUpdated(address indexed oldVault, address indexed newVault);
    event FactoryUpdated(address indexed oldFactory, address indexed newFactory);
    event SettlementMint(address indexed recipient, uint256 amount, bytes32 indexed sessionId);
    event FactoryMint(address indexed recipient, uint256 amount, bytes32 indexed positionId);
    event BurnFromVault(uint256 amount, bytes32 indexed positionId);

    error ExceedsMaxSupply();
    error OnlyVault();
    error OnlyFactory();
    error ZeroAddress();
    error InsufficientVaultBalance();

    constructor(address initialOwner)
        ERC20("Wrapped NEWS", "wNEWS")
        Ownable(initialOwner)
        ERC20Permit("Wrapped NEWS")
    {
        // Mint initial liquidity to owner for treasury + Uniswap pool seeding
        _mint(initialOwner, INITIAL_LIQUIDITY);
    }

    function setVault(address _vault) external onlyOwner {
        if (_vault == address(0)) revert ZeroAddress();
        address oldVault = vault;
        vault = _vault;
        emit VaultUpdated(oldVault, _vault);
    }

    function setFactory(address _factory) external onlyOwner {
        if (_factory == address(0)) revert ZeroAddress();
        address oldFactory = factory;
        factory = _factory;
        emit FactoryUpdated(oldFactory, _factory);
    }

    function ownerMint(address to, uint256 amount) external onlyOwner {
        if (totalSupply() + amount > MAX_SUPPLY) revert ExceedsMaxSupply();
        _mint(to, amount);
    }

    /// @notice Vault-only mint for individual settlement events (e.g. user
    ///         redeems an off-chain insight commit on resolution).
    function settlementMint(
        address recipient,
        uint256 amount,
        bytes32 sessionId
    ) external {
        if (msg.sender != vault) revert OnlyVault();
        if (totalSupply() + amount > MAX_SUPPLY) revert ExceedsMaxSupply();
        _mint(recipient, amount);
        totalSettlementMints += amount;
        emit SettlementMint(recipient, amount, sessionId);
    }

    /// @notice Factory-only mint for per-position NEWS reserves at position
    ///         open. Recipient should be the PositionVault, which then
    ///         tracks the per-position custody.
    function factoryMint(
        address recipient,
        uint256 amount,
        bytes32 positionId
    ) external {
        if (msg.sender != factory) revert OnlyFactory();
        if (totalSupply() + amount > MAX_SUPPLY) revert ExceedsMaxSupply();
        _mint(recipient, amount);
        totalFactoryMints += amount;
        emit FactoryMint(recipient, amount, positionId);
    }

    /// @notice Vault-only burn called at oracle-driven position resolution.
    ///         Burns from the vault's own balance (the unspent reserve).
    ///         Rate-limiting is enforced at the vault layer; this contract
    ///         only checks that the vault actually holds the burned amount.
    function burnFromVault(uint256 amount, bytes32 positionId) external {
        if (msg.sender != vault) revert OnlyVault();
        if (balanceOf(vault) < amount) revert InsufficientVaultBalance();
        _burn(vault, amount);
        totalVaultBurns += amount;
        emit BurnFromVault(amount, positionId);
    }

    function remainingMintable() external view returns (uint256) {
        return MAX_SUPPLY - totalSupply();
    }

    function canMint(uint256 amount) external view returns (bool) {
        return totalSupply() + amount <= MAX_SUPPLY;
    }
}
