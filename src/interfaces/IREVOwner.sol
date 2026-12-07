// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import {IJB721TiersHook} from "@bananapus/721-hook-v6/src/interfaces/IJB721TiersHook.sol";
import {IJBBuybackHookRegistry} from "@bananapus/buyback-hook-v6/src/interfaces/IJBBuybackHookRegistry.sol";
import {IJBController} from "@bananapus/core-v6/src/interfaces/IJBController.sol";
import {IJBDirectory} from "@bananapus/core-v6/src/interfaces/IJBDirectory.sol";
import {IJBPermissions} from "@bananapus/core-v6/src/interfaces/IJBPermissions.sol";
import {IJBProjects} from "@bananapus/core-v6/src/interfaces/IJBProjects.sol";
import {IJBTerminal} from "@bananapus/core-v6/src/interfaces/IJBTerminal.sol";
import {IJBSuckerRegistry} from "@bananapus/suckers-v6/src/interfaces/IJBSuckerRegistry.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

import {REVDefaultRuntimeSegment} from "../structs/REVDefaultRuntimeSegment.sol";
import {REVOwnerRevnetInit} from "../structs/REVOwnerRevnetInit.sol";
import {IREVDeployer} from "./IREVDeployer.sol";
import {IREVLoans} from "./IREVLoans.sol";
import {IREVRuntime} from "./IREVRuntime.sol";

/// @notice The on-chain owner of revnet Juicebox project NFTs, stable `dataHook` shell, protocol allowlist registry,
/// and operator-executed execution-layer upgrade router.
interface IREVOwner {
    /// @notice Emitted when a controller is added to the allowlist.
    /// @param controller The controller that was allowed.
    /// @param caller The address that allowed the controller.
    event AllowController(IERC165 indexed controller, address caller);

    /// @notice Emitted when a loans contract is added to the allowlist.
    /// @param loans The loans contract that was allowed.
    /// @param caller The address that allowed the loans contract.
    event AllowLoans(IREVLoans indexed loans, address caller);

    /// @notice Emitted when a runtime implementation is added to the allowlist.
    /// @param runtime The runtime that was allowed.
    /// @param caller The address that allowed the runtime.
    event AllowRuntime(IREVRuntime indexed runtime, address caller);

    /// @notice Emitted when a terminal is added to the allowlist.
    /// @param terminal The terminal that was allowed.
    /// @param caller The address that allowed the terminal.
    event AllowTerminal(IJBTerminal indexed terminal, address caller);

    /// @notice Emitted when tokens are auto-issued for a beneficiary during a stage.
    /// @param revnetId The ID of the revnet.
    /// @param stageId The ID of the stage.
    /// @param beneficiary The address receiving the auto-issued tokens.
    /// @param count The number of tokens auto-issued.
    /// @param caller The address that triggered the auto-issuance.
    event AutoIssue(
        uint256 indexed revnetId, uint256 indexed stageId, address indexed beneficiary, uint256 count, address caller
    );

    /// @notice Emitted when held tokens are burned from this contract.
    /// @param revnetId The ID of the revnet whose tokens were burned.
    /// @param count The number of tokens burned.
    /// @param caller The address that triggered the burn.
    event BurnHeldTokens(uint256 indexed revnetId, uint256 count, address caller);

    /// @notice Emitted when a controller is removed from the allowlist.
    /// @param controller The controller that was disallowed.
    /// @param caller The address that disallowed the controller.
    event DisallowController(IERC165 indexed controller, address caller);

    /// @notice Emitted when a loans contract is removed from the allowlist.
    /// @param loans The loans contract that was disallowed.
    /// @param caller The address that disallowed the loans contract.
    event DisallowLoans(IREVLoans indexed loans, address caller);

    /// @notice Emitted when a runtime implementation is removed from the allowlist.
    /// @param runtime The runtime that was disallowed.
    /// @param caller The address that disallowed the runtime.
    event DisallowRuntime(IREVRuntime indexed runtime, address caller);

    /// @notice Emitted when a terminal is removed from the allowlist.
    /// @param terminal The terminal that was disallowed.
    /// @param caller The address that disallowed the terminal.
    event DisallowTerminal(IJBTerminal indexed terminal, address caller);

    /// @notice Emitted once when a revnet's initial state is bound on this contract.
    /// @param revnetId The ID of the revnet that was initialized.
    /// @param caller The address that initialized the revnet (always the canonical deployer).
    event InitializeRevnet(uint256 indexed revnetId, address caller);

    /// @notice Emitted when a revnet's operator migrates the revnet to a new allowlisted controller.
    /// @param revnetId The ID of the revnet.
    /// @param fromController The controller being replaced.
    /// @param toController The new controller.
    /// @param caller The operator that executed the migration.
    event MigrateController(
        uint256 indexed revnetId, IERC165 indexed fromController, IERC165 indexed toController, address caller
    );

