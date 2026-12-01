// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

/// @title IAgentIdReader
/// @notice Minimal gate used by the ASH mint desk.
///
///         Local / Anvil: MockAgentIdRegistry (self-bind is a demo faucet).
///         BSC mainnet: point AshMint at an adapter that reads the official
///         Binance Agent ID registry (.ai names). Two adapters ship in
///         src/adapters — one passthrough, one ERC-721 balance check.
///         Confirm the live registry address from Binance docs before wiring
///         it. This repo does not hardcode a mainnet reader.
interface IAgentIdReader {
    function hasAgentId(address user) external view returns (bool);
}
