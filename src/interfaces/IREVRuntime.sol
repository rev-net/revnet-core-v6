// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IJBBuybackHookRegistry} from "@bananapus/buyback-hook-v6/src/interfaces/IJBBuybackHookRegistry.sol";
import {IJBCashOutHook} from "@bananapus/core-v6/src/interfaces/IJBCashOutHook.sol";
import {IJBDirectory} from "@bananapus/core-v6/src/interfaces/IJBDirectory.sol";
import {IJBRulesetDataHook} from "@bananapus/core-v6/src/interfaces/IJBRulesetDataHook.sol";
import {IJBPeerChainAdjustedAccounts} from "@bananapus/suckers-v6/src/interfaces/IJBPeerChainAdjustedAccounts.sol";
import {IJBSuckerRegistry} from "@bananapus/suckers-v6/src/interfaces/IJBSuckerRegistry.sol";

import {IREVOwner} from "./IREVOwner.sol";

/// @notice Execution-layer runtime hook for revnets, handling pay/cash-out hook logic, cash-out fee custody and
/// retries, mint-permission checks, and peer-chain loan accounting.
interface IREVRuntime is IJBRulesetDataHook, IJBCashOutHook, IJBPeerChainAdjustedAccounts {
    /// @notice A cash-out fee the fee revnet could not take was held for a later retry.
    /// @param revnetId The ID of the revnet the fee came from.
    /// @param token The token the fee is held in.
    /// @param holder The holder whose cash out paid the fee.
    /// @param amount The amount held.
    /// @param caller The address that triggered the fee hold.
    event HoldFee(
        uint256 indexed revnetId, address indexed token, address indexed holder, uint256 amount, address caller
    );

    /// @notice A held cash-out fee was retried and paid to the fee revnet.
    /// @param revnetId The ID of the revnet the fee came from.
    /// @param token The token the fee was held in.
    /// @param holder The holder who received the fee revnet's tokens.
    /// @param amount The amount paid.
    /// @param caller The address that retried the fee.
    event ProcessHeldFee(
        uint256 indexed revnetId, address indexed token, address indexed holder, uint256 amount, address caller
    );

    /// @notice The buyback hook used as a data hook to route payments and cash-outs through buyback pools.
    /// @return The buyback hook registry instance.
    function BUYBACK_HOOK() external view returns (IJBBuybackHookRegistry);

    /// @notice The directory of terminals and controllers for Juicebox projects.
    /// @return The directory instance.
    function DIRECTORY() external view returns (IJBDirectory);

    /// @notice The Juicebox project ID of the revnet that receives cash-out fees.
    /// @return The fee revnet's Juicebox project ID.
    function FEE_REVNET_ID() external view returns (uint256);

    /// @notice The immutable `REVOwner` contract that owns revnet NFTs and delegates hook calls to this runtime.
    /// @return The `REVOwner` instance.
    function OWNER() external view returns (IREVOwner);

    /// @notice The registry that deploys and tracks suckers for revnets.
    /// @return The sucker registry instance.
    function SUCKER_REGISTRY() external view returns (IJBSuckerRegistry);

    /// @notice A cash-out fee held for the fee revnet because it could not take it at the time.
    /// @param revnetId The ID of the revnet the fee came from.
    /// @param token The token the fee is held in.
    /// @param holder The holder whose cash out paid the fee.
    /// @return The amount held.
    function heldFeeOf(uint256 revnetId, address token, address holder) external view returns (uint256);

    /// @notice The total amount of a token currently held across all held cash-out fees.
    /// @param token The token to look up.
    /// @return The total held fee amount for `token`.
    function totalHeldFeeOf(address token) external view returns (uint256);

    /// @notice Retries paying a held cash-out fee to the fee revnet. Reverts if it still cannot take it.
    /// @param revnetId The ID of the revnet the fee came from.
    /// @param token The token the fee is held in.
    /// @param holder The holder whose cash out paid the fee.
    function processHeldFeeOf(uint256 revnetId, address token, address holder) external;
}
