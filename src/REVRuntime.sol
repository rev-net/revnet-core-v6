// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IJB721TiersHook} from "@bananapus/721-hook-v6/src/interfaces/IJB721TiersHook.sol";
import {IJBBuybackHookRegistry} from "@bananapus/buyback-hook-v6/src/interfaces/IJBBuybackHookRegistry.sol";
import {IJBCashOutHook} from "@bananapus/core-v6/src/interfaces/IJBCashOutHook.sol";
import {IJBDirectory} from "@bananapus/core-v6/src/interfaces/IJBDirectory.sol";
import {IJBRulesetDataHook} from "@bananapus/core-v6/src/interfaces/IJBRulesetDataHook.sol";
import {IJBTerminal} from "@bananapus/core-v6/src/interfaces/IJBTerminal.sol";
import {JBCashOuts} from "@bananapus/core-v6/src/libraries/JBCashOuts.sol";
import {JBConstants} from "@bananapus/core-v6/src/libraries/JBConstants.sol";
import {JBFees} from "@bananapus/core-v6/src/libraries/JBFees.sol";
import {JBAccountingContext} from "@bananapus/core-v6/src/structs/JBAccountingContext.sol";
import {JBAfterCashOutRecordedContext} from "@bananapus/core-v6/src/structs/JBAfterCashOutRecordedContext.sol";
import {JBBeforeCashOutRecordedContext} from "@bananapus/core-v6/src/structs/JBBeforeCashOutRecordedContext.sol";
import {JBBeforePayRecordedContext} from "@bananapus/core-v6/src/structs/JBBeforePayRecordedContext.sol";
import {JBCashOutHookSpecification} from "@bananapus/core-v6/src/structs/JBCashOutHookSpecification.sol";
import {JBPayHookSpecification} from "@bananapus/core-v6/src/structs/JBPayHookSpecification.sol";
import {JBRuleset} from "@bananapus/core-v6/src/structs/JBRuleset.sol";
import {IJBPeerChainAdjustedAccounts} from "@bananapus/suckers-v6/src/interfaces/IJBPeerChainAdjustedAccounts.sol";
import {IJBSuckerRegistry} from "@bananapus/suckers-v6/src/interfaces/IJBSuckerRegistry.sol";
import {JBSourceContext} from "@bananapus/suckers-v6/src/structs/JBSourceContext.sol";
import {ERC2771Context} from "@openzeppelin/contracts/metatx/ERC2771Context.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {mulDiv} from "@prb/math/src/Common.sol";

import {IREVLoans} from "./interfaces/IREVLoans.sol";
import {IREVOwner} from "./interfaces/IREVOwner.sol";
import {IREVRuntime} from "./interfaces/IREVRuntime.sol";

