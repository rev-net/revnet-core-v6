// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Hook721Deployment, Hook721DeploymentLib} from "@bananapus/721-hook-v6/script/helpers/Hook721DeploymentLib.sol";
import {
    BuybackDeployment,
    BuybackDeploymentLib
} from "@bananapus/buyback-hook-v6/script/helpers/BuybackDeploymentLib.sol";
import {SuckerDeployment, SuckerDeploymentLib} from "@bananapus/suckers-v6/script/helpers/SuckerDeploymentLib.sol";
import {
    RouterTerminalDeployment,
    RouterTerminalDeploymentLib
} from "@bananapus/router-terminal-v6/script/helpers/RouterTerminalDeploymentLib.sol";
import {CroptopDeployment, CroptopDeploymentLib} from "@croptop/core-v6/script/helpers/CroptopDeploymentLib.sol";

import {Sphinx} from "@sphinx-labs/contracts/contracts/foundry/SphinxPlugin.sol";
import {Script} from "forge-std/Script.sol";

import {JBConstants} from "@bananapus/core-v6/src/libraries/JBConstants.sol";
import {JBCurrencyIds} from "@bananapus/core-v6/src/libraries/JBCurrencyIds.sol";
import {JBAccountingContext} from "@bananapus/core-v6/src/structs/JBAccountingContext.sol";
import {JBSuckerDeployerConfig} from "@bananapus/suckers-v6/src/structs/JBSuckerDeployerConfig.sol";
import {JBTokenMapping} from "@bananapus/suckers-v6/src/structs/JBTokenMapping.sol";
import {IPermit2} from "@uniswap/permit2/src/interfaces/IPermit2.sol";
import {IJBSplitHook} from "@bananapus/core-v6/src/interfaces/IJBSplitHook.sol";
import {IJBTerminal} from "@bananapus/core-v6/src/interfaces/IJBTerminal.sol";
import {IJBBuybackHookRegistry} from "@bananapus/buyback-hook-v6/src/interfaces/IJBBuybackHookRegistry.sol";
import {JBSplit} from "@bananapus/core-v6/src/structs/JBSplit.sol";

import {REVDeployer} from "./../src/REVDeployer.sol";
import {REVOwner} from "./../src/REVOwner.sol";
import {REVRuntime} from "./../src/REVRuntime.sol";
import {IREVDeployer} from "./../src/interfaces/IREVDeployer.sol";
import {IREVOwner} from "./../src/interfaces/IREVOwner.sol";
import {IREVRuntime} from "./../src/interfaces/IREVRuntime.sol";
import {REVAutoIssuance} from "../src/structs/REVAutoIssuance.sol";
import {REVConfig} from "../src/structs/REVConfig.sol";
import {REVDescription} from "../src/structs/REVDescription.sol";
import {REVStageConfig} from "../src/structs/REVStageConfig.sol";
import {REVSuckerDeploymentConfig} from "../src/structs/REVSuckerDeploymentConfig.sol";
import {REVLoans} from "./../src/REVLoans.sol";
import {REVDeploy721TiersHookConfig} from "../src/structs/REVDeploy721TiersHookConfig.sol";
import {REVCroptopAllowedPost} from "../src/structs/REVCroptopAllowedPost.sol";
import {IJB721TokenUriResolver} from "@bananapus/721-hook-v6/src/interfaces/IJB721TokenUriResolver.sol";
import {JB721InitTiersConfig} from "@bananapus/721-hook-v6/src/structs/JB721InitTiersConfig.sol";
import {JB721TierConfig} from "@bananapus/721-hook-v6/src/structs/JB721TierConfig.sol";
import {REVBaseline721HookConfig} from "../src/structs/REVBaseline721HookConfig.sol";
import {REV721TiersHookFlags} from "../src/structs/REV721TiersHookFlags.sol";
import {CoreDeployment, CoreDeploymentLib} from "./helpers/CoreDeploymentLib.sol";

struct FeeProjectConfig {
    REVConfig configuration;
    JBAccountingContext[] accountingContextsToAccept;
    REVSuckerDeploymentConfig suckerDeploymentConfiguration;
    REVDeploy721TiersHookConfig tiered721HookConfiguration;
    REVCroptopAllowedPost[] allowedPosts;
}

