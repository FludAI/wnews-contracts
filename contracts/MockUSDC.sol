// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title Mock USDC for hackathon testnet demos
/// @notice Minimal ERC-20 with 6 decimals (matching real USDC) and an
///         unrestricted `faucet()` so demo flows have settlement liquidity
///         without external faucet dependencies.
/// @dev    NOT FOR PRODUCTION. Anyone can mint to themselves. Real USDC on
///         Base Sepolia is at 0x036CbD53842c5426634e7929541eC2318f3dCF7e —
///         swap to that for production deploys.
contract MockUSDC {
    string public constant name = "Mock USD Coin";
    string public constant symbol = "mUSDC";
    uint8  public constant decimals = 6;

    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

    function transfer(address to, uint256 value) external returns (bool) {
        return _transfer(msg.sender, to, value);
    }

    function transferFrom(address from, address to, uint256 value) external returns (bool) {
        uint256 a = allowance[from][msg.sender];
        if (a != type(uint256).max) allowance[from][msg.sender] = a - value;
        return _transfer(from, to, value);
    }

    function approve(address spender, uint256 value) external returns (bool) {
        allowance[msg.sender][spender] = value;
        emit Approval(msg.sender, spender, value);
        return true;
    }

    /// @notice Public faucet — anyone can mint to any address. Testnet only.
    function faucet(address to, uint256 amount) external {
        balanceOf[to] += amount;
        totalSupply += amount;
        emit Transfer(address(0), to, amount);
    }

    function _transfer(address from, address to, uint256 value) internal returns (bool) {
        balanceOf[from] -= value;
        balanceOf[to] += value;
        emit Transfer(from, to, value);
        return true;
    }
}