    /// @notice Emitted when a revnet's operator migrates the revnet's primary multi terminal.
    /// @param revnetId The ID of the revnet.
    /// @param fromTerminal The previous multi terminal.
    /// @param toTerminal The new multi terminal.
    /// @param caller The operator that executed the migration.
    event MigrateTerminal(
        uint256 indexed revnetId, IJBTerminal indexed fromTerminal, IJBTerminal indexed toTerminal, address caller
    );

    /// @notice Emitted when a fully wound-down prior loans contract is pruned for a revnet.
    /// @param revnetId The ID of the revnet.
    /// @param loans The pruned prior loans contract.
    /// @param caller The address that triggered the prune.
    event PrunePriorLoans(uint256 indexed revnetId, IREVLoans indexed loans, address caller);

    /// @notice Emitted when the operator of a revnet is replaced.
    /// @param revnetId The ID of the revnet.
    /// @param newOperator The address of the new operator.
    /// @param caller The address that replaced the operator.
    event ReplaceOperator(uint256 indexed revnetId, address indexed newOperator, address caller);

    /// @notice Emitted when the protocol-wide default runtime for future revnets is updated.
    /// @param runtime The new default runtime.
    /// @param caller The admin that updated the default runtime.
    event SetDefaultRuntime(IREVRuntime indexed runtime, address caller);

    /// @notice Emitted when a revnet's operator updates the revnet's active loans contract.
    /// @param revnetId The ID of the revnet.
    /// @param previousLoans The previous active loans contract.
    /// @param newLoans The new active loans contract.
    /// @param caller The operator that executed the upgrade.
    event SetLoans(
        uint256 indexed revnetId, IREVLoans indexed previousLoans, IREVLoans indexed newLoans, address caller
    );

    /// @notice Emitted when a revnet's operator sets an explicit runtime for the revnet.
    /// @param revnetId The ID of the revnet.
    /// @param runtime The runtime assigned to the revnet.
    /// @param caller The operator that set the runtime.
    event SetRuntime(uint256 indexed revnetId, IREVRuntime indexed runtime, address caller);

    /// @notice Emitted when residual funds on a retired terminal are swept to the revnet's active multi terminal.
    /// @param revnetId The ID of the revnet.
    /// @param priorTerminal The retired terminal whose balance was swept.
    /// @param toTerminal The active multi terminal that received the balance.
    /// @param token The token whose balance was swept.
    /// @param balance The amount of tokens swept.
    /// @param caller The address that triggered the sweep.
    event SweepPriorTerminal(
        uint256 indexed revnetId,
        IJBTerminal indexed priorTerminal,
        IJBTerminal indexed toTerminal,
        address token,
        uint256 balance,
        address caller
    );

    /// @notice The buyback hook used as a data hook to route payments through buyback pools.
    /// @return The buyback hook registry instance.
    function BUYBACK_HOOK() external view returns (IJBBuybackHookRegistry);

    /// @notice The initial canonical controller cached from the deployer.
    /// @return The controller instance.
    function CONTROLLER() external view returns (IJBController);

    /// @notice The directory of terminals and controllers for Juicebox projects.
    /// @return The directory instance.
    function DIRECTORY() external view returns (IJBDirectory);

    /// @notice The Juicebox project ID of the revnet that receives cash-out fees.
    /// @return The fee revnet's Juicebox project ID.
    function FEE_REVNET_ID() external view returns (uint256);

    /// @notice The initial default loan contract used by revnets before any per-revnet loans upgrade.
    /// @return The initial loan contract instance.
    function LOANS() external view returns (IREVLoans);

    /// @notice The permissions registry used to grant operator authority over revnets.
    /// @return The permissions instance.
    function PERMISSIONS() external view returns (IJBPermissions);

    /// @notice The Juicebox project NFT contract.
    /// @return The projects instance.
    function PROJECTS() external view returns (IJBProjects);

    /// @notice The registry that deploys and tracks suckers for revnets.
    /// @return The sucker registry instance.
    function SUCKER_REGISTRY() external view returns (IJBSuckerRegistry);

    /// @notice Returns the active loans contract followed by all winding-down prior loans contracts for a revnet.
    /// @param revnetId The ID of the revnet.
    /// @return allLoans All active and prior loans contracts for the revnet.
    function allLoansOf(uint256 revnetId) external view returns (IREVLoans[] memory allLoans);

    /// @notice The amount of project tokens to auto-issue at a given stage to a given beneficiary.
    /// @param revnetId The ID of the revnet.
    /// @param stageId The ID of the stage.
    /// @param beneficiary The address that will receive the auto-issued tokens.
    /// @return The number of tokens available to auto-issue.
    function amountToAutoIssue(uint256 revnetId, uint256 stageId, address beneficiary) external view returns (uint256);