contract DeployScript is Script, Sphinx {
    /// @notice Tracks the deployment of the buyback hook.
    BuybackDeployment buybackHook;
    /// @notice Tracks the deployment of the core contracts for the chain we are deploying to.
    CoreDeployment core;
    /// @notice Tracks the deployment of the Croptop contracts for the chain we are deploying to.
    CroptopDeployment croptop;
    /// @notice Tracks the deployment of the 721 hook contracts for the chain we are deploying to.
    Hook721Deployment hook;
    /// @notice Tracks the deployment of the sucker contracts for the chain we are deploying to.
    SuckerDeployment suckers;
    /// @notice Tracks the deployment of the router terminal registry package.
    RouterTerminalDeployment routerTerminal;
    uint32 private constant _PREMINT_CHAIN_ID = 1;
    string private constant _NAME = "Revnet";
    string private constant _SYMBOL = "REV";
    string private constant _PROJECT_URI = "ipfs://QmcCBD5fM927LjkLDSJWtNEU9FohcbiPSfqtGRHXFHzJ4W";
    uint32 private constant _NATIVE_CURRENCY = uint32(uint160(JBConstants.NATIVE_TOKEN));
    uint32 private constant _ETH_CURRENCY = JBCurrencyIds.ETH;
    uint8 private constant _DECIMALS = 18;
    uint256 private constant _DECIMAL_MULTIPLIER = 10 ** _DECIMALS;
    bytes32 private constant _ERC20_SALT = "_REV_ERC20_SALT_V6_";
    bytes32 private constant _SUCKER_SALT = "_REV_SUCKER_SALT_V6_";
    bytes32 private constant _DEPLOYER_SALT = "_REV_DEPLOYER_SALT_V6_";
    bytes32 private constant _REVLOANS_SALT = "_REV_LOANS_SALT_V6_";
    bytes32 private constant _REVOWNER_SALT = "_REV_OWNER_SALT_V6_";
    bytes32 private constant _REVRUNTIME_SALT = "_REV_RUNTIME_SALT_V6_";
    address private loansOwner;
    address private operator;
    address private trustedForwarder;
    IPermit2 private permit2;
    uint48 private constant _REV_START_TIME = 1_740_089_444;
    uint104 private constant _REV_MAINNET_AUTO_ISSUANCE = 1_050_482_341_387_116_262_330_122;
    uint104 private constant _REV_BASE_AUTO_ISSUANCE = 38_544_322_230_437_559_731_228;
    uint104 private constant _REV_OP_AUTO_ISSUANCE = 32_069_388_242_375_817_844;
    uint104 private constant _REV_ARB_AUTO_ISSUANCE = 3_479_431_776_906_850_000_000;

    function configureSphinx() public override {
        // Safe owners and threshold are resolved by the Sphinx project config.
        sphinxConfig.projectName = "revnet-core-v6";
        sphinxConfig.mainnets = ["ethereum", "optimism", "base", "arbitrum"];
        sphinxConfig.testnets = ["ethereum_sepolia", "optimism_sepolia", "base_sepolia", "arbitrum_sepolia"];
    }

    function run() public {
        // Get the operator address.
        operator = safeAddress();
        // Get the loans owner address.
        loansOwner = safeAddress();

        // Get the core deployment addresses for this chain.
        // We want to do this outside of the `sphinx` modifier.
        core = CoreDeploymentLib.getDeployment(
            vm.envOr({
                name: "NANA_CORE_DEPLOYMENT_PATH", defaultValue: string("node_modules/@bananapus/core-v6/deployments/")
            })
        );
        // Get the deployment addresses for the suckers contracts for this chain.
        suckers = SuckerDeploymentLib.getDeployment(
            vm.envOr({
                name: "NANA_SUCKERS_DEPLOYMENT_PATH",
                defaultValue: string("node_modules/@bananapus/suckers-v6/deployments/")
            })
        );
        // Get the Croptop deployment addresses for this chain.
        croptop = CroptopDeploymentLib.getDeployment(
            vm.envOr({
                name: "CROPTOP_CORE_DEPLOYMENT_PATH", defaultValue: string("node_modules/@croptop/core-v6/deployments/")
            })
        );
        // Get the buyback hook deployment addresses for this chain.
        hook = Hook721DeploymentLib.getDeployment(
            vm.envOr({
                name: "NANA_721_DEPLOYMENT_PATH",
                defaultValue: string("node_modules/@bananapus/721-hook-v6/deployments/")
            })
        );
        // Get the deployment addresses for the router terminal registry package for this chain.
        routerTerminal = RouterTerminalDeploymentLib.getDeployment(
            vm.envOr({
                name: "NANA_ROUTER_TERMINAL_DEPLOYMENT_PATH",
                defaultValue: string("node_modules/@bananapus/router-terminal-v6/deployments/")
            })
        );
        // Get the deployment addresses for the 721 hook contracts for this chain.
        buybackHook = BuybackDeploymentLib.getDeployment(
            vm.envOr({
                name: "NANA_BUYBACK_HOOK_DEPLOYMENT_PATH",
                defaultValue: string("node_modules/@bananapus/buyback-hook-v6/deployments/")
            })
        );

        // We use the same trusted forwarder and permit2 as the core deployment.
        trustedForwarder = core.controller.trustedForwarder();
        permit2 = core.terminal.PERMIT2();

        // Perform the deployment transactions.
        deploy();
    }

    function getFeeProjectConfig() internal view returns (FeeProjectConfig memory) {
        // The tokens that the project accepts and stores.
        JBAccountingContext[] memory accountingContextsToAccept = new JBAccountingContext[](1);

        // Accept the chain's native currency through the multi terminal.
        accountingContextsToAccept[0] =
            JBAccountingContext({token: JBConstants.NATIVE_TOKEN, decimals: _DECIMALS, currency: _NATIVE_CURRENCY});

        // The project's revnet stage configurations.
        REVStageConfig[] memory stageConfigurations = new REVStageConfig[](3);

        // Create a split group that assigns all of the splits to the operator.
        JBSplit[] memory splits = new JBSplit[](1);
        splits[0] = JBSplit({
            preferAddToBalance: false,
            percent: JBConstants.SPLITS_TOTAL_PERCENT,
            projectId: 0,
            beneficiary: payable(operator),
            lockedUntil: 0,
            hook: IJBSplitHook(address(0))
        });

        {
            REVAutoIssuance[] memory issuanceConfs = new REVAutoIssuance[](4);
            issuanceConfs[0] = REVAutoIssuance({chainId: 1, count: _REV_MAINNET_AUTO_ISSUANCE, beneficiary: operator});
            issuanceConfs[1] = REVAutoIssuance({chainId: 8453, count: _REV_BASE_AUTO_ISSUANCE, beneficiary: operator});
            issuanceConfs[2] = REVAutoIssuance({chainId: 10, count: _REV_OP_AUTO_ISSUANCE, beneficiary: operator});
            issuanceConfs[3] = REVAutoIssuance({chainId: 42_161, count: _REV_ARB_AUTO_ISSUANCE, beneficiary: operator});

            stageConfigurations[0] = REVStageConfig({
                startsAtOrAfter: _REV_START_TIME,
                autoIssuances: issuanceConfs,
                splitPercent: 3800, // 38%
                splits: splits,
                // forge-lint: disable-next-line(unsafe-typecast)
                initialIssuance: uint112(10_000 * _DECIMAL_MULTIPLIER),
                issuanceCutFrequency: 90 days,
                issuanceCutPercent: 380_000_000, // 38%
                cashOutTaxRate: 1000, // 0.1
                extraMetadata: 4 // Allow adding suckers.
            });
        }

        {
            REVAutoIssuance[] memory issuanceConfs = new REVAutoIssuance[](1);
            issuanceConfs[0] = REVAutoIssuance({
                // forge-lint: disable-next-line(unsafe-typecast)
                chainId: _PREMINT_CHAIN_ID,
                // forge-lint: disable-next-line(unsafe-typecast)
                count: uint104(1_550_000 * _DECIMAL_MULTIPLIER),
                beneficiary: operator
            });

            stageConfigurations[1] = REVStageConfig({
                startsAtOrAfter: uint40(stageConfigurations[0].startsAtOrAfter + 720 days),
                autoIssuances: issuanceConfs,
                splitPercent: 3800, // 38%
                splits: splits,
                initialIssuance: 1, // inherit from previous cycle.
                issuanceCutFrequency: 30 days,
                issuanceCutPercent: 70_000_000, // 7%
                cashOutTaxRate: 1000, // 0.1
                extraMetadata: 4 // Allow adding suckers.
            });
        }

        stageConfigurations[2] = REVStageConfig({
            startsAtOrAfter: uint40(stageConfigurations[1].startsAtOrAfter + 3600 days),
            autoIssuances: new REVAutoIssuance[](0),
            splitPercent: 3800, // 38%
            splits: splits,
            initialIssuance: 0, // no more issuance.
            issuanceCutFrequency: 0,
            issuanceCutPercent: 0,
            cashOutTaxRate: 1000, // 0.1
            extraMetadata: 4 // Allow adding suckers.
        });

        // The project's revnet configuration
        REVConfig memory revnetConfiguration = REVConfig({
            description: REVDescription({name: _NAME, ticker: _SYMBOL, uri: _PROJECT_URI, salt: _ERC20_SALT}),
            baseCurrency: _ETH_CURRENCY,
            operator: operator,
            scopeCashOutsToLocalBalances: false,
            stageConfigurations: stageConfigurations
        });

        // Organize the instructions for how this project will connect to other chains.
        JBTokenMapping[] memory tokenMappings = new JBTokenMapping[](1);
        tokenMappings[0] = JBTokenMapping({
            localToken: JBConstants.NATIVE_TOKEN,
            minGas: 200_000,
            remoteToken: bytes32(uint256(uint160(JBConstants.NATIVE_TOKEN)))
        });

        REVSuckerDeploymentConfig memory suckerDeploymentConfiguration;

        {
            JBSuckerDeployerConfig[] memory suckerDeployerConfigurations;
            if (block.chainid == 1 || block.chainid == 11_155_111) {
                suckerDeployerConfigurations = new JBSuckerDeployerConfig[](3);
                // OP
                suckerDeployerConfigurations[0] = JBSuckerDeployerConfig({
                    deployer: suckers.optimismDeployer, peer: bytes32(0), mappings: tokenMappings
                });

                suckerDeployerConfigurations[1] =
                    JBSuckerDeployerConfig({deployer: suckers.baseDeployer, peer: bytes32(0), mappings: tokenMappings});

                suckerDeployerConfigurations[2] = JBSuckerDeployerConfig({
                    deployer: suckers.arbitrumDeployer, peer: bytes32(0), mappings: tokenMappings
                });
            } else {
                suckerDeployerConfigurations = new JBSuckerDeployerConfig[](1);
                // L2 -> Mainnet
                suckerDeployerConfigurations[0] = JBSuckerDeployerConfig({
                    deployer: address(suckers.optimismDeployer) != address(0)
                        ? suckers.optimismDeployer
                        : address(suckers.baseDeployer) != address(0) ? suckers.baseDeployer : suckers.arbitrumDeployer,
                    peer: bytes32(0),
                    mappings: tokenMappings
                });

                if (address(suckerDeployerConfigurations[0].deployer) == address(0)) {
                    revert("L2 > L1 Sucker is not configured");
                }
            }
            // Specify all sucker deployments.
            suckerDeploymentConfiguration =
                REVSuckerDeploymentConfig({deployerConfigurations: suckerDeployerConfigurations, salt: _SUCKER_SALT});
        }

        return FeeProjectConfig({
            configuration: revnetConfiguration,
            accountingContextsToAccept: accountingContextsToAccept,
            suckerDeploymentConfiguration: suckerDeploymentConfiguration,
            tiered721HookConfiguration: REVDeploy721TiersHookConfig({
                baseline721HookConfiguration: REVBaseline721HookConfig({
                    name: "",
                    symbol: "",
                    baseUri: "",
                    tokenUriResolver: IJB721TokenUriResolver(address(0)),
                    contractUri: "",
                    tiersConfig: JB721InitTiersConfig({
                        tiers: new JB721TierConfig[](0), currency: _ETH_CURRENCY, decimals: 18
                    }),
                    flags: REV721TiersHookFlags({
                        noNewTiersWithReserves: false,
                        noNewTiersWithVotes: false,
                        noNewTiersWithOwnerMinting: false,
                        preventOverspending: false
                    })
                }),
                salt: bytes32(0),
                preventOperatorAdjustingTiers: false,
                preventOperatorUpdatingMetadata: false,
                preventOperatorMinting: false,
                preventOperatorIncreasingDiscountPercent: false
            }),
            allowedPosts: new REVCroptopAllowedPost[](0)
        });
    }

    function deploy() public sphinx {
        // Check whether the deterministic singletons already exist before creating a new fee project.
        // This prevents orphan projects on script restarts.
        uint256 feeProjectId;

        // Check the next project ID that would be created. If singletons were deployed with a previous ID,
        // that ID must be less than the current count.
        uint256 _nextProjectId = core.projects.count() + 1;

        // Try to find an existing deployment by checking all project IDs that have already been created.
        bool _revloansExists;
        bool _revOwnerExists;
        bool _revDeployerExists;
        // The address of the previously deployed REVLoans, if found.
        address _existingRevloansAddr;
        // The address of the previously deployed REVOwner, if found.
        address _existingOwnerAddr;
        // The address of the previously deployed REVDeployer, if found.
        address _existingDeployerAddr;

        for (uint256 _candidateId = 1; _candidateId < _nextProjectId; _candidateId++) {
            // Predict REVLoans address for this candidate fee project ID.
            (address _candidateRevloansAddr, bool _candidateRevloansDeployed) = _isDeployed({
                salt: _REVLOANS_SALT,
                creationCode: type(REVLoans).creationCode,
                arguments: abi.encode(
                    core.controller,
                    core.terminal,
                    suckers.registry,
                    _candidateId,
                    loansOwner,
                    permit2,
                    trustedForwarder
                )
            });

            if (_candidateRevloansDeployed) {
                // Verify the fee project ID matches by reading the immutable.
                if (REVLoans(payable(_candidateRevloansAddr)).REV_ID() == _candidateId) {
                    // Record the fee project ID from the existing deployment.
                    feeProjectId = _candidateId;
                    // Record the existing REVLoans address.
                    _existingRevloansAddr = _candidateRevloansAddr;
                    _revloansExists = true;

                    // Also predict and verify the owner.
                    (_existingOwnerAddr, _revOwnerExists) = _isDeployed({
                        salt: _REVOWNER_SALT,
                        creationCode: type(REVOwner).creationCode,
                        arguments: abi.encode(
                            IJBBuybackHookRegistry(address(buybackHook.registry)),
                            core.controller.DIRECTORY(),
                            _candidateId,
                            suckers.registry,
                            REVLoans(payable(_candidateRevloansAddr)),
                            trustedForwarder,
                            msg.sender,
                            loansOwner,
                            IREVRuntime(address(0))
                        )
                    });

                    // Also predict and verify the deployer.
                    (_existingDeployerAddr, _revDeployerExists) = _isDeployed({
                        salt: _DEPLOYER_SALT,
                        creationCode: type(REVDeployer).creationCode,
                        arguments: abi.encode(
                            core.controller,
                            core.terminal,
                            IJBTerminal(address(routerTerminal.registry)),
                            suckers.registry,
                            _candidateId,
                            hook.hookDeployer,
                            croptop.publisher,
                            IJBBuybackHookRegistry(address(buybackHook.registry)),
                            _candidateRevloansAddr,
                            trustedForwarder,
                            _existingOwnerAddr
                        )
                    });

                    // Stop searching — we found the deployed singletons.
                    break;
                }
            }
        }

        // Only create a new fee project if no singleton state was found.
        if (!_revloansExists) {
            // Check if safeAddress() already owns a blank project (from a previous interrupted run).
            bool _foundExisting;
            for (uint256 i = _nextProjectId - 1; i >= 1; i--) {
                if (core.projects.ownerOf(i) == safeAddress()) {
                    if (address(core.controller.DIRECTORY().controllerOf(i)) == address(0)) {
                        feeProjectId = i;
                        _foundExisting = true;
                        break;
                    }
                }
            }
            if (!_foundExisting) {
                feeProjectId = core.projects.createFor{value: core.projects.creationFee()}(safeAddress());
            }
        }

        // Deploy REVLoans first — it depends on the canonical controller and multi terminal.
        REVLoans revloans = _revloansExists
            ? REVLoans(payable(_existingRevloansAddr))
            : new REVLoans{salt: _REVLOANS_SALT}({
                controller: core.controller,
                terminal: core.terminal,
                suckerRegistry: suckers.registry,
                revId: feeProjectId,
                owner: loansOwner,
                permit2: permit2,
                trustedForwarder: trustedForwarder
            });

        // Deploy REVOwner — the immutable project-NFT owner and stable data-hook shell.
        REVOwner revOwner = _revOwnerExists
            ? REVOwner(_existingOwnerAddr)
            : new REVOwner{salt: _REVOWNER_SALT}({
                buybackHook: IJBBuybackHookRegistry(address(buybackHook.registry)),
                directory: core.controller.DIRECTORY(),
                feeRevnetId: feeProjectId,
                suckerRegistry: suckers.registry,
                loans: revloans,
                trustedForwarder: trustedForwarder,
                deployerAddress: msg.sender,
                initialOwner: loansOwner,
                initialDefaultRuntime: IREVRuntime(address(0))
            });

        // Deploy REVRuntime — the default execution-layer runtime hook behind REVOwner.
        (address _runtimeAddr, bool _runtimeIsDeployed) = _isDeployed({
            salt: _REVRUNTIME_SALT,
            creationCode: type(REVRuntime).creationCode,
            arguments: abi.encode(IREVOwner(address(revOwner)), trustedForwarder)
        });
        REVRuntime revRuntime = _runtimeIsDeployed
            ? REVRuntime(payable(_runtimeAddr))
            : new REVRuntime{salt: _REVRUNTIME_SALT}({
                owner: IREVOwner(address(revOwner)), trustedForwarder: trustedForwarder
            });

        // Deploy REVDeployer with the REVLoans, buyback hook, and REVOwner addresses.
        (address _deployerAddr, bool _deployerIsDeployed) = _revDeployerExists
            ? (_existingDeployerAddr, true)
            : _isDeployed({
                salt: _DEPLOYER_SALT,
                creationCode: type(REVDeployer).creationCode,
                arguments: abi.encode(
                    core.controller,
                    core.terminal,
                    IJBTerminal(address(routerTerminal.registry)),
                    suckers.registry,
                    feeProjectId,
                    hook.hookDeployer,
                    croptop.publisher,
                    IJBBuybackHookRegistry(address(buybackHook.registry)),
                    revloans,
                    trustedForwarder,
                    address(revOwner)
                )
            });
        // Deploy `REVDeployer` (or pick up the existing bytecode) BEFORE binding it on `revOwner`. `setDeployer`
        // reads `CONTROLLER()` / `PERMISSIONS()` / `PROJECTS()` off the bound contract, so binding a CREATE2
        // prediction that has no code yet would revert the whole deploy on a fresh chain.
        REVDeployer _basicDeployer = _deployerIsDeployed
            ? REVDeployer(payable(_deployerAddr))
            : new REVDeployer{salt: _DEPLOYER_SALT}({
                controller: core.controller,
                multiTerminal: core.terminal,
                routerTerminalRegistry: IJBTerminal(address(routerTerminal.registry)),
                suckerRegistry: suckers.registry,
                feeRevnetId: feeProjectId,
                hookDeployer: hook.hookDeployer,
                publisher: croptop.publisher,
                buybackHook: IJBBuybackHookRegistry(address(buybackHook.registry)),
                loans: revloans,
                trustedForwarder: trustedForwarder,
                owner: address(revOwner)
            });
        if (address(revOwner.deployer()) == address(0)) {
            revOwner.setDeployer(IREVDeployer(address(_basicDeployer)));
        }
        if (address(revOwner.defaultRuntime()) == address(0)) {
            revOwner.setDefaultRuntime(IREVRuntime(address(revRuntime)));
        }

        // Only configure the fee project if it doesn't already have a controller.
        // This handles both fresh deploys and restarts where singletons exist but the fee project
        // was not yet configured.
        bool _feeProjectConfigured = address(core.controller.DIRECTORY().controllerOf(feeProjectId)) != address(0);
        if (!_feeProjectConfigured) {
            // Approve the basic deployer to configure the project.
            core.projects.approve({to: address(_basicDeployer), tokenId: feeProjectId});

            // Build the config.
            FeeProjectConfig memory feeProjectConfig = getFeeProjectConfig();

            // Configure the project.
            _basicDeployer.deployFor({
                revnetId: feeProjectId,
                configuration: feeProjectConfig.configuration,
                accountingContextsToAccept: feeProjectConfig.accountingContextsToAccept,
                suckerDeploymentConfiguration: feeProjectConfig.suckerDeploymentConfiguration,
                tiered721HookConfiguration: feeProjectConfig.tiered721HookConfiguration,
                allowedPosts: feeProjectConfig.allowedPosts
            });
        }
    }

    /// @notice Check whether a contract has already been deployed at its deterministic address.
    /// @dev Uses the Arachnid deterministic-deployment-proxy address to predict the CREATE2 address.
    function _isDeployed(
        bytes32 salt,
        bytes memory creationCode,
        bytes memory arguments
    )
        internal
        view
        returns (address deployedTo, bool isDeployed)
    {
        address _deployedTo = vm.computeCreate2Address({
            salt: salt,
            initCodeHash: keccak256(abi.encodePacked(creationCode, arguments)),
            // Arachnid/deterministic-deployment-proxy address.
            deployer: address(0x4e59b44847b379578588920cA78FbF26c0B4956C)
        });

        // Return if code is already present at this address.
        return (_deployedTo, address(_deployedTo).code.length != 0);
    }
}
