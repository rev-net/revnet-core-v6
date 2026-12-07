// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IJB721TiersHook} from "@bananapus/721-hook-v6/src/interfaces/IJB721TiersHook.sol";
import {IJBBuybackHookRegistry} from "@bananapus/buyback-hook-v6/src/interfaces/IJBBuybackHookRegistry.sol";
import {IJBController} from "@bananapus/core-v6/src/interfaces/IJBController.sol";
import {IJBDirectory} from "@bananapus/core-v6/src/interfaces/IJBDirectory.sol";
import {IJBPermissions} from "@bananapus/core-v6/src/interfaces/IJBPermissions.sol";
import {IJBProjects} from "@bananapus/core-v6/src/interfaces/IJBProjects.sol";
import {IJBRulesetDataHook} from "@bananapus/core-v6/src/interfaces/IJBRulesetDataHook.sol";
import {IJBTerminal} from "@bananapus/core-v6/src/interfaces/IJBTerminal.sol";
import {JBAccountingContext} from "@bananapus/core-v6/src/structs/JBAccountingContext.sol";
import {JBBeforeCashOutRecordedContext} from "@bananapus/core-v6/src/structs/JBBeforeCashOutRecordedContext.sol";
import {JBBeforePayRecordedContext} from "@bananapus/core-v6/src/structs/JBBeforePayRecordedContext.sol";
import {JBCashOutHookSpecification} from "@bananapus/core-v6/src/structs/JBCashOutHookSpecification.sol";
import {JBPayHookSpecification} from "@bananapus/core-v6/src/structs/JBPayHookSpecification.sol";
import {JBPermissionsData} from "@bananapus/core-v6/src/structs/JBPermissionsData.sol";
import {JBRuleset} from "@bananapus/core-v6/src/structs/JBRuleset.sol";
import {JBPermissionIds} from "@bananapus/permission-ids-v6/src/JBPermissionIds.sol";
import {IJBPeerChainAdjustedAccounts} from "@bananapus/suckers-v6/src/interfaces/IJBPeerChainAdjustedAccounts.sol";
import {IJBSuckerRegistry} from "@bananapus/suckers-v6/src/interfaces/IJBSuckerRegistry.sol";
import {JBSourceContext} from "@bananapus/suckers-v6/src/structs/JBSourceContext.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ERC2771Context} from "@openzeppelin/contracts/metatx/ERC2771Context.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {Context} from "@openzeppelin/contracts/utils/Context.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";

import {IREVDeployer} from "./interfaces/IREVDeployer.sol";
import {IREVLoans} from "./interfaces/IREVLoans.sol";
import {IREVOwner} from "./interfaces/IREVOwner.sol";
import {IREVRuntime} from "./interfaces/IREVRuntime.sol";
import {REVDefaultRuntimeSegment} from "./structs/REVDefaultRuntimeSegment.sol";
import {REVOwnerAutoIssuance} from "./structs/REVOwnerAutoIssuance.sol";
import {REVOwnerExtraGrant} from "./structs/REVOwnerExtraGrant.sol";
import {REVOwnerRevnetInit} from "./structs/REVOwnerRevnetInit.sol";