    /// @notice The timestamp at which cash-outs become available for a specific revnet's participants.
    /// @param revnetId The ID of the revnet.
    /// @return The cash-out delay timestamp (0 if no delay applies).
    function cashOutDelayOf(uint256 revnetId) external view returns (uint256);

    /// @notice The protocol-wide default runtime used for revnets created after `defaultRuntimeProjectIdThreshold`.
    /// @return The current default runtime.
    function defaultRuntime() external view returns (IREVRuntime);

    /// @notice The segment of the default-runtime history at the given index, in chronological order.
    /// @param index The history index. Reverts on out-of-bounds.
    /// @return segment The segment at that index.
    function defaultRuntimeHistoryAt(uint256 index) external view returns (REVDefaultRuntimeSegment memory segment);

    /// @notice The number of segments in the default-runtime history.
    /// @return length The number of historical default-runtime segments.
    function defaultRuntimeHistoryLength() external view returns (uint256 length);

    /// @notice The project ID threshold at or below which historical cohort defaults apply instead of `defaultRuntime`.
    /// @return The project ID threshold.
    function defaultRuntimeProjectIdThreshold() external view returns (uint256);

    /// @notice The canonical deployer that initializes revnet state.
    /// @return The revnet deployer instance.
    function deployer() external view returns (IREVDeployer);

    /// @notice Whether a controller is allowlisted for operator-executed migrations.
    /// @param controller The controller to check.
    /// @return Whether the controller is allowed.
    function isControllerAllowed(IERC165 controller) external view returns (bool);

    /// @notice Whether a loans contract is allowlisted for operator-executed upgrades.
    /// @param loans The loans contract to check.
    /// @return Whether the loans contract is allowed.
    function isLoansAllowed(IREVLoans loans) external view returns (bool);

    /// @notice Whether an address holds a revnet's operator permissions.
    /// @param revnetId The ID of the revnet.
    /// @param addr The address to check.
    /// @return A flag indicating whether the address is the revnet's operator.
    function isOperatorOf(uint256 revnetId, address addr) external view returns (bool);

    /// @notice Whether a runtime implementation is allowlisted for operator-executed upgrades.
    /// @param runtime The runtime to check.
    /// @return Whether the runtime is allowed.
    function isRuntimeAllowed(IREVRuntime runtime) external view returns (bool);

    /// @notice Whether a terminal is allowlisted for operator-executed migrations.
    /// @param terminal The terminal to check.
    /// @return Whether the terminal is allowed.
    function isTerminalAllowed(IJBTerminal terminal) external view returns (bool);

    /// @notice Returns the active loans contract for a revnet, falling back to `LOANS` if none was set explicitly.
    /// @param revnetId The ID of the revnet.
    /// @return The active loans contract for the revnet.
    function loansOf(uint256 revnetId) external view returns (IREVLoans);

    /// @notice Returns the active canonical multi terminal for a revnet, falling back to `deployer.MULTI_TERMINAL()`.
    /// @param revnetId The ID of the revnet.
    /// @return The active multi terminal for the revnet.
    function multiTerminalOf(uint256 revnetId) external view returns (IJBTerminal);

    /// @notice Returns the winding-down prior loans contracts still holding active collateral for a revnet.
    /// @param revnetId The ID of the revnet.
    /// @return The array of prior loans contracts.
    function priorLoansOf(uint256 revnetId) external view returns (IREVLoans[] memory);

    /// @notice Returns the retired multi terminals previously used by a revnet whose residual balances can still be
    /// swept to the active multi terminal.
    /// @param revnetId The ID of the revnet.
    /// @return The array of prior terminals.
    function priorTerminalsOf(uint256 revnetId) external view returns (IJBTerminal[] memory);

    /// @notice Returns the resolved runtime for a revnet: explicit pin if set, otherwise the cohort default.
    /// @param revnetId The ID of the revnet.
    /// @return The resolved runtime, or address(0) if none applies.
    function runtimeOf(uint256 revnetId) external view returns (IREVRuntime);

    /// @notice The tiered ERC-721 hook deployed for a revnet (if any).
    /// @param revnetId The ID of the revnet.
    /// @return The tiered ERC-721 hook instance.
    function tiered721HookOf(uint256 revnetId) external view returns (IJB721TiersHook);

    /// @notice Add a controller to the allowlist so revnet operators can migrate to it.
    /// @param controller The controller to allow.
    function allowController(IERC165 controller) external;

    /// @notice Add a loans contract to the allowlist so revnet operators can upgrade to it.
    /// @param loans The loans contract to allow.
    function allowLoans(IREVLoans loans) external;

    /// @notice Add a runtime implementation to the allowlist so revnet operators can upgrade to it.
    /// @param runtime The runtime to allow.
    function allowRuntime(IREVRuntime runtime) external;

