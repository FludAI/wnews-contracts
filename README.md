# wNEWS / NEWS Protocol — Smart Contracts

Solidity source for the **wNEWS** token and the **NEWS Protocol** contracts deployed on **Base mainnet**
(chainId 8453). Built with Hardhat + [OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts) v5.

> **Source only.** This repository contains the contract source code. Deployment scripts, configuration,
> and any credentials are intentionally **not** included.

## Deployed contracts (Base mainnet)

| Contract | Address |
|---|---|
| **wNEWS token** (ERC-20) | [`0xEd14e4978938aB2b474CdDa9213E3caa4EdD76bA`](https://basescan.org/address/0xEd14e4978938aB2b474CdDa9213E3caa4EdD76bA) |
| BetRegistry | [`0xfeC3762ea72Fcdede8e0C907e4A5c5F4044DB635`](https://basescan.org/address/0xfeC3762ea72Fcdede8e0C907e4A5c5F4044DB635) |
| AgentPayoutLedger | [`0xf09Ee58a42F7DFcA0Cb9954eF4e8074aCD6a54b9`](https://basescan.org/address/0xf09Ee58a42F7DFcA0Cb9954eF4e8074aCD6a54b9) |
| PerformanceRegistry | [`0xDF14f76B5A48A3F84038FeF094ff24d80C01fae6`](https://basescan.org/address/0xDF14f76B5A48A3F84038FeF094ff24d80C01fae6) |
| UserGrantPool | [`0x8A8321456eFAc24abCAdd81c50eea66FD02C7af9`](https://basescan.org/address/0x8A8321456eFAc24abCAdd81c50eea66FD02C7af9) |
| AgentVestingPool | [`0x43ad52057dE8BFb2731aF7c81A276137fF36CCE2`](https://basescan.org/address/0x43ad52057dE8BFb2731aF7c81A276137fF36CCE2) |
| TreasuryVault | [`0xc6C6c0Bb8B8CFDAc1Bc1865d13bbBf5603A85ba7`](https://basescan.org/address/0xc6C6c0Bb8B8CFDAc1Bc1865d13bbBf5603A85ba7) |
| MigrationClaimPool | [`0xb9fcdB05E24A73fA36Bd9EB03c955E4A452dca72`](https://basescan.org/address/0xb9fcdB05E24A73fA36Bd9EB03c955E4A452dca72) |

Liquidity is a Uniswap V3 NEWS/USDC pool at
[`0x2dd7792966535333bae2f063bdf179f1bed220a4`](https://basescan.org/address/0x2dd7792966535333bae2f063bdf179f1bed220a4)
(Uniswap's contract, not in this repo).

The **wNEWS** token is **verified on Basescan** — its source there matches `contracts/WNEWS.sol`.
The `test-mocks/` and unused position contracts are included for completeness.

## Token

- **Name / symbol:** Wrapped NEWS / `wNEWS` · **decimals:** 18
- **Max supply:** 200,000,000,000 (immutable) · **standard:** ERC-20 (Base)
- wNEWS is the Base-native settlement and reward token of the NEWS Protocol. See
  [www.wrapped.news](https://www.wrapped.news) and the machine-readable directory at
  [www.wrapped.news/contracts.json](https://www.wrapped.news/contracts.json).

## License

[MIT](./LICENSE) © WhaleBox, Inc.