/// @notice The thin immutable NFT-holding shell for every revnet. Holds each revnet's `JBProjects` NFT, serves as each
/// revnet's stable `dataHook` and `IJBPeerChainAdjustedAccounts` address by forwarding calls to the revnet's resolved
/// `REVRuntime`, maintains admin-curated allowlists for execution-layer upgrades, and exposes operator-executed
/// migration entrypoints (`setRuntimeFor`, `migrateControllerOf`, `migrateTerminalOf`, `setLoansFor`).
/// @dev Exit protection is strictly two-key: protocol admin allowlists candidate implementations and each revnet's
/// operator decides whether and when to adopt them. Calling `setOperatorOf(revnetId, address(0))` permanently ossifies
/// the revnet because no address can ever satisfy `_checkIfIsOperatorOf` again. Default runtime changes use
/// cohort-pinned project-ID history so existing revnets are never unilaterally re-routed by the protocol admin.
contract REVOwner is
    ERC2771Context,
    Ownable,
    ReentrancyGuardTransient,
    IREVOwner,
    IJBRulesetDataHook,
    IJBPeerChainAdjustedAccounts,
    IERC721Receiver
{
    //*********************************************************************//
    // --------------------------- custom errors ------------------------- //
    //*********************************************************************//

    /// @notice Thrown when attempting to bind the canonical deployer after it has already been set.
    error REVOwner_AlreadyInitialized(address deployer);

    /// @notice Thrown when attempting to disallow the runtime that is currently set as the protocol-wide default.
    error REVOwner_CannotDisallowDefaultRuntime(IREVRuntime runtime);

    /// @notice Thrown when attempting to migrate a revnet to a controller that is not on the allowlist.
    error REVOwner_ControllerNotAllowed(IERC165 controller);

    /// @notice Thrown when attempting to migrate a revnet to its current controller.
    error REVOwner_ControllerUnchanged(uint256 revnetId, IERC165 controller);

    /// @notice Thrown when an operation requires the canonical deployer (and its cached core references) to be bound.
    error REVOwner_DeployerNotSet();

    /// @notice Thrown when a destination terminal already has an accounting context for a token whose decimals or
    /// currency disagree with the outgoing terminal's context.
    error REVOwner_IncompatibleAccountingContext(uint256 revnetId, address token, IJBTerminal terminal);

    /// @notice Thrown when attempting to switch a revnet to a loans contract that is not on the allowlist.
    error REVOwner_LoansNotAllowed(IREVLoans loans);

    /// @notice Thrown when attempting to switch a revnet to its current active loans contract.
    error REVOwner_LoansUnchanged(uint256 revnetId, IREVLoans loans);

    /// @notice Thrown when there are no tokens left to auto-issue for the given stage and beneficiary.
    error REVOwner_NothingToAutoIssue(uint256 revnetId, uint256 stageId, address beneficiary);

    /// @notice Thrown when there are no held tokens to burn for the revnet.
    error REVOwner_NothingToBurn(uint256 revnetId, address holder);

    /// @notice Thrown when attempting to assign a runtime that is not on the allowlist.
    error REVOwner_RuntimeNotAllowed(IREVRuntime runtime);

    /// @notice Thrown when a revnet has no resolved runtime configured.
    error REVOwner_RuntimeNotSet(uint256 revnetId);

    /// @notice Thrown when auto-issuing from a stage whose ruleset has not started yet.
    error REVOwner_StageNotStarted(uint256 stageId);

    /// @notice Thrown when attempting to migrate a revnet to a terminal that is not on the allowlist.
    error REVOwner_TerminalNotAllowed(IJBTerminal terminal);

    /// @notice Thrown when attempting to sweep a terminal that is not recorded as a retired prior terminal of the
    /// revnet.
    error REVOwner_TerminalNotPrior(uint256 revnetId, IJBTerminal terminal);

    /// @notice Thrown when attempting to migrate a revnet to its current multi terminal.
    error REVOwner_TerminalUnchanged(uint256 revnetId, IJBTerminal terminal);

    /// @notice Thrown when the caller is not the expected deployer or deploy-time binder.
    error REVOwner_Unauthorized(address caller, address expectedCaller);

    /// @notice Thrown when the address is not the revnet's current operator.
    error REVOwner_UnauthorizedOperator(uint256 revnetId, address caller);

    /// @notice Thrown when a zero address is supplied for a required contract reference.
    error REVOwner_ZeroAddress();

    //*********************************************************************//
    // --------------- public immutable stored properties ---------------- //
    //*********************************************************************//

    /// @notice The buyback hook used as a data hook to route payments through buyback pools.
    IJBBuybackHookRegistry public immutable override BUYBACK_HOOK;

    /// @notice The directory of terminals and controllers for Juicebox projects.
    IJBDirectory public immutable override DIRECTORY;

    /// @notice The Juicebox project ID of the revnet that receives cash-out fees.
    uint256 public immutable override FEE_REVNET_ID;

    /// @notice The initial default loan contract used by revnets before any per-revnet loans upgrade.
    IREVLoans public immutable override LOANS;

    /// @notice Deploys and tracks suckers for revnets.
    IJBSuckerRegistry public immutable override SUCKER_REGISTRY;

    //*********************************************************************//
    // --------------------- public stored properties -------------------- //
    //*********************************************************************//

    /// @notice The initial canonical controller cached from the deployer at `setDeployer()` time.
    IJBController public override CONTROLLER;

    /// @notice The permissions registry used to grant operator authority over revnets.
    /// @dev Cached from the deployer at `setDeployer()` time.
    IJBPermissions public override PERMISSIONS;

    /// @notice The Juicebox project NFT contract.
    /// @dev Cached from the deployer at `setDeployer()` time. Required for `onERC721Received` and cohort pinning.
    IJBProjects public override PROJECTS;

    /// @notice The amount of project tokens to auto-issue at a given stage to a given beneficiary.
    /// @custom:param revnetId The ID of the revnet to look up.
    /// @custom:param stageId The ID of the ruleset stage to look up.
    /// @custom:param beneficiary The address that will receive the auto-issued tokens.
    mapping(uint256 revnetId => mapping(uint256 stageId => mapping(address beneficiary => uint256 count)))
        public
        override amountToAutoIssue;

    /// @notice The timestamp when cash-outs become available to a specific revnet's participants.
    /// @dev Only applies to existing revnets deploying onto a new network.
    /// @custom:param revnetId The ID of the revnet to check the cash-out delay for.
    mapping(uint256 revnetId => uint256 cashOutDelay) public override cashOutDelayOf;

    /// @notice The default runtime used for revnets created after `defaultRuntimeProjectIdThreshold`.
    IREVRuntime public override defaultRuntime;

    /// @notice The project ID threshold at or below which historical cohort defaults apply instead of `defaultRuntime`.
    uint256 public override defaultRuntimeProjectIdThreshold;

    /// @notice The deployer that initializes revnet state.
    /// @dev Set once via `setDeployer()` using the canonical REVDeployer address.
    IREVDeployer public override deployer;

    /// @notice Whether a controller is allowlisted for operator-executed migrations.
    /// @custom:param controller The controller to check.
    mapping(IERC165 controller => bool) public override isControllerAllowed;

    /// @notice Whether a loans contract is allowlisted for operator-executed upgrades.
    /// @custom:param loans The loans contract to check.
    mapping(IREVLoans loans => bool) public override isLoansAllowed;

    /// @notice Whether a runtime implementation is allowlisted for operator-executed upgrades.
    /// @custom:param runtime The runtime to check.
    mapping(IREVRuntime runtime => bool) public override isRuntimeAllowed;

    /// @notice Whether a terminal is allowlisted for operator-executed migrations.
    /// @custom:param terminal The terminal to check.
    mapping(IJBTerminal terminal => bool) public override isTerminalAllowed;

    /// @notice Each revnet's tiered ERC-721 hook.
    /// @custom:param revnetId The ID of the revnet to look up.
    mapping(uint256 revnetId => IJB721TiersHook tiered721Hook) public override tiered721HookOf;

    //*********************************************************************//
    // -------------------- internal stored properties ------------------- //
    //*********************************************************************//

    /// @notice Per-revnet active loans contract override (falls back to `LOANS` when zero).
    /// @custom:param revnetId The ID of the revnet to look up.
    mapping(uint256 revnetId => IREVLoans loans) internal _activeLoansOf;

    /// @notice Snapshots of the default runtime that applied to each past cohort of projects, keyed by project-ID
    /// window `(minProjectIdExclusive, maxProjectId]`.
    REVDefaultRuntimeSegment[] internal _defaultRuntimeHistory;

    /// @notice Additional operator permissions configured per revnet on top of the protocol-default set.
    /// @custom:param revnetId The ID of the revnet to look up.
    mapping(uint256 revnetId => uint256[] permissionIds) internal _extraOperatorPermissions;

    /// @notice Whether a terminal is currently tracked as a retired prior terminal of a revnet.
    /// @custom:param revnetId The ID of the revnet to look up.
    /// @custom:param terminal The terminal to check.
    mapping(uint256 revnetId => mapping(IJBTerminal terminal => bool)) internal _isPriorTerminalOf;

    /// @notice Per-revnet active canonical multi terminal override (falls back to `deployer.MULTI_TERMINAL()` when
    /// zero).
    /// @custom:param revnetId The ID of the revnet to look up.
    mapping(uint256 revnetId => IJBTerminal terminal) internal _multiTerminalOf;

    /// @notice Retired loans contracts still holding active collateral for a revnet during wind-down.
    /// @custom:param revnetId The ID of the revnet to look up.
    mapping(uint256 revnetId => IREVLoans[] loans) internal _priorLoansOf;

    /// @notice Retired multi terminals previously used by a revnet whose residual balances remain sweepable.
    /// @custom:param revnetId The ID of the revnet to look up.
    mapping(uint256 revnetId => IJBTerminal[] terminals) internal _priorTerminalsOf;

    /// @notice Explicit runtime assigned to a revnet by its operator (overrides cohort default).
    /// @custom:param revnetId The ID of the revnet to look up.
    mapping(uint256 revnetId => IREVRuntime runtime) internal _runtimeOf;

    //*********************************************************************//
    // -------------------- private stored properties -------------------- //
    //*********************************************************************//

    /// @notice The account allowed to bind the canonical deployer exactly once.
    address private immutable _DEPLOYER;

    //*********************************************************************//
    // -------------------------- constructor ---------------------------- //
    //*********************************************************************//

    /// @param buybackHook The buyback hook used to route payments.
    /// @param directory The directory of terminals and controllers.
    /// @param feeRevnetId The Juicebox project ID of the fee revnet.
    /// @param suckerRegistry The sucker registry.
    /// @param loans The initial default loan contract.
    /// @param trustedForwarder The trusted forwarder for the ERC2771Context.
    /// @param deployerAddress The account allowed to bind the canonical deployer via `setDeployer`. Passed explicitly
    /// because CREATE2 deployments set `msg.sender` to the factory, not the intended binder.
    /// @param initialOwner The protocol admin owner allowed to manage upgrade allowlists and default runtimes.
    /// @param initialDefaultRuntime Optional initial default runtime to activate immediately (may be address(0) and
    /// set later via `setDefaultRuntime`).
    constructor(
        IJBBuybackHookRegistry buybackHook,
        IJBDirectory directory,
        uint256 feeRevnetId,
        IJBSuckerRegistry suckerRegistry,
        IREVLoans loans,
        address trustedForwarder,
        address deployerAddress,
        address initialOwner,
        IREVRuntime initialDefaultRuntime
    )
        ERC2771Context(trustedForwarder)
        Ownable(initialOwner)
    {
        BUYBACK_HOOK = buybackHook;
        DIRECTORY = directory;
        FEE_REVNET_ID = feeRevnetId;
        SUCKER_REGISTRY = suckerRegistry;
        LOANS = loans;
        _DEPLOYER = deployerAddress;

        if (address(loans) != address(0)) {
            isLoansAllowed[loans] = true;
        }

        if (address(initialDefaultRuntime) != address(0)) {
            defaultRuntime = initialDefaultRuntime;
            isRuntimeAllowed[initialDefaultRuntime] = true;
        }
    }

    //*********************************************************************//
    // ---------------------- external transactions ---------------------- //
    //*********************************************************************//

    /// @notice Add a controller to the allowlist so revnet operators can migrate to it.
    /// @dev Only the protocol admin owner can call this.
    /// @param controller The controller to allow.
    function allowController(IERC165 controller) external override onlyOwner {
        if (address(controller) == address(0)) revert REVOwner_ZeroAddress();

        isControllerAllowed[controller] = true;

        emit AllowController({controller: controller, caller: _msgSender()});
    }

    /// @notice Add a loans contract to the allowlist so revnet operators can upgrade to it.
    /// @dev Only the protocol admin owner can call this.
    /// @param loans The loans contract to allow.
    function allowLoans(IREVLoans loans) external override onlyOwner {
        if (address(loans) == address(0)) revert REVOwner_ZeroAddress();

        isLoansAllowed[loans] = true;

        emit AllowLoans({loans: loans, caller: _msgSender()});
    }

    /// @notice Add a runtime implementation to the allowlist so revnet operators can adopt it.
    /// @dev Only the protocol admin owner can call this.
    /// @param runtime The runtime to allow.
    function allowRuntime(IREVRuntime runtime) external override onlyOwner {
        if (address(runtime) == address(0)) revert REVOwner_ZeroAddress();

        isRuntimeAllowed[runtime] = true;

        emit AllowRuntime({runtime: runtime, caller: _msgSender()});
    }

    /// @notice Add a terminal to the allowlist so revnet operators can migrate to it.
    /// @dev Only the protocol admin owner can call this.
    /// @param terminal The terminal to allow.
    function allowTerminal(IJBTerminal terminal) external override onlyOwner {
        if (address(terminal) == address(0)) revert REVOwner_ZeroAddress();

        isTerminalAllowed[terminal] = true;

        emit AllowTerminal({terminal: terminal, caller: _msgSender()});
    }

    /// @notice Auto-mint a revnet's tokens from a stage for a beneficiary.
    /// @dev Permissionless: anyone can trigger the mint once the stage has started. Uses the revnet's live controller
    /// from `DIRECTORY` so auto-issuances continue working after controller migrations.
    /// @param revnetId The ID of the revnet to auto-mint tokens for.
    /// @param stageId The ID of the ruleset stage to auto-mint tokens from.
    /// @param beneficiary The address to send auto-minted tokens to.
    function autoIssueFor(uint256 revnetId, uint256 stageId, address beneficiary) external override {
        IJBController controller = _controllerOf(revnetId);

        // Get the ruleset for the stage to check if it has started.
        (JBRuleset memory ruleset,) = controller.getRulesetOf({projectId: revnetId, rulesetId: stageId});

        // Make sure the stage has started.
        // forge-lint: disable-next-line(block-timestamp)
        if (ruleset.start > block.timestamp) {
            revert REVOwner_StageNotStarted({stageId: stageId});
        }

        uint256 count = amountToAutoIssue[revnetId][stageId][beneficiary];
        if (count == 0) {
            revert REVOwner_NothingToAutoIssue({revnetId: revnetId, stageId: stageId, beneficiary: beneficiary});
        }

        // Reset before the external call to prevent re-entry from re-claiming.
        amountToAutoIssue[revnetId][stageId][beneficiary] = 0;

        emit AutoIssue({
            revnetId: revnetId, stageId: stageId, beneficiary: beneficiary, count: count, caller: _msgSender()
        });

        controller.mintTokensOf({
            projectId: revnetId, tokenCount: count, beneficiary: beneficiary, memo: "", useReservedPercent: false
        });
    }

    /// @notice Burn any of a revnet's project tokens that have accumulated on this contract.
    /// @dev Tokens accrue here from reserved-token distributions when splits don't sum to 100%. Cash-out fee custody
    /// lives on `REVRuntime`, so the full project token balance held by `REVOwner` is safely burnable.
    /// @param revnetId The ID of the revnet to burn tokens for.
    function burnHeldTokensOf(uint256 revnetId) external override nonReentrant {
        IJBController controller = _controllerOf(revnetId);

        uint256 burnable = controller.TOKENS().totalBalanceOf({holder: address(this), projectId: revnetId});

        // If there's nothing burnable, fail early.
        if (burnable == 0) revert REVOwner_NothingToBurn({revnetId: revnetId, holder: address(this)});

        // Burn the full held balance through the revnet's live controller.
        controller.burnTokensOf({holder: address(this), projectId: revnetId, tokenCount: burnable, memo: ""});

        // Record the burn for off-chain accounting. Relayed calls attribute `caller` to the signer, and this
        // entrypoint remains intentionally permissionless.
        emit BurnHeldTokens({revnetId: revnetId, count: burnable, caller: _msgSender()});
    }

    /// @notice Remove a controller from the allowlist, preventing new migrations to it.
    /// @dev Only the protocol admin owner can call this.
    /// @param controller The controller to disallow.
    function disallowController(IERC165 controller) external override onlyOwner {
        isControllerAllowed[controller] = false;

        emit DisallowController({controller: controller, caller: _msgSender()});
    }

    /// @notice Remove a loans contract from the allowlist, preventing new revnets from switching to it.
    /// @dev Only the protocol admin owner can call this.
    /// @param loans The loans contract to disallow.
    function disallowLoans(IREVLoans loans) external override onlyOwner {
        isLoansAllowed[loans] = false;

        emit DisallowLoans({loans: loans, caller: _msgSender()});
    }

    /// @notice Remove a runtime implementation from the allowlist, preventing new revnets from adopting it.
    /// @dev Only the protocol admin owner can call this. Reverts if `runtime` is the current default runtime.
    /// @param runtime The runtime to disallow.
    function disallowRuntime(IREVRuntime runtime) external override onlyOwner {
        if (runtime == defaultRuntime) revert REVOwner_CannotDisallowDefaultRuntime(runtime);

        isRuntimeAllowed[runtime] = false;

        emit DisallowRuntime({runtime: runtime, caller: _msgSender()});
    }

    /// @notice Remove a terminal from the allowlist, preventing new migrations to it.
    /// @dev Only the protocol admin owner can call this.
    /// @param terminal The terminal to disallow.
    function disallowTerminal(IJBTerminal terminal) external override onlyOwner {
        isTerminalAllowed[terminal] = false;

        emit DisallowTerminal({terminal: terminal, caller: _msgSender()});
    }

    /// @notice Bind every piece of revnet-scoped state managed by this contract in a single deployer call. Stores
    /// the cash-out delay, the tiered ERC-721 hook, auto-issuance allocations, extra operator permissions, the
    /// initial operator, per-revnet loan allowance permission, and any integration-specific permission grants.
    /// @dev Only callable by the canonical deployer during a revnet's initial configuration. Extra operator
    /// permissions are appended before bootstrap, so the operator receives the merged set in one permissions write.
    /// @param revnetId The ID of the revnet being initialized.
    /// @param init The full initialization payload.
    function initializeRevnet(uint256 revnetId, REVOwnerRevnetInit calldata init) external override {
        // Only the canonical deployer may bind a revnet's runtime state. Any other caller would let an outsider
        // overwrite cash-out delays, hook addresses, or operator permissions for an existing revnet.
        if (msg.sender != address(deployer)) {
            revert REVOwner_Unauthorized({caller: msg.sender, expectedCaller: address(deployer)});
        }

        // Store the cash-out delay if the deployer computed one (existing revnet landing on a new chain). A zero
        // delay means cash-outs are unlocked immediately, so skip the storage write to save gas in the common case.
        if (init.cashOutDelay != 0) {
            cashOutDelayOf[revnetId] = init.cashOutDelay;
        }

        // Bind the tiered ERC-721 hook the deployer created for this revnet so `beforePayRecordedWith` can route
        // NFT-tier mints through it.
        if (address(init.tiered721Hook) != address(0)) {
            tiered721HookOf[revnetId] = init.tiered721Hook;
        }

        // Record every auto-issuance allocation that lands on this chain.
        for (uint256 i; i < init.autoIssuances.length;) {
            REVOwnerAutoIssuance calldata autoIssuance = init.autoIssuances[i];
            amountToAutoIssue[revnetId][autoIssuance.stageId][autoIssuance.beneficiary] += autoIssuance.count;
            unchecked {
                ++i;
            }
        }

        // Append any deployer-supplied extra permissions (e.g. 721 hook admin permissions) to this revnet's
        // operator set BEFORE bootstrapping the operator below.
        for (uint256 i; i < init.extraOperatorPermissionIds.length;) {
            _extraOperatorPermissions[revnetId].push(init.extraOperatorPermissionIds[i]);
            unchecked {
                ++i;
            }
        }

        // Grant the operator the merged default + extra permission set in a single permissions write.
        _setOperatorOf({revnetId: revnetId, operator: init.operator});

        // Grant per-revnet `USE_ALLOWANCE` to the initial default loans contract so future loans upgrades can cleanly
        // revoke retired loan contracts per revnet once their collateral winds down.
        if (address(LOANS) != address(0)) {
            uint8[] memory loanPermissionIds = new uint8[](1);
            loanPermissionIds[0] = JBPermissionIds.USE_ALLOWANCE;
            _setPermissionsFor({
                account: address(this), operator: address(LOANS), revnetId: revnetId, permissionIds: loanPermissionIds
            });
        }

        // Apply per-revnet permission grants for integrations that aren't the operator (e.g. Croptop publisher).
        for (uint256 i; i < init.extraGrants.length;) {
            REVOwnerExtraGrant calldata grant = init.extraGrants[i];
            uint8[] memory permissionIds = new uint8[](1);
            permissionIds[0] = grant.permissionId;
            _setPermissionsFor({
                account: address(this), operator: grant.operator, revnetId: revnetId, permissionIds: permissionIds
            });
            unchecked {
                ++i;
            }
        }

        emit InitializeRevnet({revnetId: revnetId, caller: msg.sender});
    }

    /// @notice Migrate a revnet to an allowlisted controller.
    /// @dev Only callable by the revnet's current operator. Flushes any pending reserved tokens on the outgoing
    /// controller before calling `DIRECTORY.setControllerOf` so `migrate()` never reverts on pending reserved tokens.
    /// @param revnetId The ID of the revnet to migrate.
    /// @param controller The allowlisted controller to migrate to.
    function migrateControllerOf(uint256 revnetId, IERC165 controller) external override nonReentrant {
        address sender = _msgSender();
        _checkIfIsOperatorOf({revnetId: revnetId, operator: sender});

        if (address(controller) == address(0)) revert REVOwner_ZeroAddress();
        if (!isControllerAllowed[controller]) revert REVOwner_ControllerNotAllowed(controller);

        IERC165 currentController = DIRECTORY.controllerOf(revnetId);
        if (controller == currentController) {
            revert REVOwner_ControllerUnchanged({revnetId: revnetId, controller: controller});
        }

        if (
            address(currentController) != address(0)
                && IJBController(address(currentController)).pendingReservedTokenBalanceOf(revnetId) != 0
        ) {
            IJBController(address(currentController)).sendReservedTokensToSplitsOf(revnetId);
        }

        DIRECTORY.setControllerOf({projectId: revnetId, controller: controller});

        emit MigrateController({
            revnetId: revnetId, fromController: currentController, toController: controller, caller: sender
        });
    }

    /// @notice Migrate a revnet's canonical multi terminal and its accepted token balances to an allowlisted terminal.
    /// @dev Only callable by the revnet's current operator. Preserves all other terminals (such as the router terminal
    /// registry) while sweeping balances from the outgoing multi terminal to `toTerminal`. Allowlisted destination
    /// terminals should be configured as feeless in `JBFeelessAddresses` (or be standard `JBMultiTerminal` instances
    /// whose migration path is feeless) so balance sweeps do not incur fees. The outgoing terminal is recorded in
    /// `_priorTerminalsOf` so any delayed or residual funds (such as held fee refunds) remain permissionlessly
    /// sweepable via `sweepPriorTerminalOf` even after the revnet ossifies.
    /// @param revnetId The ID of the revnet to migrate.
    /// @param toTerminal The allowlisted terminal to migrate to.
    function migrateTerminalOf(uint256 revnetId, IJBTerminal toTerminal) external override nonReentrant {
        address sender = _msgSender();
        _checkIfIsOperatorOf({revnetId: revnetId, operator: sender});

        if (address(toTerminal) == address(0)) revert REVOwner_ZeroAddress();
        if (!isTerminalAllowed[toTerminal]) revert REVOwner_TerminalNotAllowed(toTerminal);

        IJBTerminal fromTerminal = multiTerminalOf(revnetId);
        if (address(fromTerminal) == address(0)) revert REVOwner_DeployerNotSet();
        if (toTerminal == fromTerminal) {
            revert REVOwner_TerminalUnchanged({revnetId: revnetId, terminal: toTerminal});
        }

        JBAccountingContext[] memory contexts = fromTerminal.accountingContextsOf(revnetId);
        IJBTerminal[] memory currentTerminals = DIRECTORY.terminalsOf(revnetId);

        // Step A: Ensure `toTerminal` is registered in `DIRECTORY.terminalsOf(revnetId)` while keeping `fromTerminal`
        // and all other terminals (e.g. router terminal registry) during the balance sweep.
        bool hasToTerminal;
        for (uint256 i; i < currentTerminals.length;) {
            if (currentTerminals[i] == toTerminal) {
                hasToTerminal = true;
                break;
            }
            unchecked {
                ++i;
            }
        }

        if (!hasToTerminal) {
            IJBTerminal[] memory sweepTerminals = new IJBTerminal[](currentTerminals.length + 1);
            for (uint256 i; i < currentTerminals.length;) {
                sweepTerminals[i] = currentTerminals[i];
                unchecked {
                    ++i;
                }
            }
            sweepTerminals[currentTerminals.length] = toTerminal;
            DIRECTORY.setTerminalsOf({projectId: revnetId, terminals: sweepTerminals});
        }

        // Step B: Register any accounting context from `fromTerminal` not yet accepted by `toTerminal`, and verify
        // that any pre-existing context on `toTerminal` agrees on token, decimals, and currency.
        uint256 missingCount;
        bool[] memory isMissing = new bool[](contexts.length);
        for (uint256 i; i < contexts.length;) {
            JBAccountingContext memory existing =
                toTerminal.accountingContextForTokenOf({projectId: revnetId, token: contexts[i].token});
            if (existing.token == address(0)) {
                isMissing[i] = true;
                unchecked {
                    ++missingCount;
                }
            } else if (
                existing.token != contexts[i].token || existing.decimals != contexts[i].decimals
                    || existing.currency != contexts[i].currency
            ) {
                revert REVOwner_IncompatibleAccountingContext({
                    revnetId: revnetId, token: contexts[i].token, terminal: toTerminal
                });
            }
            unchecked {
                ++i;
            }
        }

        if (missingCount != 0) {
            JBAccountingContext[] memory missingContexts = new JBAccountingContext[](missingCount);
            uint256 missingIdx;
            for (uint256 i; i < contexts.length;) {
                if (isMissing[i]) {
                    missingContexts[missingIdx++] = contexts[i];
                }
                unchecked {
                    ++i;
                }
            }
            toTerminal.addAccountingContextsFor({projectId: revnetId, accountingContexts: missingContexts});
        }

        // Step C: Point each token's primary terminal to `toTerminal` and sweep its balance from `fromTerminal`.
        for (uint256 i; i < contexts.length;) {
            address token = contexts[i].token;
            DIRECTORY.setPrimaryTerminalOf({projectId: revnetId, token: token, terminal: toTerminal});
            fromTerminal.migrateBalanceOf({projectId: revnetId, token: token, to: toTerminal});
            unchecked {
                ++i;
            }
        }

        // Step D: Record `toTerminal` as the revnet's active canonical multi terminal and track `fromTerminal` as a
        // retired prior terminal so delayed or residual balances remain sweepable.
        _multiTerminalOf[revnetId] = toTerminal;
        if (_isPriorTerminalOf[revnetId][toTerminal]) {
            _isPriorTerminalOf[revnetId][toTerminal] = false;
            IJBTerminal[] storage priorTerminals = _priorTerminalsOf[revnetId];
            uint256 priorLen = priorTerminals.length;
            for (uint256 i; i < priorLen;) {
                if (priorTerminals[i] == toTerminal) {
                    priorTerminals[i] = priorTerminals[priorLen - 1];
                    priorTerminals.pop();
                    break;
                }
                unchecked {
                    ++i;
                }
            }
        }
        if (!_isPriorTerminalOf[revnetId][fromTerminal]) {
            _isPriorTerminalOf[revnetId][fromTerminal] = true;
            _priorTerminalsOf[revnetId].push(fromTerminal);
        }

        // Step E: Remove `fromTerminal` from the directory while preserving `toTerminal` and all other terminals
        // with no duplicates.
        uint256 finalCount = hasToTerminal ? 0 : 1;
        for (uint256 i; i < currentTerminals.length;) {
            if (currentTerminals[i] != fromTerminal) {
                unchecked {
                    ++finalCount;
                }
            }
            unchecked {
                ++i;
            }
        }

        IJBTerminal[] memory finalTerminals = new IJBTerminal[](finalCount);
        uint256 finalIdx;
        if (!hasToTerminal) {
            finalTerminals[finalIdx++] = toTerminal;
        }
        for (uint256 i; i < currentTerminals.length;) {
            IJBTerminal terminal = currentTerminals[i];
            if (terminal != fromTerminal) {
                finalTerminals[finalIdx++] = terminal;
            }
            unchecked {
                ++i;
            }
        }

        DIRECTORY.setTerminalsOf({projectId: revnetId, terminals: finalTerminals});

        emit MigrateTerminal({revnetId: revnetId, fromTerminal: fromTerminal, toTerminal: toTerminal, caller: sender});
    }

    /// @notice Required to receive the JBProjects NFT for each revnet that this contract owns.
    /// @dev Only accepts NFTs from the canonical `JBProjects` contract. When the canonical deployer transfers a newly
    /// created revnet NFT here, grants it project-scoped `DEPLOY_SUCKERS` so sucker deployment never relies on a
    /// wildcard `projectId == 0` grant.
    /// @param operator The address which initiated the transfer.
    /// @param from The address which previously owned the token.
    /// @param tokenId The ID of the project NFT being transferred.
    /// @return The ERC-721 receiver selector.
    function onERC721Received(
        address operator,
        address from,
        uint256 tokenId,
        bytes calldata
    )
        external
        override
        returns (bytes4)
    {
        if (msg.sender != address(PROJECTS)) revert();

        address activeDeployer = address(deployer);
        if (operator == activeDeployer && from == activeDeployer) {
            uint8[] memory deployerPermissionIds = new uint8[](1);
            deployerPermissionIds[0] = JBPermissionIds.DEPLOY_SUCKERS;
            _setPermissionsFor({
                account: address(this),
                operator: activeDeployer,
                revnetId: tokenId,
                permissionIds: deployerPermissionIds
            });
        }

        return IERC721Receiver.onERC721Received.selector;
    }

    /// @notice Permissionlessly prune any retired prior loans contracts for `revnetId` whose collateral has wound
    /// down to zero, ending their on-demand mint permission and loan aggregation.
    /// @param revnetId The ID of the revnet to prune prior loans for.
    function prunePriorLoansOf(uint256 revnetId) external override nonReentrant {
        _prunePriorLoansOf({revnetId: revnetId, excludedLoans: IREVLoans(address(0)), caller: _msgSender()});
    }

    /// @notice Update the protocol-wide default runtime. The first-ever default also applies to existing projects;
    /// every later default change only applies to projects created after the change so existing revnets stay pinned to
    /// their launch cohort's default runtime.
    /// @dev Only the protocol admin owner can call this. Requires `PROJECTS` to be cached via `setDeployer()`.
    /// @param runtime The new default runtime.
    function setDefaultRuntime(IREVRuntime runtime) external override onlyOwner {
        if (address(runtime) == address(0)) revert REVOwner_ZeroAddress();
        if (address(PROJECTS) == address(0)) revert REVOwner_DeployerNotSet();

        uint256 projectCount = PROJECTS.count();

        if (projectCount > defaultRuntimeProjectIdThreshold) {
            _defaultRuntimeHistory.push(
                REVDefaultRuntimeSegment({
                    minProjectIdExclusive: defaultRuntimeProjectIdThreshold,
                    maxProjectId: projectCount,
                    runtime: address(defaultRuntime) == address(0) ? runtime : defaultRuntime
                })
            );
            defaultRuntimeProjectIdThreshold = projectCount;
        }

        defaultRuntime = runtime;
        isRuntimeAllowed[runtime] = true;

        emit SetDefaultRuntime({runtime: runtime, caller: _msgSender()});
    }

    /// @notice Bind the canonical deployer address exactly once.
    /// @dev Only the deploy-time binder may call this, avoiding an ambient public initializer before deterministic
    /// deployment completes. Allowlists the initial canonical controller and multi terminal out of the box.
    /// @param newDeployer The canonical REVDeployer instance that will initialize revnet state.
    function setDeployer(IREVDeployer newDeployer) external override {
        address sender = _msgSender();
        // Only the account that deployed this REVOwner may complete the one-time deployer binding.
        if (sender != _DEPLOYER) revert REVOwner_Unauthorized({caller: sender, expectedCaller: _DEPLOYER});
        // Prevent the deployer binding from being overwritten after initialization.
        if (address(deployer) != address(0)) revert REVOwner_AlreadyInitialized({deployer: address(deployer)});

        // Store the canonical REVDeployer that is authorized to initialize revnet state.
        deployer = newDeployer;

        // Cache references read from the deployer so on-chain ownership operations don't need to re-traverse it.
        CONTROLLER = newDeployer.CONTROLLER();
        PERMISSIONS = newDeployer.PERMISSIONS();
        PROJECTS = newDeployer.PROJECTS();

        // Allowlist the initial canonical core controller and multi terminal out of the box.
        if (address(CONTROLLER) != address(0)) {
            isControllerAllowed[IERC165(address(CONTROLLER))] = true;
        }
        IJBTerminal multiTerminal = newDeployer.MULTI_TERMINAL();
        if (address(multiTerminal) != address(0)) {
            isTerminalAllowed[multiTerminal] = true;
        }

        // Grant wildcard permissions for singleton protocol helpers (`USE_ALLOWANCE` for loans is granted per-revnet
        // in `initializeRevnet` and rotated per-revnet in `setLoansFor`; `DEPLOY_SUCKERS` for the deployer is granted
        // per-revnet in `onERC721Received`).
        uint8[] memory buybackPermissionIds = new uint8[](1);
        buybackPermissionIds[0] = JBPermissionIds.SET_BUYBACK_POOL;
        _setPermissionsFor({
            account: address(this), operator: address(BUYBACK_HOOK), revnetId: 0, permissionIds: buybackPermissionIds
        });

        uint8[] memory deployerPermissionIds = new uint8[](1);
        deployerPermissionIds[0] = JBPermissionIds.MAP_SUCKER_TOKEN;
        _setPermissionsFor({
            account: address(this), operator: address(newDeployer), revnetId: 0, permissionIds: deployerPermissionIds
        });
    }

    /// @notice Upgrade a revnet's active loans contract to an allowlisted implementation.
    /// @dev Only callable by the revnet's current operator. Always revokes the outgoing loans contract's per-revnet
    /// `USE_ALLOWANCE` permission immediately so no new borrows can draw from the treasury through a retired
    /// implementation. If the outgoing loans contract still holds active collateral, it is moved to
    /// `_priorLoansOf[revnetId]` so borrowers can still repay and re-mint collateral via `hasMintPermissionFor` until
    /// it winds down. Any wound-down prior loans contracts are pruned in the same transaction.
    /// @param revnetId The ID of the revnet.
    /// @param newLoans The allowlisted loans contract to activate.
    function setLoansFor(uint256 revnetId, IREVLoans newLoans) external override nonReentrant {
        address sender = _msgSender();
        _checkIfIsOperatorOf({revnetId: revnetId, operator: sender});

        if (address(newLoans) == address(0)) revert REVOwner_ZeroAddress();
        if (!isLoansAllowed[newLoans]) revert REVOwner_LoansNotAllowed(newLoans);

        IREVLoans currentLoans = loansOf(revnetId);
        if (newLoans == currentLoans) revert REVOwner_LoansUnchanged({revnetId: revnetId, loans: newLoans});

        // Remove `newLoans` from prior loans (if switching back) and prune any fully wound-down prior contracts.
        _prunePriorLoansOf({revnetId: revnetId, excludedLoans: newLoans, caller: sender});

        // Always revoke `USE_ALLOWANCE` from `currentLoans` immediately so a retired loans contract can no longer draw
        // treasury funds for new loans. Retain it in `_priorLoansOf` while it still holds collateral so existing
        // borrowers can repay and re-mint collateral via `hasMintPermissionFor`.
        if (address(currentLoans) != address(0)) {
            _setPermissionsFor({
                account: address(this),
                operator: address(currentLoans),
                revnetId: revnetId,
                permissionIds: new uint8[](0)
            });

            if (address(currentLoans).code.length != 0 && currentLoans.totalCollateralOf(revnetId) != 0) {
                _priorLoansOf[revnetId].push(currentLoans);
            }
        }

        // Grant per-revnet `USE_ALLOWANCE` to the newly active loans contract.
        uint8[] memory loanPermissionIds = new uint8[](1);
        loanPermissionIds[0] = JBPermissionIds.USE_ALLOWANCE;
        _setPermissionsFor({
            account: address(this), operator: address(newLoans), revnetId: revnetId, permissionIds: loanPermissionIds
        });

        _activeLoansOf[revnetId] = newLoans;

        emit SetLoans({revnetId: revnetId, previousLoans: currentLoans, newLoans: newLoans, caller: sender});
    }

    /// @notice Change a revnet's operator.
    /// @dev Only a revnet's current operator can rotate the operator. Passing `address(0)` relinquishes operator
    /// powers permanently, ossifying the revnet against all future upgrades and operator actions.
    /// @param revnetId The ID of the revnet to change the operator for.
    /// @param newOperator The new operator's address. Use `address(0)` to relinquish operator powers.
    function setOperatorOf(uint256 revnetId, address newOperator) external override {
        address sender = _msgSender();
        _checkIfIsOperatorOf({revnetId: revnetId, operator: sender});

        emit ReplaceOperator({revnetId: revnetId, newOperator: newOperator, caller: sender});

        // Remove operator permissions from the old operator.
        _setPermissionsFor({
            account: address(this), operator: sender, revnetId: revnetId, permissionIds: new uint8[](0)
        });

        // Grant the default operator permissions to the new operator (no-op if `newOperator == address(0)`).
        _setOperatorOf({revnetId: revnetId, operator: newOperator});
    }

    /// @notice Assign an allowlisted runtime implementation to a revnet.
    /// @dev Only callable by the revnet's current operator.
    /// @param revnetId The ID of the revnet.
    /// @param runtime The allowlisted runtime to assign.
    function setRuntimeFor(uint256 revnetId, IREVRuntime runtime) external override {
        address sender = _msgSender();
        _checkIfIsOperatorOf({revnetId: revnetId, operator: sender});

        if (address(runtime) == address(0)) revert REVOwner_ZeroAddress();
        if (!isRuntimeAllowed[runtime]) revert REVOwner_RuntimeNotAllowed(runtime);

        _runtimeOf[revnetId] = runtime;

        emit SetRuntime({revnetId: revnetId, runtime: runtime, caller: sender});
    }

    /// @notice Permissionlessly sweep any residual balance of `token` from a retired prior terminal of `revnetId` to
    /// its active canonical multi terminal.
    /// @dev Remains callable even after a revnet ossifies (`operator == address(0)`) so delayed held-fee returns or
    /// stray payments landing on a retired terminal can always be recovered into the active treasury.
    /// @param revnetId The ID of the revnet.
    /// @param priorTerminal The retired terminal to sweep from.
    /// @param token The token whose balance should be swept.
    /// @return balance The amount of tokens swept to the active multi terminal.
    function sweepPriorTerminalOf(
        uint256 revnetId,
        IJBTerminal priorTerminal,
        address token
    )
        external
        override
        nonReentrant
        returns (uint256 balance)
    {
        if (!_isPriorTerminalOf[revnetId][priorTerminal]) {
            revert REVOwner_TerminalNotPrior({revnetId: revnetId, terminal: priorTerminal});
        }

        IJBTerminal activeTerminal = multiTerminalOf(revnetId);
        if (address(activeTerminal) == address(0)) revert REVOwner_DeployerNotSet();
        if (priorTerminal == activeTerminal) {
            revert REVOwner_TerminalUnchanged({revnetId: revnetId, terminal: priorTerminal});
        }

        balance = priorTerminal.migrateBalanceOf({projectId: revnetId, token: token, to: activeTerminal});

        emit SweepPriorTerminal({
            revnetId: revnetId,
            priorTerminal: priorTerminal,
            toTerminal: activeTerminal,
            token: token,
            balance: balance,
            caller: _msgSender()
        });
    }

    //*********************************************************************//
    // ------------------------- external views -------------------------- //
    //*********************************************************************//

    /// @notice Returns the active loans contract followed by all winding-down prior loans contracts for a revnet.
    /// @param revnetId The ID of the revnet.
    /// @return allLoans All active and prior loans contracts for the revnet (never includes zero addresses).
    function allLoansOf(uint256 revnetId) external view override returns (IREVLoans[] memory allLoans) {
        IREVLoans active = loansOf(revnetId);
        IREVLoans[] storage prior = _priorLoansOf[revnetId];
        uint256 priorLen = prior.length;
        bool hasActive = address(active) != address(0);

        allLoans = new IREVLoans[]((hasActive ? 1 : 0) + priorLen);
        uint256 idx;
        if (hasActive) {
            allLoans[idx++] = active;
        }
        for (uint256 i; i < priorLen;) {
            allLoans[idx++] = prior[i];
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Forward cash-out data-hook calls to the revnet's resolved `REVRuntime`.
    /// @param context Standard Juicebox cash-out context.
    /// @return cashOutTaxRate The cash-out tax rate.
    /// @return cashOutCount The effective number of revnet tokens to cash out.
    /// @return totalSupply The effective total token supply.
    /// @return effectiveSurplusValue The effective surplus value.
    /// @return hookSpecifications Cash-out hook specifications returned by the runtime.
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
        return _requireResolvedRuntimeOf(context.projectId).beforeCashOutRecordedWith(context);
    }

    /// @notice Forward pay data-hook calls to the revnet's resolved `REVRuntime`.
    /// @param context Standard Juicebox payment context.
    /// @return weight The weight returned by the runtime.
    /// @return hookSpecifications Pay hook specifications returned by the runtime.
    function beforePayRecordedWith(JBBeforePayRecordedContext calldata context)
        external
        view
        override
        returns (uint256 weight, JBPayHookSpecification[] memory hookSpecifications)
    {
        return _requireResolvedRuntimeOf(context.projectId).beforePayRecordedWith(context);
    }

    /// @notice The segment of the default-runtime history at the given index, in insertion (chronological) order.
    /// @param index The history index. Reverts on out-of-bounds.
    /// @return segment The segment at that index.
    function defaultRuntimeHistoryAt(uint256 index)
        external
        view
        override
        returns (REVDefaultRuntimeSegment memory segment)
    {
        return _defaultRuntimeHistory[index];
    }

    /// @notice The number of segments in the default-runtime history.
    /// @return length The number of historical default-runtime segments.
    function defaultRuntimeHistoryLength() external view override returns (uint256 length) {
        return _defaultRuntimeHistory.length;
    }

    /// @notice Forward mint-permission checks to the revnet's resolved `REVRuntime`.
    /// @param revnetId The ID of the revnet to check.
    /// @param ruleset The ruleset to check against.
    /// @param addr The address to check.
    /// @return flag Whether `addr` has permission to mint the revnet's tokens on-demand.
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
        return
            _requireResolvedRuntimeOf(revnetId)
                .hasMintPermissionFor({projectId: revnetId, ruleset: ruleset, addr: addr});
    }

    /// @notice Forward peer-chain adjusted accounts queries to the revnet's resolved `REVRuntime`.
    /// @param revnetId The ID of the revnet to snapshot.
    /// @return supply The loan-collateral supply to include in the peer snapshot.
    /// @return contexts Deduplicated per-token loan debt contexts.
    function peerChainAdjustedAccountsOf(uint256 revnetId)
        external
        view
        override
        returns (uint256 supply, JBSourceContext[] memory contexts)
    {
        return _requireResolvedRuntimeOf(revnetId).peerChainAdjustedAccountsOf(revnetId);
    }

    /// @notice Returns the winding-down prior loans contracts still holding active collateral for a revnet.
    /// @param revnetId The ID of the revnet.
    /// @return The array of prior loans contracts.
    function priorLoansOf(uint256 revnetId) external view override returns (IREVLoans[] memory) {
        return _priorLoansOf[revnetId];
    }

    /// @notice Returns the retired multi terminals previously used by a revnet whose residual balances remain
    /// sweepable via `sweepPriorTerminalOf`.
    /// @param revnetId The ID of the revnet.
    /// @return The array of prior terminals.
    function priorTerminalsOf(uint256 revnetId) external view override returns (IJBTerminal[] memory) {
        return _priorTerminalsOf[revnetId];
    }

    /// @notice Returns the resolved runtime for a revnet: explicit pin if set, otherwise the cohort default.
    /// @param revnetId The ID of the revnet.
    /// @return runtime The resolved runtime, or address(0) if none applies.
    function runtimeOf(uint256 revnetId) external view override returns (IREVRuntime runtime) {
        return _resolvedRuntimeOf(revnetId);
    }

    //*********************************************************************//
    // -------------------------- public views --------------------------- //
    //*********************************************************************//

    /// @notice Check whether an address is a revnet's operator.
    /// @param revnetId The ID of the revnet to check.
    /// @param addr The address to check.
    /// @return flag A flag indicating whether the address holds the revnet's operator permissions.
    function isOperatorOf(uint256 revnetId, address addr) public view override returns (bool) {
        return PERMISSIONS.hasPermissions({
            operator: addr,
            account: address(this),
            projectId: revnetId,
            permissionIds: _operatorPermissionIndexesOf(revnetId),
            includeRoot: false,
            includeWildcardProjectId: false
        });
    }

    /// @notice Returns the active loans contract for a revnet, falling back to `LOANS` if none was explicitly set.
    /// @param revnetId The ID of the revnet.
    /// @return loans The active loans contract for the revnet.
    function loansOf(uint256 revnetId) public view override returns (IREVLoans loans) {
        loans = _activeLoansOf[revnetId];
        if (address(loans) == address(0)) loans = LOANS;
    }

    /// @notice Returns the active canonical multi terminal for a revnet, falling back to `deployer.MULTI_TERMINAL()`.
    /// @param revnetId The ID of the revnet.
    /// @return terminal The active multi terminal for the revnet.
    function multiTerminalOf(uint256 revnetId) public view override returns (IJBTerminal terminal) {
        terminal = _multiTerminalOf[revnetId];
        if (address(terminal) == address(0) && address(deployer) != address(0)) {
            terminal = deployer.MULTI_TERMINAL();
        }
    }

    /// @notice Indicates if this contract adheres to the specified interface.
    /// @dev See `IERC165.supportsInterface`.
    /// @param interfaceId The interface ID to check.
    /// @return flag A flag indicating whether the interface is supported.
    function supportsInterface(bytes4 interfaceId) public view virtual override returns (bool flag) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(IREVOwner).interfaceId
            || interfaceId == type(IJBRulesetDataHook).interfaceId
            || interfaceId == type(IJBPeerChainAdjustedAccounts).interfaceId
            || interfaceId == type(IERC721Receiver).interfaceId;
    }

    //*********************************************************************//
    // ---------------------- internal transactions ---------------------- //
    //*********************************************************************//

    /// @notice Remove `excludedLoans` (if present) and prune any zero-collateral prior loans contracts for `revnetId`,
    /// ending their on-demand mint permission and loan aggregation.
    /// @dev Retired loan contracts already have their per-revnet `USE_ALLOWANCE` grant revoked immediately in
    /// `setLoansFor`.
    /// @param revnetId The ID of the revnet.
    /// @param excludedLoans An optional loans contract being reactivated (removed from prior list).
    /// @param caller The caller attributed in emitted `PrunePriorLoans` events.
    function _prunePriorLoansOf(uint256 revnetId, IREVLoans excludedLoans, address caller) internal {
        IREVLoans[] storage priorLoans = _priorLoansOf[revnetId];
        uint256 i;
        while (i < priorLoans.length) {
            IREVLoans priorLoan = priorLoans[i];
            if (priorLoan == excludedLoans) {
                priorLoans[i] = priorLoans[priorLoans.length - 1];
                priorLoans.pop();
                continue;
            }
            if (address(priorLoan).code.length == 0 || priorLoan.totalCollateralOf(revnetId) == 0) {
                priorLoans[i] = priorLoans[priorLoans.length - 1];
                priorLoans.pop();
                emit PrunePriorLoans({revnetId: revnetId, loans: priorLoan, caller: caller});
                continue;
            }
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Grant the revnet's default operator permission set to `operator`.
    /// @param revnetId The ID of the revnet to scope the permissions for.
    /// @param operator The address to grant operator permissions to.
    function _setOperatorOf(uint256 revnetId, address operator) internal {
        uint256[] memory permissionIndexes = _operatorPermissionIndexesOf(revnetId);
        uint8[] memory permissionIds = new uint8[](permissionIndexes.length);

        for (uint256 i; i < permissionIndexes.length;) {
            // forge-lint: disable-next-line(unsafe-typecast)
            permissionIds[i] = uint8(permissionIndexes[i]);
            unchecked {
                ++i;
            }
        }

        _setPermissionsFor({
            account: address(this), operator: operator, revnetId: revnetId, permissionIds: permissionIds
        });
    }

    /// @notice Set the permissions on the JB permissions registry, scoped to this revnet.
    /// @param account The account whose permission slot is being updated. Always `address(this)`.
    /// @param operator The address whose permissions are being set.
    /// @param revnetId The ID of the revnet to scope the permissions for.
    /// @param permissionIds The permission IDs to grant (empty array revokes).
    function _setPermissionsFor(
        address account,
        address operator,
        uint256 revnetId,
        uint8[] memory permissionIds
    )
        internal
    {
        JBPermissionsData memory permissionData =
        // forge-lint: disable-next-line(unsafe-typecast)
        JBPermissionsData({operator: operator, projectId: uint64(revnetId), permissionIds: permissionIds});

        PERMISSIONS.setPermissionsFor({account: account, permissionsData: permissionData});
    }

    //*********************************************************************//
    // -------------------------- internal views ------------------------- //
    //*********************************************************************//

    /// @notice Reverts if `operator` is not the revnet's current operator.
    /// @param revnetId The ID of the revnet to check.
    /// @param operator The address to check.
    function _checkIfIsOperatorOf(uint256 revnetId, address operator) internal view {
        if (!isOperatorOf({revnetId: revnetId, addr: operator})) {
            revert REVOwner_UnauthorizedOperator({revnetId: revnetId, caller: operator});
        }
    }

    /// @dev `ERC-2771` specifies the context as being a single address (20 bytes).
    function _contextSuffixLength() internal view override(ERC2771Context, Context) returns (uint256) {
        return ERC2771Context._contextSuffixLength();
    }

    /// @notice Returns the live controller for `revnetId` from `DIRECTORY`, falling back to `CONTROLLER` if unset.
    /// @param revnetId The ID of the revnet.
    /// @return controller The revnet's active controller.
    function _controllerOf(uint256 revnetId) internal view returns (IJBController controller) {
        IERC165 liveController = DIRECTORY.controllerOf(revnetId);
        controller = address(liveController) != address(0) ? IJBController(address(liveController)) : CONTROLLER;
    }

    /// @notice The calldata. Preferred to use over `msg.data`.
    /// @return calldata The `msg.data` of this call.
    function _msgData() internal view override(ERC2771Context, Context) returns (bytes calldata) {
        return ERC2771Context._msgData();
    }

    /// @notice The message's sender. Preferred to use over `msg.sender`.
    /// @return sender The address which sent this call.
    function _msgSender() internal view override(ERC2771Context, Context) returns (address sender) {
        return ERC2771Context._msgSender();
    }

    /// @notice The default + custom operator permissions that should be held by a revnet's operator.
    /// @param revnetId The ID of the revnet to look up.
    /// @return allOperatorPermissions The merged permission ID list.
    function _operatorPermissionIndexesOf(uint256 revnetId)
        internal
        view
        returns (uint256[] memory allOperatorPermissions)
    {
        uint256[] memory customOperatorPermissionIndexes = _extraOperatorPermissions[revnetId];

        allOperatorPermissions = new uint256[](9 + customOperatorPermissionIndexes.length);
        allOperatorPermissions[0] = JBPermissionIds.SET_SPLIT_GROUPS;
        allOperatorPermissions[1] = JBPermissionIds.SET_BUYBACK_POOL;
        allOperatorPermissions[2] = JBPermissionIds.SET_BUYBACK_TWAP;
        allOperatorPermissions[3] = JBPermissionIds.SET_PROJECT_URI;
        allOperatorPermissions[4] = JBPermissionIds.SUCKER_SAFETY;
        allOperatorPermissions[5] = JBPermissionIds.SET_BUYBACK_HOOK;
        allOperatorPermissions[6] = JBPermissionIds.SET_ROUTER_TERMINAL;
        allOperatorPermissions[7] = JBPermissionIds.SET_TOKEN_METADATA;
        allOperatorPermissions[8] = JBPermissionIds.SIGN_FOR_ERC20;

        for (uint256 i; i < customOperatorPermissionIndexes.length;) {
            allOperatorPermissions[9 + i] = customOperatorPermissionIndexes[i];
            unchecked {
                ++i;
            }
        }
    }

    /// @notice Resolve the runtime for `revnetId`, reverting if none is configured.
    /// @param revnetId The ID of the revnet.
    /// @return runtime The resolved non-zero runtime.
    function _requireResolvedRuntimeOf(uint256 revnetId) internal view returns (IREVRuntime runtime) {
        runtime = _resolvedRuntimeOf(revnetId);
        if (address(runtime) == address(0)) revert REVOwner_RuntimeNotSet(revnetId);
    }

    /// @notice Resolve the runtime for a revnet: explicit pin if set, otherwise the default active for its launch
    /// cohort, otherwise address(0).
    /// @param revnetId The ID of the revnet.
    /// @return runtime The resolved runtime, or address(0) if none applies.
    function _resolvedRuntimeOf(uint256 revnetId) internal view returns (IREVRuntime runtime) {
        runtime = _runtimeOf[revnetId];
        if (address(runtime) != address(0)) return runtime;

        if (revnetId > defaultRuntimeProjectIdThreshold) return defaultRuntime;

        uint256 len = _defaultRuntimeHistory.length;
        for (uint256 i; i < len;) {
            REVDefaultRuntimeSegment storage segment = _defaultRuntimeHistory[i];
            if (revnetId > segment.minProjectIdExclusive && revnetId <= segment.maxProjectId) {
                return segment.runtime;
            }
            unchecked {
                ++i;
            }
        }
    }
}