    /// @notice Add a terminal to the allowlist so revnet operators can migrate to it.
    /// @param terminal The terminal to allow.
    function allowTerminal(IJBTerminal terminal) external;

    /// @notice Auto-mint a revnet's tokens from a stage for a beneficiary.
    /// @dev Permissionless once the stage has started.
    /// @param revnetId The ID of the revnet to auto-mint tokens for.
    /// @param stageId The ID of the ruleset stage to auto-mint tokens from.
    /// @param beneficiary The address to send auto-minted tokens to.
    function autoIssueFor(uint256 revnetId, uint256 stageId, address beneficiary) external;

    /// @notice Burn any of a revnet's project tokens that have accumulated on this contract.
    /// @param revnetId The ID of the revnet to burn tokens for.
    function burnHeldTokensOf(uint256 revnetId) external;

    /// @notice Remove a controller from the allowlist.
    /// @param controller The controller to disallow.
    function disallowController(IERC165 controller) external;

    /// @notice Remove a loans contract from the allowlist.
    /// @param loans The loans contract to disallow.
    function disallowLoans(IREVLoans loans) external;

    /// @notice Remove a runtime implementation from the allowlist. Reverts if it is the current default runtime.
    /// @param runtime The runtime to disallow.
    function disallowRuntime(IREVRuntime runtime) external;

    /// @notice Remove a terminal from the allowlist.
    /// @param terminal The terminal to disallow.
    function disallowTerminal(IJBTerminal terminal) external;

    /// @notice Bind every piece of revnet-scoped state managed by this contract in a single deployer call. Stores
    /// the cash-out delay, the tiered ERC-721 hook, auto-issuance allocations, extra operator permissions, the
    /// initial operator, per-revnet loan allowance permission, and any integration-specific permission grants.
    /// @dev Only callable by the canonical deployer during a revnet's initial configuration.
    /// @param revnetId The ID of the revnet being initialized.
    /// @param init The full initialization payload.
    function initializeRevnet(uint256 revnetId, REVOwnerRevnetInit calldata init) external;

    /// @notice Migrate a revnet to an allowlisted controller. Only callable by the revnet's current operator.
    /// @param revnetId The ID of the revnet to migrate.
    /// @param controller The allowlisted controller to migrate to.
    function migrateControllerOf(uint256 revnetId, IERC165 controller) external;

    /// @notice Migrate a revnet's multi terminal and its accepted token balances to an allowlisted terminal. Only
    /// callable by the revnet's current operator.
    /// @param revnetId The ID of the revnet to migrate.
    /// @param toTerminal The allowlisted terminal to migrate to.
    function migrateTerminalOf(uint256 revnetId, IJBTerminal toTerminal) external;

    /// @notice Permissionlessly remove any prior loans contracts for `revnetId` whose collateral has wound down to
    /// zero, ending their on-demand mint permission and loan aggregation.
    /// @param revnetId The ID of the revnet to prune prior loans for.
    function prunePriorLoansOf(uint256 revnetId) external;

    /// @notice Update the protocol-wide default runtime for future revnets while pinning existing cohorts to their
    /// previously active defaults.
    /// @param runtime The new default runtime.
    function setDefaultRuntime(IREVRuntime runtime) external;

    /// @notice Bind the canonical deployer address exactly once.
    /// @param newDeployer The canonical deployer that will initialize revnet state.
    function setDeployer(IREVDeployer newDeployer) external;

    /// @notice Upgrade a revnet's active loans contract to an allowlisted implementation. Only callable by the
    /// revnet's current operator.
    /// @param revnetId The ID of the revnet.
    /// @param newLoans The allowlisted loans contract to activate.
    function setLoansFor(uint256 revnetId, IREVLoans newLoans) external;

    /// @notice Change a revnet's operator. Only the current operator can call this.
    /// @param revnetId The ID of the revnet to change the operator for.
    /// @param newOperator The new operator's address. Use `address(0)` to relinquish operator powers permanently.
    function setOperatorOf(uint256 revnetId, address newOperator) external;

    /// @notice Assign an allowlisted runtime implementation to a revnet. Only callable by the revnet's current
    /// operator.
    /// @param revnetId The ID of the revnet.
    /// @param runtime The allowlisted runtime to assign.
    function setRuntimeFor(uint256 revnetId, IREVRuntime runtime) external;

    /// @notice Permissionlessly sweep any residual balance of `token` from a retired prior terminal of `revnetId` to
    /// its active canonical multi terminal.
    /// @param revnetId The ID of the revnet.
    /// @param priorTerminal The retired terminal to sweep from.
    /// @param token The token whose balance should be swept.
    /// @return balance The amount of tokens swept.
    function sweepPriorTerminalOf(
        uint256 revnetId,
        IJBTerminal priorTerminal,
        address token
    )
        external
        returns (uint256 balance);
}