/// @notice The upgradable execution-layer runtime hook for revnets. `REVOwner` forwards `IJBRulesetDataHook` and
/// `IJBPeerChainAdjustedAccounts` calls to each revnet's resolved runtime. At pay time, it coordinates the 721 hook
/// (NFT tier minting) with the buyback hook (secondary market swap routing) and scales weight for split deductions.
/// At cash-out time, it aggregates cross-chain total supply and surplus across all active and winding-down loan
/// contracts, grants suckers 0% tax, splits a 2.5% fee from non-sucker cash-outs with a non-zero cash-out tax, and
/// routes fee proceeds directly to this runtime's `afterCashOutRecordedWith` so `REVOwner` stays free of cash-out fee
/// custody.
/// @dev The trusted forwarder is constructor-pinned so permissionless `processHeldFeeOf` calls can be relayed through
/// ERC-2771.
contract REVRuntime is
    ERC2771Context,
    ReentrancyGuardTransient,
    IJBRulesetDataHook,
    IJBCashOutHook,
    IJBPeerChainAdjustedAccounts,
    IREVRuntime
{
    // A library that adds default safety checks to ERC20 functionality.
    using SafeERC20 for IERC20;

    //*********************************************************************//
    // --------------------------- custom errors ------------------------- //
    //*********************************************************************//

    /// @notice Thrown when `afterCashOutRecordedWith` is called by an address that is not a terminal of the project.
    error REVRuntime_CallerNotTerminal(uint256 projectId, address caller);

    /// @notice Thrown when cashing out before the revnet's cash-out delay has elapsed.
    error REVRuntime_CashOutDelayNotFinished(uint256 cashOutDelay, uint256 blockTimestamp);

    /// @notice Thrown when a loan source token has no matching accounting context on the revnet's multi terminal.
    error REVRuntime_InvalidLoanSourceToken(uint256 revnetId, address token);

    /// @notice Thrown when the native value sent does not match the forwarded fee amount being processed.
    error REVRuntime_NativeFeeValueMismatch(uint256 expected, uint256 actual);

    /// @notice Thrown when the fee revnet has no primary terminal configured for the fee token.
    error REVRuntime_NoFeeTerminal(address token);

    /// @notice Thrown when attempting to retry a held cash-out fee that has no held balance or spent zero.
    error REVRuntime_NoHeldFee(uint256 revnetId, address token, address holder);

    /// @notice Thrown when a value exceeds the peer-snapshot wire type it must fit within.
    error REVRuntime_OverflowAlert(uint256 value, uint256 limit);

    /// @notice Thrown when the buyback hook returns more cash-out hook specifications than the fee path can compose.
    error REVRuntime_TooManyBuybackHookSpecifications(uint256 count);

    /// @notice Thrown when a cross-currency local loan source returns a zero price per unit.
    error REVRuntime_ZeroPrice(uint256 revnetId, uint256 pricingCurrency, uint256 unitCurrency);

    //*********************************************************************//
    // --------------- public immutable stored properties ---------------- //
    //*********************************************************************//

    /// @notice The buyback hook used as a data hook to route payments and cash-outs through buyback pools.
    IJBBuybackHookRegistry public immutable override BUYBACK_HOOK;

    /// @notice The directory of terminals and controllers for Juicebox projects.
    IJBDirectory public immutable override DIRECTORY;

    /// @notice The Juicebox project ID of the revnet that receives cash-out fees.
    uint256 public immutable override FEE_REVNET_ID;

    /// @notice The immutable `REVOwner` contract that owns revnet NFTs and delegates hook calls to this runtime.
    IREVOwner public immutable override OWNER;

    /// @notice Deploys and tracks suckers for revnets.
    IJBSuckerRegistry public immutable override SUCKER_REGISTRY;

    //*********************************************************************//
    // --------------------- public stored properties -------------------- //
    //*********************************************************************//

    /// @notice Cash-out fees the fee revnet could not take at the time, held here until a retry succeeds.
    /// @dev Anyone can retry with `processHeldFeeOf`. A failed fee is never returned to the revnet, so the gas a
    /// holder picks for a cash out cannot waive the fee.
    /// @custom:param revnetId The ID of the revnet the fee came from.
    /// @custom:param token The token the fee is held in.
    /// @custom:param holder The holder whose cash out paid the fee, who receives the fee revnet's tokens on retry.
    mapping(uint256 revnetId => mapping(address token => mapping(address holder => uint256 amount)))
        public
        override heldFeeOf;

    /// @notice The total amount of each token currently held across all held cash-out fees.
    /// @custom:param token The token to look up.
    mapping(address token => uint256 amount) public override totalHeldFeeOf;

    //*********************************************************************//
    // -------------------------- constructor ---------------------------- //
    //*********************************************************************//

    /// @param owner The `REVOwner` contract that holds revnet NFTs and delegates runtime hook calls.
    /// @param trustedForwarder The trusted forwarder for the ERC2771Context.
    constructor(IREVOwner owner, address trustedForwarder) ERC2771Context(trustedForwarder) {
        OWNER = owner;
        BUYBACK_HOOK = owner.BUYBACK_HOOK();
        DIRECTORY = owner.DIRECTORY();
        FEE_REVNET_ID = owner.FEE_REVNET_ID();
        SUCKER_REGISTRY = owner.SUCKER_REGISTRY();
    }

    //*********************************************************************//
    // ---------------------- external transactions ---------------------- //
    //*********************************************************************//

    /// @notice Process the fee from a cash-out.
    /// @param context Cash out context passed in by the terminal.
    function afterCashOutRecordedWith(JBAfterCashOutRecordedContext calldata context)
        external
        payable
        override
        nonReentrant
    {
        // Only a registered terminal of the cash-out project may invoke this callback.
        if (!DIRECTORY.isTerminalOf({projectId: context.projectId, terminal: IJBTerminal(msg.sender)})) {
            revert REVRuntime_CallerNotTerminal({projectId: context.projectId, caller: msg.sender});
        }

        address token = context.forwardedAmount.token;
        uint256 received;
        if (token == JBConstants.NATIVE_TOKEN) {
            // Native fee processing must be value-balanced by the current call. Otherwise a caller could spend ETH
            // that was forcibly sent or accidentally stranded in this hook.
            if (msg.value != context.forwardedAmount.value) {
                revert REVRuntime_NativeFeeValueMismatch({expected: context.forwardedAmount.value, actual: msg.value});
            }
            received = msg.value;
        } else {
            if (msg.value != 0) revert REVRuntime_NativeFeeValueMismatch({expected: 0, actual: msg.value});

            if (context.forwardedAmount.value != 0) {
                // Measure the actual ERC-20 tokens received so fee-on-transfer tokens cannot over-credit `heldFeeOf`
                // or draw down balances held for other fees.
                uint256 balanceBefore = IERC20(token).balanceOf(address(this));
                IERC20(token)
                    .safeTransferFrom({from: msg.sender, to: address(this), value: context.forwardedAmount.value});
                uint256 balanceAfter = IERC20(token).balanceOf(address(this));
                received = balanceAfter > balanceBefore ? balanceAfter - balanceBefore : 0;
            }
        }
        if (received == 0) return;

        // Resolve the fee terminal safely: accept the terminal forwarded from `beforeCashOutRecordedWith` only if it
        // is a registered terminal of `FEE_REVNET_ID`, otherwise fall back to the fee revnet's primary terminal.
        IJBTerminal feeTerminal;
        if (context.hookMetadata.length == 32) {
            IJBTerminal candidate = abi.decode(context.hookMetadata, (IJBTerminal));
            if (
                address(candidate) != address(0)
                    && DIRECTORY.isTerminalOf({projectId: FEE_REVNET_ID, terminal: candidate})
            ) {
                feeTerminal = candidate;
            }
        }
        if (address(feeTerminal) == address(0)) {
            feeTerminal = DIRECTORY.primaryTerminalOf({projectId: FEE_REVNET_ID, token: token});
        }
        if (address(feeTerminal) == address(0)) revert REVRuntime_NoFeeTerminal({token: token});

        // Snapshot balance before the fee pay so any partial-fill refund (e.g. from JBRouterTerminal) is also held.
        uint256 feeBalanceBefore =
            token == JBConstants.NATIVE_TOKEN ? address(this).balance : IERC20(token).balanceOf(address(this));

        // Determine how much to pay in `msg.value` (in the native currency).
        uint256 payValue = _beforeTransferTo({to: address(feeTerminal), token: token, amount: received});

        // Pay the fee.
        uint256 unspent;
        try feeTerminal.pay{value: payValue}({
            projectId: FEE_REVNET_ID,
            token: token,
            amount: received,
            beneficiary: context.holder,
            minReturnedTokens: 0,
            memo: "",
            metadata: bytes(abi.encodePacked(context.projectId))
        }) {
            _afterTransferTo({to: address(feeTerminal), token: token});
            uint256 feeBalanceAfter =
                token == JBConstants.NATIVE_TOKEN ? address(this).balance : IERC20(token).balanceOf(address(this));
            uint256 spent = feeBalanceBefore > feeBalanceAfter ? feeBalanceBefore - feeBalanceAfter : 0;
            if (spent < received) unspent = received - spent;
        } catch (bytes memory) {
            // Clear any remaining allowance granted to the fee terminal.
            _afterTransferTo({to: address(feeTerminal), token: token});
            unspent = received;
        }

        if (unspent != 0) {
            // The fee stays here for the fee revnet until a retry succeeds. Returning it to the revnet would let the
            // gas a holder picks decide whether the fee is paid.
            heldFeeOf[context.projectId][token][context.holder] += unspent;
            totalHeldFeeOf[token] += unspent;

            emit HoldFee({
                revnetId: context.projectId, token: token, holder: context.holder, amount: unspent, caller: msg.sender
            });
        }
    }

    /// @notice Retries paying a held cash-out fee to the fee revnet.
    /// @dev Permissionless. The pay runs with no catch, so a fee revnet that still cannot take it reverts this call
    /// and the fee stays held.
    /// @param revnetId The ID of the revnet the fee came from.
    /// @param token The token the fee is held in.
    /// @param holder The holder whose cash out paid the fee.
    function processHeldFeeOf(uint256 revnetId, address token, address holder) external override nonReentrant {
        uint256 amount = heldFeeOf[revnetId][token][holder];
        if (amount == 0) revert REVRuntime_NoHeldFee({revnetId: revnetId, token: token, holder: holder});
        delete heldFeeOf[revnetId][token][holder];
        totalHeldFeeOf[token] -= amount;

        IJBTerminal feeTerminal = DIRECTORY.primaryTerminalOf({projectId: FEE_REVNET_ID, token: token});
        if (address(feeTerminal) == address(0)) revert REVRuntime_NoFeeTerminal({token: token});

        uint256 balanceBefore =
            token == JBConstants.NATIVE_TOKEN ? address(this).balance : IERC20(token).balanceOf(address(this));
        uint256 payValue = _beforeTransferTo({to: address(feeTerminal), token: token, amount: amount});

        feeTerminal.pay{value: payValue}({
            projectId: FEE_REVNET_ID,
            token: token,
            amount: amount,
            beneficiary: holder,
            minReturnedTokens: 0,
            memo: "",
            metadata: bytes(abi.encodePacked(revnetId))
        });

        _afterTransferTo({to: address(feeTerminal), token: token});

        // Re-hold any unspent residue (for example, a partial-fill refund from JBRouterTerminal) so it stays tracked.
        // Revert if nothing was spent at all.
        uint256 balanceAfter =
            token == JBConstants.NATIVE_TOKEN ? address(this).balance : IERC20(token).balanceOf(address(this));
        uint256 spent = balanceBefore > balanceAfter ? balanceBefore - balanceAfter : 0;
        if (spent == 0) revert REVRuntime_NoHeldFee({revnetId: revnetId, token: token, holder: holder});
        if (spent < amount) {
            uint256 unspent = amount - spent;
            heldFeeOf[revnetId][token][holder] += unspent;
            totalHeldFeeOf[token] += unspent;
            emit HoldFee({revnetId: revnetId, token: token, holder: holder, amount: unspent, caller: _msgSender()});
        }

        emit ProcessHeldFee({revnetId: revnetId, token: token, holder: holder, amount: spent, caller: _msgSender()});
    }

    //*********************************************************************//
    // ------------------------- external views -------------------------- //
    //*********************************************************************//

    /// @notice Hook called via `REVOwner` by the JBTerminalStore during cash-out to enforce revnet-specific tax, fee,
    /// and cross-chain aggregation logic.
    /// @dev Implements three distinct cash-out semantics:
    /// 1. Sucker cash-outs (registered bridge contracts): 0% tax using local supply/surplus only.
    /// 2. Ordinary cash-outs during the cash-out delay window: revert.
    /// 3. Ordinary cash-outs after delay: aggregate cross-chain state when `scopeCashOutsToLocalBalances` is false,
    ///    route through the buyback hook, and split a 2.5% fee routed directly to this runtime's
    ///    `afterCashOutRecordedWith`.
    /// @param context Standard Juicebox cash-out context. See `JBBeforeCashOutRecordedContext`.
    /// @return cashOutTaxRate The cash-out tax rate, which influences the amount of terminal tokens reclaimed.
    /// @return cashOutCount The number of revnet tokens to cash out.
    /// @return totalSupply The total token supply across all chains (for both proportional reclaim and tax).
    /// @return effectiveSurplusValue The global surplus across all chains for proportional reclaim.
    /// @return hookSpecifications The amount of funds and data to send to cash-out hooks.
    function beforeCashOutRecordedWith(JBBeforeCashOutRecordedContext calldata context)
        external
        view
        override
        returns (
            uint256 cashOutTaxRate,
            uint256 cashOutCount,
            uint256 totalSupply,
            uint256 effectiveSurplusValue,
            JBCashOutHookSpecification[] memory hookSpecifications
        )
    {
        // Treat outstanding local loans across all active and winding-down loan contracts as temporarily off-terminal
        // revnet assets. Borrowed funds are owed back to the revnet, while burned loan collateral can be re-minted on
        // repayment, so both affect fair cash-out math.
        (uint256 totalBorrowed, uint256 totalCollateral) = _localLoanStateOf({
            revnetId: context.projectId, decimals: context.surplus.decimals, currency: context.surplus.currency
        });

        // Start with local supply and surplus (including collateral and borrowed amounts).
        totalSupply = context.totalSupply + totalCollateral;
        effectiveSurplusValue = context.surplus.value + totalBorrowed;

        // If the cash-out is from a sucker, return the full cash-out amount without taxes or fees.
        // Sucker cash-outs use local backing only so cross-chain rebalancing arbitrage can prime new chains and
        // equalize per-chain backing divergence.
        if (_isSuckerOf({revnetId: context.projectId, addr: context.holder})) {
            return (0, context.cashOutCount, totalSupply, effectiveSurplusValue, hookSpecifications);
        }

        // Keep a reference to the cash-out delay of the revnet.
        uint256 cashOutDelay = OWNER.cashOutDelayOf(context.projectId);

        // Enforce the cash-out delay on ordinary cash-outs.
        // forge-lint: disable-next-line(block-timestamp)
        if (cashOutDelay > block.timestamp) {
            revert REVRuntime_CashOutDelayNotFinished({cashOutDelay: cashOutDelay, blockTimestamp: block.timestamp});
        }

        // Get the terminal that will receive the cash-out fee.
        IJBTerminal feeTerminal = DIRECTORY.primaryTerminalOf({projectId: FEE_REVNET_ID, token: context.surplus.token});

        // If the ruleset aggregates cross-chain state, add remote supply and surplus.
        if (!context.scopeCashOutsToLocalBalances) {
            totalSupply += SUCKER_REGISTRY.remoteTotalSupplyOf(context.projectId);
            effectiveSurplusValue += SUCKER_REGISTRY.totalRemoteSurplusOf({
                projectId: context.projectId,
                decimals: context.surplus.decimals,
                currency: uint256(context.surplus.currency)
            });
        }

        // If there is no cash-out tax, no fee terminal, or a feeless beneficiary (e.g. the router terminal routing
        // value between projects), proxy to the buyback hook with our totalSupply and effectiveSurplusValue.
        if (context.cashOutTaxRate == 0 || address(feeTerminal) == address(0) || context.beneficiaryIsFeeless) {
            JBBeforeCashOutRecordedContext memory routedContext = context;
            routedContext.totalSupply = totalSupply;
            routedContext.surplus.value = effectiveSurplusValue;
            (cashOutTaxRate, cashOutCount,,, hookSpecifications) = BUYBACK_HOOK.beforeCashOutRecordedWith(routedContext);
            return (cashOutTaxRate, cashOutCount, totalSupply, effectiveSurplusValue, hookSpecifications);
        }

        // Split the cashed-out tokens into a fee portion and a non-fee portion.
        uint256 feeCashOutCount = JBFees.standardFeeAmountFrom(context.cashOutCount);
        uint256 nonFeeCashOutCount = context.cashOutCount - feeCashOutCount;

        // Compute the gross (effective-surplus) reclaim and fee amounts.
        uint256 postFeeReclaimedAmount = JBCashOuts.cashOutFrom({
            surplus: effectiveSurplusValue,
            cashOutCount: nonFeeCashOutCount,
            totalSupply: totalSupply,
            cashOutTaxRate: context.cashOutTaxRate
        });
        uint256 feeAmount = JBCashOuts.cashOutFrom({
            surplus: effectiveSurplusValue > postFeeReclaimedAmount
                ? effectiveSurplusValue - postFeeReclaimedAmount
                : 0,
            cashOutCount: feeCashOutCount,
            totalSupply: totalSupply - nonFeeCashOutCount,
            cashOutTaxRate: context.cashOutTaxRate
        });

        // Snapshot the unscaled reclaim before local-liquidity proportional scaling mutates it.
        uint256 unscaledReclaim = postFeeReclaimedAmount;

        // If the gross outflow exceeds local terminal liquidity, scale reclaim and fee proportionally so the fee is
        // preserved instead of being capped to zero when the reclaim alone consumes all local surplus.
        uint256 grossOutflow = postFeeReclaimedAmount + feeAmount;
        if (grossOutflow > context.surplus.value) {
            if (grossOutflow == 0) {
                postFeeReclaimedAmount = 0;
                feeAmount = 0;
            } else {
                uint256 localSurplus = context.surplus.value;
                postFeeReclaimedAmount = mulDiv({x: postFeeReclaimedAmount, y: localSurplus, denominator: grossOutflow});
                feeAmount = mulDiv({x: feeAmount, y: localSurplus, denominator: grossOutflow});
            }
        }

        // Build a context for the buyback hook using the non-fee token count and the surplus that produces the
        // locally-capped direct reclaim.
        uint256 buybackSurplus = effectiveSurplusValue;
        if (postFeeReclaimedAmount != unscaledReclaim && unscaledReclaim != 0) {
            buybackSurplus = mulDiv({x: effectiveSurplusValue, y: postFeeReclaimedAmount, denominator: unscaledReclaim});
        }

        JBBeforeCashOutRecordedContext memory buybackHookContext = context;
        buybackHookContext.cashOutCount = nonFeeCashOutCount;
        buybackHookContext.totalSupply = totalSupply;
        buybackHookContext.surplus.value = buybackSurplus;

        // Let the buyback hook adjust the cash-out parameters and optionally return a hook specification.
        JBCashOutHookSpecification[] memory buybackHookSpecifications;
        (cashOutTaxRate, cashOutCount,,, buybackHookSpecifications) =
            BUYBACK_HOOK.beforeCashOutRecordedWith(buybackHookContext);

        // If the fee rounds down to zero, return the buyback hook's response directly.
        if (feeAmount == 0) {
            return (cashOutTaxRate, cashOutCount, totalSupply, effectiveSurplusValue, buybackHookSpecifications);
        }

        // Cap the store-facing surplus so the store-side reclaim leaves room for the fee within local surplus.
        uint256 reclaimCap = context.surplus.value - feeAmount;
        if (unscaledReclaim > reclaimCap) {
            effectiveSurplusValue = mulDiv({x: effectiveSurplusValue, y: reclaimCap, denominator: unscaledReclaim});
        }

        // Build a hook spec that routes the fee amount directly to this runtime's `afterCashOutRecordedWith`, keeping
        // `REVOwner` free of cash-out fee custody.
        JBCashOutHookSpecification memory feeSpec = JBCashOutHookSpecification({
            hook: IJBCashOutHook(address(this)), noop: false, amount: feeAmount, metadata: abi.encode(feeTerminal)
        });

        // The fee path preserves one buyback cash-out spec ahead of its fee spec.
        if (buybackHookSpecifications.length > 1) {
            revert REVRuntime_TooManyBuybackHookSpecifications({count: buybackHookSpecifications.length});
        }

        // Compose the final hook specifications: buyback spec (if any) + fee spec.
        if (buybackHookSpecifications.length > 0) {
            hookSpecifications = new JBCashOutHookSpecification[](2);
            hookSpecifications[0] = buybackHookSpecifications[0];
            hookSpecifications[1] = feeSpec;
        } else {
            hookSpecifications = new JBCashOutHookSpecification[](1);
            hookSpecifications[0] = feeSpec;
        }

        return (cashOutTaxRate, cashOutCount, totalSupply, effectiveSurplusValue, hookSpecifications);
    }

    /// @notice Called before a payment is recorded. Coordinates the 721 hook (NFT tier minting with split deductions)
    /// with the buyback hook (which may route funds through a Uniswap pool for a better token price). Merges their
    /// hook specifications and scales the minting weight so payers only receive tokens proportional to funds entering
    /// the project (not the split portion).
    /// @dev Part of `IJBRulesetDataHook`. The 721 hook spec comes first in the returned array.
    /// @param context Standard Juicebox payment context. See `JBBeforePayRecordedContext`.
    /// @return weight The weight which revnet tokens are minted relative to.
    /// @return hookSpecifications Amounts (out of what's paid in) to send to pay hooks instead of adding to the
    /// revnet.
    function beforePayRecordedWith(JBBeforePayRecordedContext calldata context)
        external
        view
        override
        returns (uint256 weight, JBPayHookSpecification[] memory hookSpecifications)
    {
        // Get the 721 hook's spec and total split amount.
        IJB721TiersHook tiered721Hook = OWNER.tiered721HookOf(context.projectId);
        JBPayHookSpecification memory tiered721HookSpec;
        uint256 totalSplitAmount;
        bool usesTiered721Hook = address(tiered721Hook) != address(0);
        if (usesTiered721Hook) {
            JBPayHookSpecification[] memory specs;
            (, specs) = IJBRulesetDataHook(address(tiered721Hook)).beforePayRecordedWith(context);
            // The 721 hook returns a single spec (itself) whose amount is the total split amount.
            if (specs.length > 0) {
                tiered721HookSpec = specs[0];
                totalSplitAmount = tiered721HookSpec.amount;
            }
        }

        // The amount entering the project after tier splits.
        uint256 projectAmount = totalSplitAmount >= context.amount.value ? 0 : context.amount.value - totalSplitAmount;

        // Get the buyback hook's weight and specs. Reduce the amount so it only considers funds entering the project.
        JBPayHookSpecification[] memory buybackHookSpecs;
        {
            JBBeforePayRecordedContext memory buybackHookContext = context;
            buybackHookContext.amount.value = projectAmount;
            (weight, buybackHookSpecs) = BUYBACK_HOOK.beforePayRecordedWith(buybackHookContext);
        }

        // Scale the buyback hook's weight for splits so the terminal mints tokens only for the project's share.
        if (projectAmount == 0) {
            weight = 0;
        } else if (projectAmount < context.amount.value) {
            weight = mulDiv({x: weight, y: projectAmount, denominator: context.amount.value});
        }

        // Merge hook specifications: 721 hook spec first, then buyback hook spec.
        bool usesBuybackHook = buybackHookSpecs.length > 0;
        hookSpecifications = new JBPayHookSpecification[]((usesTiered721Hook ? 1 : 0) + (usesBuybackHook ? 1 : 0));

        if (usesTiered721Hook) hookSpecifications[0] = tiered721HookSpec;
        if (usesBuybackHook) hookSpecifications[usesTiered721Hook ? 1 : 0] = buybackHookSpecs[0];
    }

    /// @notice Returns whether an address may mint a revnet's tokens on-demand. Grants permission to: all active and
    /// winding-down loan contracts for the revnet (re-mint collateral on repayment), buyback hook and its delegates
    /// (mint tokens from pool swaps), and suckers (mint bridged tokens on the destination chain).
    /// @dev Part of `IJBRulesetDataHook`.
    /// @param revnetId The ID of the revnet to check.
    /// @param ruleset The ruleset to check against.
    /// @param addr The address to check.
    /// @return flag A flag indicating whether the address has permission to mint the revnet's tokens on-demand.
    function hasMintPermissionFor(
        uint256 revnetId,
        JBRuleset calldata ruleset,
        address addr
    )
        external
        view
        override
        returns (bool flag)
    {
        if (
            addr == address(BUYBACK_HOOK)
                || BUYBACK_HOOK.hasMintPermissionFor({projectId: revnetId, ruleset: ruleset, addr: addr})
                || _isSuckerOf({revnetId: revnetId, addr: addr})
        ) {
            return true;
        }

        IREVLoans[] memory allLoans = OWNER.allLoansOf(revnetId);
        for (uint256 i; i < allLoans.length;) {
            if (addr == address(allLoans[i])) return true;
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Adjusts local accounts for outstanding loans across all active and winding-down loan contracts when
    /// reporting peer-chain state.
    /// @dev Aggregates `totalCollateralOf` and folds `totalBorrowedFrom` per unique `sourceToken` across every loan
    /// contract returned by `OWNER.allLoansOf(revnetId)` so peer-chain contexts remain deduplicated even while an
    /// older `REVLoans` instance winds down alongside a newer one.
    /// @param revnetId The ID of the revnet to snapshot.
    /// @return supply The loan-collateral supply to include in the peer snapshot.
    /// @return contexts One deduplicated entry per loan source token with outstanding debt, as both surplus and
    /// balance.
    function peerChainAdjustedAccountsOf(uint256 revnetId)
        external
        view
        override
        returns (uint256 supply, JBSourceContext[] memory contexts)
    {
        IREVLoans[] memory allLoans = OWNER.allLoansOf(revnetId);
        if (allLoans.length == 0) return (0, new JBSourceContext[](0));

        // Gather collateral supply and source-token lists across every deployed loan contract.
        address[][] memory loanSources = new address[][](allLoans.length);
        uint256 maxUniqueSources;
        for (uint256 l; l < allLoans.length;) {
            IREVLoans loans = allLoans[l];
            if (address(loans) != address(0) && address(loans).code.length != 0) {
                supply += loans.totalCollateralOf(revnetId);
                address[] memory sources = loans.loanSourceTokensOf(revnetId);
                loanSources[l] = sources;
                maxUniqueSources += sources.length;
            }
            unchecked {
                ++l;
            }
        }

        if (maxUniqueSources == 0) return (supply, new JBSourceContext[](0));

        // Fold outstanding debt per unique source token across all loan contracts so duplicate source tokens from
        // winding-down and active loan contracts produce one combined context.
        address[] memory uniqueTokens = new address[](maxUniqueSources);
        uint256[] memory uniqueDebts = new uint256[](maxUniqueSources);
        uint256 uniqueCount;

        for (uint256 l; l < allLoans.length;) {
            address[] memory sources = loanSources[l];
            if (sources.length != 0) {
                IREVLoans loans = allLoans[l];
                for (uint256 i; i < sources.length;) {
                    address sourceToken = sources[i];
                    uint256 tokensLoaned = loans.totalBorrowedFrom({revnetId: revnetId, token: sourceToken});
                    if (tokensLoaned != 0) {
                        bool found;
                        for (uint256 k; k < uniqueCount;) {
                            if (uniqueTokens[k] == sourceToken) {
                                uniqueDebts[k] += tokensLoaned;
                                found = true;
                                break;
                            }
                            unchecked {
                                ++k;
                            }
                        }
                        if (!found) {
                            uniqueTokens[uniqueCount] = sourceToken;
                            uniqueDebts[uniqueCount] = tokensLoaned;
                            unchecked {
                                ++uniqueCount;
                            }
                        }
                    }
                    unchecked {
                        ++i;
                    }
                }
            }
            unchecked {
                ++l;
            }
        }

        contexts = new JBSourceContext[](uniqueCount);
        if (uniqueCount == 0) return (supply, contexts);

        IJBTerminal multiTerminal = OWNER.multiTerminalOf(revnetId);
        for (uint256 i; i < uniqueCount;) {
            address sourceToken = uniqueTokens[i];
            uint256 totalDebt = uniqueDebts[i];

            // Loan sources live as accounting contexts on the revnet's active multi terminal; the declared decimals
            // are carried verbatim so the receiving chain can match the context to its same-asset local one.
            JBAccountingContext memory sourceContext =
                multiTerminal.accountingContextForTokenOf({projectId: revnetId, token: sourceToken});
            if (sourceContext.token != sourceToken) {
                revert REVRuntime_InvalidLoanSourceToken({revnetId: revnetId, token: sourceToken});
            }

            // Peer snapshots carry debt in uint128 fields. Revert instead of wrapping debt that cannot be represented.
            if (totalDebt > type(uint128).max) {
                revert REVRuntime_OverflowAlert({value: totalDebt, limit: type(uint128).max});
            }

            // forge-lint: disable-next-line(unsafe-typecast)
            uint128 debt = uint128(totalDebt);
            contexts[i] = JBSourceContext({
                token: bytes32(uint256(uint160(sourceToken))),
                decimals: sourceContext.decimals,
                surplus: debt,
                balance: debt
            });
            unchecked {
                ++i;
            }
        }
    }

    //*********************************************************************//
    // -------------------------- public views --------------------------- //
    //*********************************************************************//

    /// @notice Indicates if this contract adheres to the specified interface.
    /// @dev See `IERC165.supportsInterface`.
    /// @param interfaceId The interface ID to check.
    /// @return flag A flag indicating whether the interface is supported.
    function supportsInterface(bytes4 interfaceId) public view virtual override returns (bool flag) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(IREVRuntime).interfaceId
            || interfaceId == type(IJBRulesetDataHook).interfaceId || interfaceId == type(IJBCashOutHook).interfaceId
            || interfaceId == type(IJBPeerChainAdjustedAccounts).interfaceId;
    }

    //*********************************************************************//
    // ---------------------- internal transactions ---------------------- //
    //*********************************************************************//

    /// @notice Clears any token allowance granted by `_beforeTransferTo`.
    /// @param to The address that was approved by `_beforeTransferTo`.
    /// @param token The token whose allowance should be revoked.
    function _afterTransferTo(address to, address token) internal {
        if (token == JBConstants.NATIVE_TOKEN) return;
        IERC20(token).forceApprove({spender: to, value: 0});
    }

    /// @notice Logic to trigger before transferring tokens from this contract.
    /// @param to The address to transfer to.
    /// @param token The token to transfer.
    /// @param amount The number of tokens to transfer, as a fixed point number with the same number of decimals as
    /// the token specifies.
    /// @return payValue The value to attach to the transaction.
    function _beforeTransferTo(address to, address token, uint256 amount) internal returns (uint256) {
        // If the token is the native token, no allowance needed.
        if (token == JBConstants.NATIVE_TOKEN) return amount;
        IERC20(token).safeIncreaseAllowance({spender: to, value: amount});
        return 0;
    }

    //*********************************************************************//
    // -------------------------- internal views ------------------------- //
    //*********************************************************************//

    /// @notice A flag indicating whether an address is a revnet's sucker.
    /// @param revnetId The ID of the revnet to check.
    /// @param addr The address to check.
    /// @return isSucker A flag indicating whether the address is one of the revnet's suckers.
    function _isSuckerOf(uint256 revnetId, address addr) internal view returns (bool) {
        return SUCKER_REGISTRY.isSuckerOf({projectId: revnetId, addr: addr});
    }

    /// @notice Total outstanding local loan debt and collateral for a revnet across all active and winding-down loan
    /// contracts.
    /// @dev This is included in cash-out math because borrowed funds are still owed to the revnet and collateral can
    /// re-enter supply when the loan is repaid.
    /// @param revnetId The ID of the revnet to check.
    /// @param decimals The decimals to use for the resulting fixed point debt value.
    /// @param currency The currency to denominate the resulting debt value in.
    /// @return borrowedAmount The local outstanding loan debt converted into `currency`.
    /// @return collateralCount The local burned loan collateral count.
    function _localLoanStateOf(
        uint256 revnetId,
        uint256 decimals,
        uint256 currency
    )
        internal
        view
        returns (uint256 borrowedAmount, uint256 collateralCount)
    {
        IREVLoans[] memory allLoans = OWNER.allLoansOf(revnetId);
        if (allLoans.length == 0) return (0, 0);

        IJBTerminal multiTerminal;

        for (uint256 l; l < allLoans.length;) {
            IREVLoans loans = allLoans[l];
            if (address(loans) != address(0) && address(loans).code.length != 0) {
                collateralCount += loans.totalCollateralOf(revnetId);

                address[] memory sources = loans.loanSourceTokensOf(revnetId);
                for (uint256 i; i < sources.length;) {
                    address sourceToken = sources[i];
                    uint256 tokensLoaned = loans.totalBorrowedFrom({revnetId: revnetId, token: sourceToken});
                    if (tokensLoaned != 0) {
                        if (address(multiTerminal) == address(0)) {
                            multiTerminal = OWNER.multiTerminalOf(revnetId);
                        }

                        JBAccountingContext memory sourceContext =
                            multiTerminal.accountingContextForTokenOf({projectId: revnetId, token: sourceToken});
                        if (sourceContext.token != sourceToken) {
                            revert REVRuntime_InvalidLoanSourceToken({revnetId: revnetId, token: sourceToken});
                        }

                        // Normalize each source from its native token decimals into the caller's requested decimals.
                        uint256 normalizedTokens;
                        if (sourceContext.decimals > decimals) {
                            normalizedTokens = tokensLoaned / (10 ** (sourceContext.decimals - decimals));
                        } else if (sourceContext.decimals < decimals) {
                            normalizedTokens = tokensLoaned * (10 ** (decimals - sourceContext.decimals));
                        } else {
                            normalizedTokens = tokensLoaned;
                        }

                        if (sourceContext.currency == currency) {
                            borrowedAmount += normalizedTokens;
                        } else {
                            // Convert source-token debt into the requested currency using that loan contract's prices.
                            uint256 pricePerUnit = loans.PRICES()
                                .pricePerUnitOf({
                                projectId: revnetId,
                                pricingCurrency: sourceContext.currency,
                                unitCurrency: currency,
                                decimals: decimals
                            });
                            // A zero denominator would either panic or hide outstanding debt. Revert so cash-out math
                            // does not undercount local loans.
                            if (pricePerUnit == 0) {
                                revert REVRuntime_ZeroPrice({
                                    revnetId: revnetId, pricingCurrency: sourceContext.currency, unitCurrency: currency
                                });
                            }

                            borrowedAmount += mulDiv({
                                x: normalizedTokens, y: 10 ** decimals, denominator: pricePerUnit
                            });
                        }
                    }
                    unchecked {
                        ++i;
                    }
                }
            }
            unchecked {
                ++l;
            }
        }
    }

    /// @notice Accepts native tokens refunded during fee payments (for example, partial-fill refunds from
    /// `JBRouterTerminal`).
    receive() external payable {}
}
