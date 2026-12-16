// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {AdaptiveCurveConfig} from "@lido-lend-irm/src/adaptive-curve-irm/AdaptiveCurveConfig.sol";
import {AdaptiveCurveParams} from "@lido-lend-irm/src/adaptive-curve-irm/interfaces/IAdaptiveCurveTypes.sol";
import {IrmConfigFactory} from "@lido-lend-irm/src/irm-config-factory/IrmConfigFactory.sol";
import {LidoLend} from "@lido-lend/src/LidoLend.sol";
import {Id, MarketParams} from "@lido-lend/src/interfaces/IMorpho.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {GuardianSignals} from "../../src/GuardianSignals.sol";
import {LidoLendERC4626} from "../../src/LidoLendERC4626.sol";
import {LidoLendVaultAdapter} from "../../src/adapters/LidoLendVaultAdapter.sol";
import {LidoLendMarketController} from "../../src/controllers/LidoLendMarketController.sol";
import {CentrifugeNavOracle} from "../../src/oracle/CentrifugeNavOracle.sol";
import {TrailingAnchorOracleBase} from "../../src/oracle/TrailingAnchorOracleBase.sol";
import {WstEthRateOracle} from "../../src/oracle/WstEthRateOracle.sol";
import {Erc4626ExitBook} from "../../src/periphery/Erc4626ExitBook.sol";
import {LidoLendMarketFactory} from "../../src/periphery/LidoLendMarketFactory.sol";
import {LidoLendOwner} from "../../src/periphery/LidoLendOwner.sol";
import {MorphoExitBook} from "../../src/periphery/MorphoExitBook.sol";
import {RiskStewardDashboard} from "../../src/periphery/RiskStewardDashboard.sol";
import {CollateralActivationConfig} from "../../src/types/CollateralActivationTypes.sol";
import {SettlementConfig} from "../../src/types/SettlementTypes.sol";

import {IAdaptiveCurveIrmViews, ICircuitBreakerViews, IIrmRouterViews, LendStateSpec} from "./LendStateSpec.sol";
import {IOssifiableProxyViews, Range, exactly, list, moves} from "./StateSpec.sol";
import {DeployMarketBase} from "../../script/deploy/DeployMarketBase.s.sol";
import {DeployUsdcDejaaaMainnet} from "../../script/deploy/mainnet/markets/DeployUsdcDejaaaMainnet.s.sol";
import {DeployUsdcDejtrsyMainnet} from "../../script/deploy/mainnet/markets/DeployUsdcDejtrsyMainnet.s.sol";
import {MarketDeploymentResult} from "../../script/lib/MarketDeployer.sol";

// The views of the contracts this spec reads that build with another compiler (Bundler3, the general adapter) or
// elsewhere (Easy Track, its factories and preseeder, Safe). For the latter the interface is their artifact: it lists
// every view of the deployed code, a skipped one by its signature alone.

interface IBundler3Views {
    function initiator() external view returns (address);
    function reenterHash() external view returns (bytes32);
}

interface IGeneralAdapterViews {
    function BUNDLER3() external view returns (address);
    function MORPHO() external view returns (address);
    function ST_ETH() external view returns (address);
    function WRAPPED_NATIVE() external view returns (address);
    function WST_ETH() external view returns (address);
}

interface IEasyTrackViews {
    function CANCEL_ROLE() external view;
    function DEFAULT_ADMIN_ROLE() external view;
    function MAX_MOTIONS_LIMIT() external view;
    function MAX_OBJECTIONS_THRESHOLD() external view;
    function MIN_MOTION_DURATION() external view;
    function PAUSE_ROLE() external view;
    function UNPAUSE_ROLE() external view;
    function canObjectToMotion(uint256 motionId, address objector) external view;
    function evmScriptExecutor() external view returns (address);
    function evmScriptFactories(uint256 index) external view;
    function evmScriptFactoryPermissions(address factory) external view returns (bytes memory);
    function getEVMScriptFactories() external view;
    function getMotion(uint256 motionId) external view;
    function getMotions() external view;
    function getRoleAdmin(bytes32 role) external view;
    function governanceToken() external view;
    function hasRole(bytes32 role, address account) external view;
    function isEVMScriptFactory(address factory) external view returns (bool);
    function motionDuration() external view;
    function motions(uint256 index) external view;
    function motionsCountLimit() external view;
    function objections(uint256 motionId, address objector) external view;
    function objectionsThreshold() external view;
    function paused() external view;
    function supportsInterface(bytes4 interfaceId) external view;
}

interface ILidoLendPreseederViews {
    function DEFAULT_ADMIN_ROLE() external view returns (bytes32);
    function ERC20_RECOVERER() external view returns (bytes32);
    function EXECUTOR_ROLE() external view returns (bytes32);
    function PRESEED_RECIPIENT() external view returns (address);
    function getRoleAdmin(bytes32 role) external view returns (bytes32);
    function hasRole(bytes32 role, address account) external view returns (bool);
    function lidoLend() external view returns (address);
    function previewPreseed(address vault) external view;
    function supportsInterface(bytes4 interfaceId) external view returns (bool);
    function validatePreseed(MarketParams memory marketParams, address vault) external view;
}

interface ILidoLendActivateMarketViews {
    function circuitBreaker() external view returns (address);
    function configurableIrm() external view returns (address);
    function createEVMScript(address creator, bytes memory evmScriptCallData) external view;
    function decodeEVMScriptCallData(bytes memory evmScriptCallData) external view;
    function irmRouter() external view returns (address);
    function lidoLend() external view returns (address);
    function lidoLendMarketFactory() external view returns (address);
    function lidoLendOwner() external view returns (address);
    function lidoLendPreseeder() external view returns (address);
    function riskStewardDashboard() external view returns (address);
    function trustedCaller() external view returns (address);
}

interface ILidoLendCircuitBreakerActionsViews {
    function circuitBreaker() external view returns (address);
    function createEVMScript(address creator, bytes memory evmScriptCallData) external view;
    function decodeConfigValuePayload(bytes memory payload) external view;
    function decodeEVMScriptCallData(bytes memory evmScriptCallData) external view;
    function decodeRegisterPauserPayload(bytes memory payload) external view;
    function lidoLend() external view returns (address);
    function trustedCaller() external view returns (address);
}

interface ILidoLendGuardianActionsViews {
    function createEVMScript(address creator, bytes memory evmScriptCallData) external view;
    function decodeAddGuardianPayload(bytes memory payload) external view;
    function decodeEVMScriptCallData(bytes memory evmScriptCallData) external view;
    function decodeRemoveGuardianPayload(bytes memory payload) external view;
    function decodeReplaceGuardianPayload(bytes memory payload) external view;
    function decodeSetGuardiansQuorumPayload(bytes memory payload) external view;
    function decodeSetSuspectWindowPayload(bytes memory payload) external view;
    function decodeUnbanAccountsPayload(bytes memory payload) external view;
    function lidoLend() external view returns (address);
    function lidoLendOwner() external view returns (address);
    function trustedCaller() external view returns (address);
}

interface ILidoLendMarketManagerActionsViews {
    function createEVMScript(address creator, bytes memory evmScriptCallData) external view;
    function decodeEVMScriptCallData(bytes memory evmScriptCallData) external view;
    function decodeSetCollateralActivationConfigPayload(bytes memory payload) external view;
    function decodeSetFeePayload(bytes memory payload) external view;
    function decodeSetInstantActivationPayload(bytes memory payload) external view;
    function decodeSetSettlementConfigPayload(bytes memory payload) external view;
    function decodeSetSupplyCapPayload(bytes memory payload) external view;
    function decodeUnfreezeMarketsPayload(bytes memory payload) external view;
    function lidoLend() external view returns (address);
    function lidoLendOwner() external view returns (address);
    function trustedCaller() external view returns (address);
}

interface ILidoLendRiskStewardActionsViews {
    function createEVMScript(address creator, bytes memory evmScriptCallData) external view;
    function decodeEVMScriptCallData(bytes memory evmScriptCallData) external view;
    function decodeRiskStewardPayload(bytes memory payload) external view;
    function riskStewardDashboard() external view returns (address);
    function trustedCaller() external view returns (address);
}

interface ILidoLendApplyIrmConfigViews {
    function configurableIrm() external view returns (address);
    function createEVMScript(address creator, bytes memory evmScriptCallData) external view;
    function decodeEVMScriptCallData(bytes memory evmScriptCallData) external view;
    function irmRouter() external view returns (address);
    function lidoLend() external view returns (address);
    function trustedCaller() external view returns (address);
}

interface ILidoLendExitBookActionsViews {
    function createEVMScript(address creator, bytes memory evmScriptCallData) external view;
    function decodeEVMScriptCallData(bytes memory evmScriptCallData) external view;
    function decodeSetErc4626ExitBookAllowedPayload(bytes memory payload) external view;
    function decodeSetMorphoExitBookAllowedPayload(bytes memory payload) external view;
    function erc4626ExitBook() external view returns (address);
    function morphoExitBook() external view returns (address);
    function trustedCaller() external view returns (address);
}

interface ISafe141Views {
    function VERSION() external view returns (string memory);
    function approvedHashes(address owner, bytes32 hash) external view;
    function checkNSignatures(bytes32 dataHash, bytes memory data, bytes memory signatures, uint256 required)
        external
        view;
    function checkSignatures(bytes32 dataHash, bytes memory data, bytes memory signatures) external view;
    function domainSeparator() external view;
    function encodeTransactionData(
        address to,
        uint256 value,
        bytes memory data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 nonce
    ) external view;
    function getChainId() external view returns (uint256);
    function getModulesPaginated(address start, uint256 pageSize) external view returns (address[] memory, address);
    function getOwners() external view returns (address[] memory);
    function getStorageAt(uint256 offset, uint256 length) external view;
    function getThreshold() external view returns (uint256);
    function getTransactionHash(
        address to,
        uint256 value,
        bytes memory data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        uint256 nonce
    ) external view;
    function isModuleEnabled(address module) external view;
    function isOwner(address owner) external view;
    function nonce() external view;
    function signedMessages(bytes32 hash) external view;
}

/// @notice Mainnet's expected current state, after DAO vote 207 registered six Easy Track factories and motion 1225
///         activated WETH/wstETH: the protocol, its Exit Books, the bundler, Easy Track's Lido Lend factories, the
///         markets and the committee Safes. USDC/deJAAA has no record yet, so `setUp` deploys it from its script and
///         activates it and the deployed USDC/deJTRSY by their motions. `setUp` first enacts the motions in
///         `script/motions/mainnet/pending/`, so the suite checks the state after them. Updated with each change of
///         that state.
///         `forge build && forge test --match-path test/state/MainnetState.t.sol --fork-url <mainnet rpc> -vv`.
contract MainnetState is LendStateSpec {
    /// @dev Initializable's slot in the implementations behind the markets' proxies, and its value with the
    ///      initializers disabled.
    bytes32 internal constant INITIALIZABLE_SLOT = 0xf0c57e16840df040f15088dc2f81fe391c3923bec73e23a9662efc9c229c6a00;
    bytes32 internal constant DISABLED_INITIALIZERS = bytes32(uint256(type(uint64).max));
    bytes32 internal constant SAFE_FALLBACK_HANDLER_SLOT =
        0x6c9a6c4a39284e37ed1cf53d337577d14212a4870fb976a4366c693b939918d5;
    bytes32 internal constant SAFE_GUARD_SLOT = 0x4a204f620c8c5ccdca3fd54d003badd85ba500436a431f0cbda4f558c93c34c8;
    address internal constant SAFE_SENTINEL = address(1);
    /// @dev The block that deployed the preseeder: its role events start there.
    uint256 internal constant PRESEEDER_BLOCK = 26298615;

    /// @dev DeployCoreMainnet.getDeployment().
    struct Protocol {
        address core;
        address factory;
        address ownerFacade;
        address irmRouter;
        address adaptiveCurveIrm;
        address irmConfigFactory;
        address dashboard;
        address circuitBreaker;
        address resealManager;
        address agent;
        address executor;
    }

    /// @dev DeployExitBooksMainnet.getDeployment().
    struct ExitBooks {
        address morpho;
        address erc4626;
    }

    /// @dev DeployBundlerMainnet.getDeployment().
    struct Bundler {
        address bundler;
        address generalAdapter;
        address vaultAdapter;
    }

    /// @dev EasyTrackMainnet.sol: Easy Track's Lido Lend factories.
    struct EasyTrackFactories {
        address activateMarket;
        address circuitBreakerActions;
        address guardianActions;
        address marketManagerActions;
        address riskStewardActions;
        address applyIrmConfig;
        address exitBookActions;
    }

    /// @dev Not in the records: Easy Track itself, its preseeder and the trusted caller Safe of its factories.
    struct EasyTrack {
        address easyTrack;
        address preseeder;
        address trustedCaller;
    }

    /// @dev Not in the records: the code behind the proxies and the Safes.
    struct Implementations {
        address core;
        address irmRouter;
        address guardianSignals;
        address marketController;
        address vault;
        address safe;
        address safeFallbackHandler;
    }

    /// @dev Not in the records but the market scripts' activation configs: the committee Safes.
    struct Committees {
        address riskSteward;
        address riskStewardDelegate;
        address pauser;
    }

    struct Tokens {
        address weth;
        address wstEth;
        address stEth;
        address usdc;
        address dejaaa;
        address dejtrsy;
    }

    struct Feeds {
        address dejaaaVault;
        address dejtrsyVault;
    }

    struct Market {
        Id id;
        address oracle;
        address oracleImpl;
        address guardianSignals;
        address controller;
        address vault;
        address irmConfig;
    }

    Protocol internal protocol;
    ExitBooks internal exitBooks;
    Bundler internal bundler;
    EasyTrackFactories internal easyTrackFactories;
    EasyTrack internal easyTrack;
    Implementations internal implementations;
    Committees internal committees;
    /// @dev The committees' signers, as docs.lido.fi/lend/committees lists them, in the Safes' owner order.
    address[] internal lendSigners;
    address[] internal emergencyBrakesSigners;
    Tokens internal tokens;
    Feeds internal feeds;
    Market internal wethWstethMarket;
    Market internal usdcDejaaaMarket;
    Market internal usdcDejtrsyMarket;

    function setUp() public {
        if (block.chainid != 1) vm.skip(true, "a mainnet fork: --fork-url <mainnet rpc>");
        header("mainnet");
        _enactPendingMotions("mainnet");
        protocol.core = named(0x026a770badc7126c7252Ef8d407E5b9C56147491, "protocol.core");
        protocol.factory = named(0xBe1C1eaBda3eD8a93D3CE3246cf4EeF8111c76C7, "protocol.factory");
        protocol.ownerFacade = named(0x85378a1073E8f338e11A97E090E47e2F0FdD3D5a, "protocol.ownerFacade");
        protocol.irmRouter = named(0x81B7cC9523B30429110282d90db2fa90ff443d91, "protocol.irmRouter");
        protocol.adaptiveCurveIrm = named(0xf6f1565F4fD3d29E6bDAb86764A50BCde381422f, "protocol.adaptiveCurveIrm");
        protocol.irmConfigFactory = named(0xE7ce129Eb67970C4d71e1456ad50f84B43C35496, "protocol.irmConfigFactory");
        protocol.dashboard = named(0xC3C241bC213EF3ba16234A7c689999209cE515D7, "protocol.dashboard");
        protocol.circuitBreaker = named(0xd0A81A130a303237d338A0b5835edcB011Ab3afd, "protocol.circuitBreaker");
        protocol.resealManager = named(0x7914b5a1539b97Bd0bbd155757F25FD79A522d24, "protocol.resealManager");
        protocol.agent = named(0x3e40D73EB977Dc6a537aF587D48316feE66E9C8c, "protocol.agent");
        protocol.executor = named(0xFE5986E06210aC1eCC1aDCafc0cc7f8D63B3F977, "protocol.executor");

        exitBooks.morpho = named(0xAd28EFa8f2ef56a68b0Eb6836f4aE1d2D6459Ecd, "exitBooks.morpho");
        exitBooks.erc4626 = named(0x0d2580e4c9b20507eDFAeFC7777d760F12Ad55D4, "exitBooks.erc4626");

        bundler.bundler = named(0x0056b888E90a1b783311351B54B782dE5de61e87, "bundler.bundler");
        bundler.generalAdapter = named(0x0C6151F0205A6Edf143b42C4f7B4E97a8f099260, "bundler.generalAdapter");
        bundler.vaultAdapter = named(0xb1A64663B5390Ecf1a582df7e19d0a6753d1B84A, "bundler.vaultAdapter");

        easyTrackFactories.activateMarket =
            named(0x17bb2A2B5983D29392A5d31D627D4C8B13383fe6, "easyTrackFactories.activateMarket");
        easyTrackFactories.circuitBreakerActions =
            named(0x4e89cc970F0DBAE2f8C38C083D5D345B4F9e76b8, "easyTrackFactories.circuitBreakerActions");
        easyTrackFactories.guardianActions =
            named(0x9fE41afb2114bF9430D7f9B1Fb65f0a4B9DeF779, "easyTrackFactories.guardianActions");
        easyTrackFactories.marketManagerActions =
            named(0x9D75EaE321976e85e472847AFD21246F1f87dC43, "easyTrackFactories.marketManagerActions");
        easyTrackFactories.riskStewardActions =
            named(0x7276CE5f92911216d41C7b0A9C3575DE873763E9, "easyTrackFactories.riskStewardActions");
        easyTrackFactories.applyIrmConfig =
            named(0x5795E73C0c2007ceD7D65cE4FC21c0C09F14C668, "easyTrackFactories.applyIrmConfig");
        easyTrackFactories.exitBookActions =
            named(0xA30b212c3657fa745feaE4b48B7Eb0A8F429C604, "easyTrackFactories.exitBookActions");

        easyTrack.easyTrack = named(0xF0211b7660680B49De1A7E9f25C65660F0a13Fea, "easyTrack.easyTrack");
        easyTrack.preseeder = named(0x3F107d1fbCA49F425321Cb27f6Ef5CbB94a72c41, "easyTrack.preseeder");
        easyTrack.trustedCaller = named(0x4f29aA4c299e17176b48c41D67ee97aE673d29bC, "easyTrack.trustedCaller");

        implementations.core = named(0xa40Bd2281F54A2D3845F9535b74D2abD946E1911, "implementations.core");
        implementations.irmRouter = named(0x683eA34c29658fb6cDeCc92Eb4B4e7f766979868, "implementations.irmRouter");
        implementations.guardianSignals =
            named(0x66aFC8Bb3aB2f01127fDdEb05425bAD77923091f, "implementations.guardianSignals");
        implementations.marketController =
            named(0x69136Ab2be05194C0b2773f6E2Cb944bCeb1D6b8, "implementations.marketController");
        implementations.vault = named(0x8549736900BF3e643D7660E6DfDd09B0FBa2E286, "implementations.vault");
        implementations.safe = named(0x41675C099F32341bf84BFc5382aF534df5C7461a, "implementations.safe");
        implementations.safeFallbackHandler =
            named(0xfd0732Dc9E303f09fCEf3a7388Ad10A83459Ec99, "implementations.safeFallbackHandler");

        committees.riskSteward = named(0x1011E8a0668da8bbED925cB5A6DA5aa128C2BB5E, "committees.riskSteward");
        committees.riskStewardDelegate =
            named(0xB3779664CeE33Df484D7e610eD600fe1A2983651, "committees.riskStewardDelegate");
        committees.pauser = named(0x604B13eD638663AA0C1eEF0c3482e51f228BA2E1, "committees.pauser");
        lendSigners.push(0x21b82AA7149c8Fd0562E78b740937442FfD43094);
        lendSigners.push(0xcD0cDa37f68a6758f86a4e2910E60174af1190B5);
        lendSigners.push(0x59F8D74Fe49d5ebEAc069E3baf07eB4b614BD5A7);
        lendSigners.push(0x28939ef21690Fe8358E93d661d1ce6d7fA9154F3);
        lendSigners.push(0xd0e99d6A51201C24421cD6DAfFFeE4f0E08BCd91);
        lendSigners.push(0xeF83852FaBd22bda23857abF171e05Bae9463F95);
        lendSigners.push(0x62c89F5768D0FeC0915fb614C5eDd9fdeaA2A3fd);
        emergencyBrakesSigners.push(0x9D557BDA79f6F4785C88997Ac180FFe1c3d0A62b);
        emergencyBrakesSigners.push(0xd0e99d6A51201C24421cD6DAfFFeE4f0E08BCd91);
        emergencyBrakesSigners.push(0x912e21CdA3D7012146da4Df33309d860a9eb0bEb);
        emergencyBrakesSigners.push(0xeD20740c4cE9A61CE41bb3954186aFa0F5F80D9b);
        emergencyBrakesSigners.push(0xeF83852FaBd22bda23857abF171e05Bae9463F95);
        emergencyBrakesSigners.push(0x62c89F5768D0FeC0915fb614C5eDd9fdeaA2A3fd);
        _nameAll(lendSigners, "committees.lendSigners.");
        _nameAll(emergencyBrakesSigners, "committees.emergencyBrakesSigners.");

        tokens.weth = named(0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2, "tokens.weth");
        tokens.wstEth = named(0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0, "tokens.wstEth");
        tokens.stEth = named(0xae7ab96520DE3A18E5e111B5EaAb095312D7fE84, "tokens.stEth");
        tokens.usdc = named(0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48, "tokens.usdc");
        tokens.dejaaa = named(0xAAA0008C8CF3A7Dca931adaF04336A5D808C82Cc, "tokens.dejaaa");
        tokens.dejtrsy = named(0xA6233014B9b7aaa74f38fa1977ffC7A89642dC72, "tokens.dejtrsy");

        feeds.dejaaaVault = named(0x4865BC9701fBD1207A7B50e2aF442C7DAf154c9c, "feeds.dejaaaVault");
        feeds.dejtrsyVault = named(0x18Ab9fC0B2e4Fef9e0e03c8EC63BA287a3238257, "feeds.dejtrsyVault");

        wethWstethMarket.id = Id.wrap(0xe4af8961b4e5a779b85d8c461be1007e4b78a7933976e0a5f23121682020de29);
        wethWstethMarket.oracle = named(0x20a078F9940dC05C46De4153D1bCbd54D2b5b151, "wethWsteth.oracle");
        wethWstethMarket.oracleImpl = named(0xEA67847D37069bF385983c6f58e59dD6011A59a0, "wethWsteth.oracle.impl");
        wethWstethMarket.guardianSignals =
            named(0xc8a8CBBF4c55980F85332fD8470DF0fC52d690aC, "wethWsteth.guardianSignals");
        wethWstethMarket.controller = named(0xCF1B266d320CA9c0d4e13eF2C46465962F040e88, "wethWsteth.controller");
        wethWstethMarket.vault = named(0xd8765FA896be3D30A49B9a7d95453E34E2c7A056, "wethWsteth.vault");
        wethWstethMarket.irmConfig = named(0x6076f89f5Cd68c526C73eA1F730d9ce8f05301a6, "wethWsteth.irmConfig");

        // Until USDC/deJAAA's record: USDC/deJAAA deployed in the test, USDC/deJTRSY from its record, both activated
        // in the test.
        usdcDejaaaMarket = _testMarket(new DeployUsdcDejaaaMainnet(), "usdcDejaaa");
        usdcDejtrsyMarket = _testMarket(new DeployUsdcDejtrsyMainnet(), "usdcDejtrsy");
        _activateMarkets();
        named(usdcDejaaaMarket.guardianSignals, "centrifuge.guardianSignals");
    }

    // ---
    // PROTOCOL
    // ---

    function test_core() public checks("core", "LidoLend", protocol.core) {
        LidoLend core = LidoLend(protocol.core);

        ossifiableProxy({admin: protocol.agent, implementation: implementations.core});

        expect(core.DOMAIN_SEPARATOR, 0x6793b670e0cbad31fb5f11bb7c8efbe9dc7daa1b650bf03f8ee9bca0ecc2f4c4);
        expect(core.owner, protocol.ownerFacade);
        expect(core.feeRecipient, protocol.agent);
        expect(core.isInitialized, true);
        expect(core.isIrmEnabled, protocol.irmRouter, true);
        expect(core.isIrmEnabled, protocol.adaptiveCurveIrm, false);
        expect(core.isLltvEnabled, 0.98 ether, true);
        expect(core.isLltvEnabled, 0.95 ether, false);
        expect(core.isLltvEnabled, 0.94e18, true);
        expect(core.isLltvEnabled, 0.965e18, true);
        expect(core.market, wethWstethMarket.id, [moves(), moves(), moves(), moves(), moves(), exactly(0.1 ether)]);
        expect(core.market, usdcDejaaaMarket.id, [moves(), moves(), moves(), moves(), moves(), exactly(0.05e18)]);
        expect(core.market, usdcDejtrsyMarket.id, [moves(), moves(), moves(), moves(), moves(), exactly(0.01e18)]);
        expect(core.marketController, wethWstethMarket.id, wethWstethMarket.controller);
        expect(core.marketController, usdcDejaaaMarket.id, usdcDejaaaMarket.controller);
        expect(core.marketController, usdcDejtrsyMarket.id, usdcDejtrsyMarket.controller);
        expect(
            core.idToMarketParams,
            wethWstethMarket.id,
            MarketParams({
                loanToken: tokens.weth,
                collateralToken: tokens.wstEth,
                oracle: wethWstethMarket.oracle,
                irm: protocol.irmRouter,
                lltv: 0.98 ether
            })
        );
        expect(
            core.idToMarketParams,
            usdcDejaaaMarket.id,
            MarketParams({
                loanToken: tokens.usdc,
                collateralToken: tokens.dejaaa,
                oracle: usdcDejaaaMarket.oracle,
                irm: protocol.irmRouter,
                lltv: 0.94e18
            })
        );
        expect(
            core.idToMarketParams,
            usdcDejtrsyMarket.id,
            MarketParams({
                loanToken: tokens.usdc,
                collateralToken: tokens.dejtrsy,
                oracle: usdcDejtrsyMarket.oracle,
                irm: protocol.irmRouter,
                lltv: 0.965e18
            })
        );
        expect(core.isSettlementEnabled, wethWstethMarket.id, true);
        expect(core.isSettlementEnabled, usdcDejaaaMarket.id, true);
        expect(core.isSettlementEnabled, usdcDejtrsyMarket.id, true);

        skip(core.extSloads.selector);
        skip(core.isAuthorized.selector);
        skip(core.nonce.selector);
        skip(core.position.selector);
    }

    function test_core_implementation() public reads("core.implementation", "LidoLend", implementations.core) {
        LidoLend core = LidoLend(implementations.core);

        expect(core.DOMAIN_SEPARATOR, 0x6c2ce0609a26463e069a3b36b5dfcfa99a6d2490c035cce5742f066094a0833f);
        expect(core.feeRecipient, address(0));
        expect(core.isInitialized, true);
        expect(core.owner, address(0));
    }

    function test_ownerFacade() public checks("ownerFacade", "LidoLendOwner", protocol.ownerFacade) {
        LidoLendOwner owner = LidoLendOwner(protocol.ownerFacade);

        expect(owner.LIDO_LEND, protocol.core);
        _accessControlEnumerable(owner.supportsInterface);

        roles(owner.DEFAULT_ADMIN_ROLE, protocol.agent);
        roles(owner.FEE_MANAGER_ROLE, protocol.executor);
        roles(owner.GUARDIAN_MANAGER_ROLE, protocol.executor);
        roles(owner.MARKET_CREATOR_ROLE, protocol.executor);
        roles(owner.MARKET_MANAGER_ROLE, protocol.executor);
    }

    function test_marketFactory() public checks("marketFactory", "LidoLendMarketFactory", protocol.factory) {
        LidoLendMarketFactory f = LidoLendMarketFactory(protocol.factory);

        expect(f.ADMIN, protocol.agent);
        expect(f.CIRCUIT_BREAKER, protocol.circuitBreaker);
        expect(f.CONTROLLER_IMPL, implementations.marketController);
        expect(f.ERC4626_WRAPPER_IMPL, implementations.vault);
        expect(f.GUARDIAN_SIGNALS_IMPL, implementations.guardianSignals);
        expect(f.IRM_ROUTER, protocol.irmRouter);
        expect(f.LIDO_LEND, protocol.core);
        expect(f.LIDO_LEND_OWNER, protocol.ownerFacade);
        expect(f.RESEAL_MANAGER, protocol.resealManager);
        expect(f.RISK_STEWARD_DASHBOARD, protocol.dashboard);

        skip(f.validateERC4626Wrapper.selector);
        skip(f.validateGuardianSignals.selector);
        skip(f.validateMarketController.selector);
    }

    function test_irmConfigFactory() public checks("irmConfigFactory", "IrmConfigFactory", protocol.irmConfigFactory) {
        skip(IrmConfigFactory.getAdaptiveCurveConfig.selector);
        skip(IrmConfigFactory.getLinearKinkConfig.selector);
    }

    function test_irmRouter() public checks("irmRouter", "IrmRouter", protocol.irmRouter) {
        IIrmRouterViews r = IIrmRouterViews(protocol.irmRouter);

        ossifiableProxy({admin: protocol.agent, implementation: implementations.irmRouter});

        expect(r.MORPHO, protocol.core);
        expect(r.isInitialized, true);
        expect(r.owner, protocol.agent);
        expect(r.manager, protocol.executor);
        expect(r.marketIrm, wethWstethMarket.id, protocol.adaptiveCurveIrm);
        expect(r.marketIrm, usdcDejaaaMarket.id, protocol.adaptiveCurveIrm);
        expect(r.marketIrm, usdcDejtrsyMarket.id, protocol.adaptiveCurveIrm);

        skip(r.borrowRateView.selector);
    }

    function test_irmRouter_implementation()
        public
        reads("irmRouter.implementation", "IrmRouter", implementations.irmRouter)
    {
        IIrmRouterViews r = IIrmRouterViews(implementations.irmRouter);

        expect(r.MORPHO, protocol.core);
        expect(r.isInitialized, true);
        expect(r.manager, address(0));
        expect(r.owner, address(0));
    }

    function test_adaptiveCurveIrm() public checks("adaptiveCurveIrm", "AdaptiveCurveIrm", protocol.adaptiveCurveIrm) {
        IAdaptiveCurveIrmViews irm = IAdaptiveCurveIrmViews(protocol.adaptiveCurveIrm);

        expect(irm.ROUTER, protocol.irmRouter);
        expect(irm.owner, protocol.agent);
        expect(irm.manager, protocol.executor);
        expect(irm.marketCurveConfig, wethWstethMarket.id, wethWstethMarket.irmConfig);
        expect(irm.marketCurveConfig, usdcDejaaaMarket.id, usdcDejaaaMarket.irmConfig);
        expect(irm.marketCurveConfig, usdcDejtrsyMarket.id, usdcDejtrsyMarket.irmConfig);

        skip(irm.borrowRateView.selector);
        skip(irm.rateAtTarget.selector);
    }

    function test_dashboard() public checks("dashboard", "RiskStewardDashboard", protocol.dashboard) {
        RiskStewardDashboard d = RiskStewardDashboard(protocol.dashboard);

        expect(d.LIDO_LEND, protocol.core);
        expect(d.marketStewards, wethWstethMarket.id, list(committees.riskSteward));
        expect(d.marketStewards, usdcDejaaaMarket.id, list(committees.riskSteward));
        expect(d.marketStewards, usdcDejtrsyMarket.id, list(committees.riskSteward));
        expect(d.isMarketSteward, wethWstethMarket.id, committees.riskSteward, true);
        expect(d.isMarketSteward, usdcDejaaaMarket.id, committees.riskSteward, true);
        expect(d.isMarketSteward, usdcDejtrsyMarket.id, committees.riskSteward, true);
        _accessControlEnumerable(d.supportsInterface);

        roles(d.DEFAULT_ADMIN_ROLE, protocol.agent);
        roles(d.STEWARD_ADMIN_ROLE, protocol.executor);
    }

    function test_circuitBreaker() public checks("circuitBreaker", "CircuitBreaker", protocol.circuitBreaker) {
        ICircuitBreakerViews cb = ICircuitBreakerViews(protocol.circuitBreaker);

        expect(cb.ADMIN, protocol.executor);
        expect(cb.MIN_HEARTBEAT_INTERVAL, 30 days);
        expect(cb.MAX_HEARTBEAT_INTERVAL, 1095 days);
        expect(cb.MIN_PAUSE_DURATION, 5 days);
        expect(cb.MAX_PAUSE_DURATION, 60 days);
        expect(cb.heartbeatInterval, 365 days);
        expect(cb.pauseDuration, 21 days);
        address[] memory pausables = new address[](3);
        pausables[0] = wethWstethMarket.controller;
        pausables[1] = usdcDejaaaMarket.controller;
        pausables[2] = usdcDejtrsyMarket.controller;
        expect(cb.getPausables, pausables);
        expect(cb.getPausableCount, committees.pauser, 3);
        expect(cb.getPauser, wethWstethMarket.controller, committees.pauser);
        expect(cb.getPauser, usdcDejaaaMarket.controller, committees.pauser);
        expect(cb.getPauser, usdcDejtrsyMarket.controller, committees.pauser);
        // The pauser's heartbeats move these.
        expect(cb.heartbeatExpiry, committees.pauser, moves());
        expect(cb.isPauserLive, committees.pauser, moves());
    }

    function test_morphoExitBook() public checks("morphoExitBook", "MorphoExitBook", exitBooks.morpho) {
        MorphoExitBook b = MorphoExitBook(exitBooks.morpho);

        expect(b.MORPHO, protocol.core);
        expect(b.MAX_PRIORITY_FEE, 0.1 ether);
        expect(b.MAX_REQUEST_LIFETIME, 90 days);
        expect(b.MAX_SERVICE_FEE, 0.25 ether);
        expect(b.feeRecipient, protocol.agent);
        expect(b.serviceFee, 0);
        expect(b.paused, false);
        expect(b.lastRequestId, 0);
        expect(b.isMarketAllowed, wethWstethMarket.id, false);
        expect(b.isMarketAllowed, usdcDejaaaMarket.id, false);
        expect(b.isMarketAllowed, usdcDejtrsyMarket.id, false);
        _accessControlEnumerable(b.supportsInterface);

        roles(b.DEFAULT_ADMIN_ROLE, protocol.agent);
        roles(b.ALLOWLIST_MANAGER_ROLE, protocol.executor);
        roles(b.PAUSER_ROLE, committees.riskSteward);
        roles(b.FEE_MANAGER_ROLE);
        roles(b.RECOVERER_ROLE);
        roles(b.RESUMER_ROLE);

        skip(b.getExitRequest.selector);
        skip(b.getOwnerRequestCount.selector);
        skip(b.getOwnerRequestIds.selector);
        skip(b.getRequests.selector);
        skip(b.marketParamsOf.selector);
    }

    function test_erc4626ExitBook() public checks("erc4626ExitBook", "Erc4626ExitBook", exitBooks.erc4626) {
        Erc4626ExitBook b = Erc4626ExitBook(exitBooks.erc4626);

        expect(b.MAX_PRIORITY_FEE, 0.1 ether);
        expect(b.MAX_REQUEST_LIFETIME, 90 days);
        expect(b.MAX_SERVICE_FEE, 0.25 ether);
        expect(b.feeRecipient, protocol.agent);
        expect(b.serviceFee, 0);
        expect(b.paused, false);
        expect(b.lastRequestId, 0);
        expect(b.isVaultAllowed, wethWstethMarket.vault, false);
        expect(b.isVaultAllowed, usdcDejaaaMarket.vault, false);
        expect(b.isVaultAllowed, usdcDejtrsyMarket.vault, false);
        _accessControlEnumerable(b.supportsInterface);

        roles(b.DEFAULT_ADMIN_ROLE, protocol.agent);
        roles(b.ALLOWLIST_MANAGER_ROLE, protocol.executor);
        roles(b.PAUSER_ROLE, committees.riskSteward);
        roles(b.FEE_MANAGER_ROLE);
        roles(b.RECOVERER_ROLE);
        roles(b.RESUMER_ROLE);

        skip(b.getExitRequest.selector);
        skip(b.getOwnerRequestCount.selector);
        skip(b.getOwnerRequestIds.selector);
        skip(b.getRequests.selector);
        skip(b.vaultOf.selector);
    }

    // ---
    // MARKET IMPLEMENTATIONS
    // ---

    // Behind the markets' proxies: initializers disabled, no state.

    function test_implementations_guardianSignals()
        public
        checks("implementations.guardianSignals", "GuardianSignals", implementations.guardianSignals)
    {
        GuardianSignals g = GuardianSignals(implementations.guardianSignals);

        slot(INITIALIZABLE_SLOT, DISABLED_INITIALIZERS);

        expect(g.MAX_GUARDIANS_COUNT, 32);
        expect(g.MAX_SUSPECT_WINDOW, 30 days);
        expect(g.getGuardians, list(), list());
        expect(g.getHeartbeats, list(), new uint40[](0));
        expect(g.getQuorum, 0);
        expect(g.getQuorumFrontier, exactly(0));
        expect(g.getSuspectWindow, 0);
        _accessControlEnumerable(g.supportsInterface);

        roles(g.ACCESS_LIMITER_ROLE);
        roles(g.ACCESS_RESTORER_ROLE);
        roles(g.DEFAULT_ADMIN_ROLE);
        roles(g.MANAGER_ROLE);

        skip(g.getDelegate.selector);
        skip(g.getFlaggedBy.selector);
        skip(g.getGuardianCount.selector);
        skip(g.getHeartbeat.selector);
        skip(g.getOpinion.selector);
        skip(g.getSuspectedBy.selector);
        skip(g.isBanned.selector);
        skip(g.isGuardian.selector);
    }

    function test_implementations_controller()
        public
        checks("implementations.controller", "LidoLendMarketController", implementations.marketController)
    {
        LidoLendMarketController c = LidoLendMarketController(implementations.marketController);

        slot(INITIALIZABLE_SLOT, DISABLED_INITIALIZERS);

        expect(c.LIDO_LEND, protocol.core);
        expect(c.MAX_BORROW_SHARE_RATE, 10_000_000);
        expect(c.PAUSE_INFINITELY, type(uint256).max);
        expect(
            c.collateralActivationConfig,
            CollateralActivationConfig({
                minActivationDelay: 0,
                maxActivationDelay: 0,
                maxDelayInflow: 0,
                minDepositAmount: 0,
                activatingLockDuration: 0,
                minActivationAmount: 0,
                maxGuardiansQuorumDelay: 0,
                delayPerStrike: 0,
                delayPerSuspect: 0
            })
        );
        expect(c.getResumeSinceTimestamp, 0);
        expect(c.guardianSignals, address(0));
        expect(c.isFrozen, false);
        expect(c.isPaused, false);
        expect(c.marketId, Id.wrap(0));
        expect(
            c.settlementConfig,
            SettlementConfig({sliceFloorBps: 0, sliceFloorAssets: 0, fullCutBelowCollateral: 0, ltvStepBps: 0})
        );
        expect(c.supplyCap, 0);
        _accessControlEnumerable(c.supportsInterface);

        roles(c.DEFAULT_ADMIN_ROLE);
        roles(c.FREEZER_ROLE);
        roles(c.MANAGER_ROLE);
        roles(c.PAUSER_ROLE);
        roles(c.RESUMER_ROLE);
        roles(c.UNFREEZER_ROLE);

        skip(c.currentActivationDelay.selector);
        skip(c.currentInflow.selector);
        skip(c.hasBadDebt.selector);
        skip(c.hasInstantActivation.selector);
        skip(c.maxDeposit.selector);
        skip(c.maxWithdrawableAssets.selector);
        skip(c.nextSettlementBorrower.selector);
        skip(c.positionOf.selector);
        skip(c.settlementBorrowers.selector);
        skip(c.settlementBorrowersCount.selector);
        skip(c.settlementFor.selector);
        skip(c.settlementLtv.selector);
    }

    function test_implementations_vault()
        public
        checks("implementations.vault", "LidoLendERC4626", implementations.vault)
    {
        LidoLendERC4626 v = LidoLendERC4626(implementations.vault);

        slot(INITIALIZABLE_SLOT, DISABLED_INITIALIZERS);

        expect(v.DEFAULT_MAX_SETTLEMENT_ITERATIONS, 50);
        expect(v.LIDO_LEND, protocol.core);
        expect(v.asset, address(0));
        expect(v.controller, address(0));
        expect(v.decimals, 0);
        expect(v.managedSupplyShares, 0);
        expect(v.marketId, Id.wrap(0));
        expect(v.marketParams, MarketParams(address(0), address(0), address(0), address(0), 0));
        expect(v.name, "");
        expect(v.symbol, "");
        expect(v.totalAssets, 0);
        expect(v.totalSupply, 0);

        skip(v.allowance.selector);
        skip(v.balanceOf.selector);
        skip(v.convertToAssets.selector);
        skip(v.convertToShares.selector);
        skip(v.maxDeposit.selector);
        skip(v.maxMint.selector);
        skip(v.maxRedeem.selector);
        skip(v.maxWithdraw.selector);
        skip(v.previewDeposit.selector);
        skip(v.previewMint.selector);
        skip(v.previewRedeem.selector);
        skip(v.previewWithdraw.selector);
    }

    // ---
    // BUNDLER
    // ---

    function test_bundler_bundler3() public checks("bundler.bundler3", "Bundler3", bundler.bundler) {
        IBundler3Views b = IBundler3Views(bundler.bundler);

        expect(b.initiator, address(0));
        expect(b.reenterHash, bytes32(0));
    }

    function test_bundler_generalAdapter()
        public
        checks("bundler.generalAdapter", "EthereumGeneralAdapter1", bundler.generalAdapter)
    {
        IGeneralAdapterViews a = IGeneralAdapterViews(bundler.generalAdapter);

        expect(a.BUNDLER3, bundler.bundler);
        expect(a.MORPHO, protocol.core);
        expect(a.ST_ETH, tokens.stEth);
        expect(a.WRAPPED_NATIVE, tokens.weth);
        expect(a.WST_ETH, tokens.wstEth);
    }

    function test_bundler_vaultAdapter()
        public
        checks("bundler.vaultAdapter", "LidoLendVaultAdapter", bundler.vaultAdapter)
    {
        expect(LidoLendVaultAdapter(payable(bundler.vaultAdapter)).BUNDLER3, bundler.bundler);
    }

    // ---
    // EASY TRACK
    // ---

    // Easy Track and the factories DAO vote 207 registered.

    function test_easyTrack_easyTrack()
        public
        checks("easyTrack.easyTrack", "MainnetState.t.sol:IEasyTrackViews", easyTrack.easyTrack)
    {
        IEasyTrackViews et = IEasyTrackViews(easyTrack.easyTrack);

        expect(et.evmScriptExecutor, protocol.executor);
        expect(
            et.evmScriptFactoryPermissions,
            easyTrackFactories.activateMarket,
            bytes.concat(
                hex"f6f1565f4fd3d29e6bdab86764a50bcde381422f" hex"2078614b",
                hex"81b7cc9523b30429110282d90db2fa90ff443d91" hex"4451cfc5",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"bee60e2e",
                hex"c3c241bc213ef3ba16234a7c689999209ce515d7" hex"182d4cbb",
                hex"d0a81a130a303237d338a0b5835edcb011ab3afd" hex"338d93fc",
                hex"3f107d1fbca49f425321cb27f6ef5cbb94a72c41" hex"9e90390c",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"2b4f013c"
            )
        );
        expect(
            et.evmScriptFactoryPermissions,
            easyTrackFactories.circuitBreakerActions,
            bytes.concat(
                hex"d0a81a130a303237d338a0b5835edcb011ab3afd" hex"338d93fc",
                hex"d0a81a130a303237d338a0b5835edcb011ab3afd" hex"c9387332",
                hex"d0a81a130a303237d338a0b5835edcb011ab3afd" hex"71a99c22"
            )
        );
        expect(
            et.evmScriptFactoryPermissions,
            easyTrackFactories.guardianActions,
            bytes.concat(
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"85431596",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"f3ad2cac",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"3cab947d",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"d9101d17",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"df03d75d",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"42abe0fd"
            )
        );
        expect(
            et.evmScriptFactoryPermissions,
            easyTrackFactories.marketManagerActions,
            bytes.concat(
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"6835da96",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"084f4e3f",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"3d15094a",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"bf96eb01",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"c49495df",
                hex"85378a1073e8f338e11a97e090e47e2f0fdd3d5a" hex"2b4f013c"
            )
        );
        expect(
            et.evmScriptFactoryPermissions,
            easyTrackFactories.riskStewardActions,
            bytes.concat(
                hex"c3c241bc213ef3ba16234a7c689999209ce515d7" hex"182d4cbb",
                hex"c3c241bc213ef3ba16234a7c689999209ce515d7" hex"9fdcc880"
            )
        );
        expect(
            et.evmScriptFactoryPermissions,
            easyTrackFactories.applyIrmConfig,
            bytes.concat(
                hex"026a770badc7126c7252ef8d407e5b9c56147491" hex"151c1ade",
                hex"f6f1565f4fd3d29e6bdab86764a50bcde381422f" hex"2078614b"
            )
        );
        expect(et.evmScriptFactoryPermissions, easyTrackFactories.exitBookActions, "");
        expect(et.isEVMScriptFactory, easyTrackFactories.activateMarket, true);
        expect(et.isEVMScriptFactory, easyTrackFactories.circuitBreakerActions, true);
        expect(et.isEVMScriptFactory, easyTrackFactories.guardianActions, true);
        expect(et.isEVMScriptFactory, easyTrackFactories.marketManagerActions, true);
        expect(et.isEVMScriptFactory, easyTrackFactories.riskStewardActions, true);
        expect(et.isEVMScriptFactory, easyTrackFactories.applyIrmConfig, true);
        expect(et.isEVMScriptFactory, easyTrackFactories.exitBookActions, false);

        // Easy Track's own roles and limits belong to the DAO's Easy Track setup, which this spec does not describe.
        skip(et.CANCEL_ROLE.selector);
        skip(et.DEFAULT_ADMIN_ROLE.selector);
        skip(et.PAUSE_ROLE.selector);
        skip(et.UNPAUSE_ROLE.selector);
        skip(et.getRoleAdmin.selector);
        skip(et.hasRole.selector);
        skip(et.MAX_MOTIONS_LIMIT.selector);
        skip(et.MAX_OBJECTIONS_THRESHOLD.selector);
        skip(et.MIN_MOTION_DURATION.selector);
        skip(et.canObjectToMotion.selector);
        skip(et.evmScriptFactories.selector);
        skip(et.getEVMScriptFactories.selector);
        skip(et.getMotion.selector);
        skip(et.getMotions.selector);
        skip(et.governanceToken.selector);
        skip(et.motionDuration.selector);
        skip(et.motions.selector);
        skip(et.motionsCountLimit.selector);
        skip(et.objections.selector);
        skip(et.objectionsThreshold.selector);
        skip(et.paused.selector);
        skip(et.supportsInterface.selector);
    }

    function test_easyTrack_preseeder()
        public
        checks("easyTrack.preseeder", "MainnetState.t.sol:ILidoLendPreseederViews", easyTrack.preseeder)
    {
        ILidoLendPreseederViews p = ILidoLendPreseederViews(easyTrack.preseeder);

        expect(p.PRESEED_RECIPIENT, 0x000000000000000000000000000000000000dEaD);
        expect(p.lidoLend, protocol.core);
        expect(p.supportsInterface, 0x01ffc9a7, true);
        expect(p.supportsInterface, 0x7965db0b, true);

        // Access control without enumeration: the holders come from its role events.
        grantedRoles(p.DEFAULT_ADMIN_ROLE, PRESEEDER_BLOCK, protocol.agent);
        grantedRoles(p.ERC20_RECOVERER, PRESEEDER_BLOCK, protocol.agent);
        grantedRoles(p.EXECUTOR_ROLE, PRESEEDER_BLOCK, protocol.executor);

        skip(p.previewPreseed.selector);
        skip(p.validatePreseed.selector);
    }

    function test_easyTrack_activateMarket()
        public
        checks(
            "easyTrack.activateMarket",
            "MainnetState.t.sol:ILidoLendActivateMarketViews",
            easyTrackFactories.activateMarket
        )
    {
        ILidoLendActivateMarketViews f = ILidoLendActivateMarketViews(easyTrackFactories.activateMarket);

        expect(f.circuitBreaker, protocol.circuitBreaker);
        expect(f.configurableIrm, protocol.adaptiveCurveIrm);
        expect(f.irmRouter, protocol.irmRouter);
        expect(f.lidoLend, protocol.core);
        expect(f.lidoLendMarketFactory, protocol.factory);
        expect(f.lidoLendOwner, protocol.ownerFacade);
        expect(f.lidoLendPreseeder, easyTrack.preseeder);
        expect(f.riskStewardDashboard, protocol.dashboard);
        expect(f.trustedCaller, easyTrack.trustedCaller);

        skip(f.createEVMScript.selector);
        skip(f.decodeEVMScriptCallData.selector);
    }

    function test_easyTrack_circuitBreakerActions()
        public
        checks(
            "easyTrack.circuitBreakerActions",
            "MainnetState.t.sol:ILidoLendCircuitBreakerActionsViews",
            easyTrackFactories.circuitBreakerActions
        )
    {
        ILidoLendCircuitBreakerActionsViews f =
            ILidoLendCircuitBreakerActionsViews(easyTrackFactories.circuitBreakerActions);

        expect(f.circuitBreaker, protocol.circuitBreaker);
        expect(f.lidoLend, protocol.core);
        expect(f.trustedCaller, easyTrack.trustedCaller);

        skip(f.createEVMScript.selector);
        skip(f.decodeConfigValuePayload.selector);
        skip(f.decodeEVMScriptCallData.selector);
        skip(f.decodeRegisterPauserPayload.selector);
    }

    function test_easyTrack_guardianActions()
        public
        checks(
            "easyTrack.guardianActions",
            "MainnetState.t.sol:ILidoLendGuardianActionsViews",
            easyTrackFactories.guardianActions
        )
    {
        ILidoLendGuardianActionsViews f = ILidoLendGuardianActionsViews(easyTrackFactories.guardianActions);

        expect(f.lidoLend, protocol.core);
        expect(f.lidoLendOwner, protocol.ownerFacade);
        expect(f.trustedCaller, easyTrack.trustedCaller);

        skip(f.createEVMScript.selector);
        skip(f.decodeAddGuardianPayload.selector);
        skip(f.decodeEVMScriptCallData.selector);
        skip(f.decodeRemoveGuardianPayload.selector);
        skip(f.decodeReplaceGuardianPayload.selector);
        skip(f.decodeSetGuardiansQuorumPayload.selector);
        skip(f.decodeSetSuspectWindowPayload.selector);
        skip(f.decodeUnbanAccountsPayload.selector);
    }

    function test_easyTrack_marketManagerActions()
        public
        checks(
            "easyTrack.marketManagerActions",
            "MainnetState.t.sol:ILidoLendMarketManagerActionsViews",
            easyTrackFactories.marketManagerActions
        )
    {
        ILidoLendMarketManagerActionsViews f =
            ILidoLendMarketManagerActionsViews(easyTrackFactories.marketManagerActions);

        expect(f.lidoLend, protocol.core);
        expect(f.lidoLendOwner, protocol.ownerFacade);
        expect(f.trustedCaller, easyTrack.trustedCaller);

        skip(f.createEVMScript.selector);
        skip(f.decodeEVMScriptCallData.selector);
        skip(f.decodeSetCollateralActivationConfigPayload.selector);
        skip(f.decodeSetFeePayload.selector);
        skip(f.decodeSetInstantActivationPayload.selector);
        skip(f.decodeSetSettlementConfigPayload.selector);
        skip(f.decodeSetSupplyCapPayload.selector);
        skip(f.decodeUnfreezeMarketsPayload.selector);
    }

    function test_easyTrack_riskStewardActions()
        public
        checks(
            "easyTrack.riskStewardActions",
            "MainnetState.t.sol:ILidoLendRiskStewardActionsViews",
            easyTrackFactories.riskStewardActions
        )
    {
        ILidoLendRiskStewardActionsViews f = ILidoLendRiskStewardActionsViews(easyTrackFactories.riskStewardActions);

        expect(f.riskStewardDashboard, protocol.dashboard);
        expect(f.trustedCaller, easyTrack.trustedCaller);

        skip(f.createEVMScript.selector);
        skip(f.decodeEVMScriptCallData.selector);
        skip(f.decodeRiskStewardPayload.selector);
    }

    function test_easyTrack_applyIrmConfig()
        public
        checks(
            "easyTrack.applyIrmConfig",
            "MainnetState.t.sol:ILidoLendApplyIrmConfigViews",
            easyTrackFactories.applyIrmConfig
        )
    {
        ILidoLendApplyIrmConfigViews f = ILidoLendApplyIrmConfigViews(easyTrackFactories.applyIrmConfig);

        expect(f.configurableIrm, protocol.adaptiveCurveIrm);
        expect(f.irmRouter, protocol.irmRouter);
        expect(f.lidoLend, protocol.core);
        expect(f.trustedCaller, easyTrack.trustedCaller);

        skip(f.createEVMScript.selector);
        skip(f.decodeEVMScriptCallData.selector);
    }

    function test_easyTrack_exitBookActions()
        public
        checks(
            "easyTrack.exitBookActions",
            "MainnetState.t.sol:ILidoLendExitBookActionsViews",
            easyTrackFactories.exitBookActions
        )
    {
        ILidoLendExitBookActionsViews f = ILidoLendExitBookActionsViews(easyTrackFactories.exitBookActions);

        expect(f.erc4626ExitBook, exitBooks.erc4626);
        expect(f.morphoExitBook, exitBooks.morpho);
        expect(f.trustedCaller, easyTrack.trustedCaller);

        skip(f.createEVMScript.selector);
        skip(f.decodeEVMScriptCallData.selector);
        skip(f.decodeSetErc4626ExitBookAllowedPayload.selector);
        skip(f.decodeSetMorphoExitBookAllowedPayload.selector);
    }

    // ---
    // WETH/wstETH
    // ---

    function test_wethWsteth_oracle() public checks("wethWsteth.oracle", "WstEthRateOracle", wethWstethMarket.oracle) {
        WstEthRateOracle o = WstEthRateOracle(wethWstethMarket.oracle);

        ossifiableProxy({admin: protocol.agent, implementation: wethWstethMarket.oracleImpl});

        expect(o.WSTETH, tokens.wstEth);
        // Moves with the wstETH rate; the fork suites check it against the rate.
        expect(o.price, moves());
    }

    function test_wethWsteth_guardianSignals()
        public
        checks("wethWsteth.guardianSignals", "GuardianSignals", wethWstethMarket.guardianSignals)
    {
        GuardianSignals g = GuardianSignals(wethWstethMarket.guardianSignals);

        ossifiableProxy({admin: protocol.agent, implementation: implementations.guardianSignals});

        expect(g.getGuardianCount, 1);
        expect(g.getGuardians, list(committees.riskSteward), list(committees.riskStewardDelegate));
        expect(g.getQuorum, 1);
        expect(g.getSuspectWindow, 1 days);
        expect(g.getDelegate, committees.riskSteward, committees.riskStewardDelegate);
        // The guardians' heartbeats move these.
        expect(g.getHeartbeat, committees.riskSteward, moves());
        expect(g.getQuorumFrontier, moves());

        roles(g.DEFAULT_ADMIN_ROLE, protocol.agent);
        roles(g.MANAGER_ROLE, protocol.ownerFacade);
        roles(g.ACCESS_LIMITER_ROLE);
        roles(g.ACCESS_RESTORER_ROLE, protocol.ownerFacade);

        skip(g.MAX_GUARDIANS_COUNT.selector);
        skip(g.MAX_SUSPECT_WINDOW.selector);
        skip(g.getFlaggedBy.selector);
        skip(g.getHeartbeats.selector);
        skip(g.getOpinion.selector);
        skip(g.getSuspectedBy.selector);
        skip(g.isBanned.selector);
        skip(g.isGuardian.selector);
        skip(g.supportsInterface.selector);
    }

    function test_wethWsteth_controller()
        public
        checks("wethWsteth.controller", "LidoLendMarketController", wethWstethMarket.controller)
    {
        LidoLendMarketController c = LidoLendMarketController(wethWstethMarket.controller);

        ossifiableProxy({admin: protocol.agent, implementation: implementations.marketController});

        expect(c.LIDO_LEND, protocol.core);
        expect(c.marketId, wethWstethMarket.id);
        expect(c.guardianSignals, wethWstethMarket.guardianSignals);
        expect(c.supplyCap, 5_000 ether);
        expect(
            c.collateralActivationConfig,
            CollateralActivationConfig({
                minActivationDelay: 1 hours,
                maxActivationDelay: 4 hours,
                maxDelayInflow: 1_000 ether,
                minDepositAmount: 1 ether,
                activatingLockDuration: 0,
                minActivationAmount: 10 ether,
                maxGuardiansQuorumDelay: 48 hours,
                delayPerStrike: 12 hours,
                delayPerSuspect: 12 hours
            })
        );
        expect(
            c.settlementConfig,
            SettlementConfig({
                sliceFloorBps: 100, sliceFloorAssets: 10 ether, fullCutBelowCollateral: 10 ether, ltvStepBps: 100
            })
        );
        expect(c.isPaused, false);
        expect(c.isFrozen, false);
        expect(c.hasBadDebt, false);
        expect(c.currentInflow, moves());
        expect(c.settlementBorrowersCount, moves());

        roles(c.DEFAULT_ADMIN_ROLE, protocol.agent);
        roles(c.FREEZER_ROLE, protocol.dashboard);
        roles(c.MANAGER_ROLE, protocol.ownerFacade, protocol.dashboard);
        roles(c.PAUSER_ROLE, protocol.circuitBreaker, protocol.resealManager);
        roles(c.RESUMER_ROLE, protocol.resealManager);
        roles(c.UNFREEZER_ROLE, protocol.ownerFacade);

        skip(c.MAX_BORROW_SHARE_RATE.selector);
        skip(c.PAUSE_INFINITELY.selector);
        skip(c.currentActivationDelay.selector);
        skip(c.getResumeSinceTimestamp.selector);
        skip(c.hasInstantActivation.selector);
        skip(c.maxDeposit.selector);
        skip(c.maxWithdrawableAssets.selector);
        skip(c.nextSettlementBorrower.selector);
        skip(c.positionOf.selector);
        skip(c.settlementBorrowers.selector);
        skip(c.settlementFor.selector);
        skip(c.settlementLtv.selector);
        skip(c.supportsInterface.selector);
    }

    function test_wethWsteth_vault() public checks("wethWsteth.vault", "LidoLendERC4626", wethWstethMarket.vault) {
        LidoLendERC4626 v = LidoLendERC4626(wethWstethMarket.vault);

        ossifiableProxy({admin: protocol.agent, implementation: implementations.vault});

        expect(v.LIDO_LEND, protocol.core);
        expect(v.controller, wethWstethMarket.controller);
        expect(v.asset, tokens.weth);
        expect(v.marketId, wethWstethMarket.id);
        expect(
            v.marketParams,
            MarketParams({
                loanToken: tokens.weth,
                collateralToken: tokens.wstEth,
                oracle: wethWstethMarket.oracle,
                irm: protocol.irmRouter,
                lltv: 0.98 ether
            })
        );
        expect(v.name, "Lido Lend WETH (wstETH)");
        expect(v.symbol, "lendWETHwstETH");
        expect(v.decimals, 18);
        // Deposits move the totals.
        expect(v.totalSupply, moves());
        expect(v.totalAssets, moves());
        expect(v.managedSupplyShares, moves());

        skip(v.DEFAULT_MAX_SETTLEMENT_ITERATIONS.selector);
        skip(v.allowance.selector);
        skip(v.balanceOf.selector);
        skip(v.convertToAssets.selector);
        skip(v.convertToShares.selector);
        skip(v.maxDeposit.selector);
        skip(v.maxMint.selector);
        skip(v.maxRedeem.selector);
        skip(v.maxWithdraw.selector);
        skip(v.previewDeposit.selector);
        skip(v.previewMint.selector);
        skip(v.previewRedeem.selector);
        skip(v.previewWithdraw.selector);
    }

    function test_wethWsteth_irmConfig()
        public
        checks("wethWsteth.irmConfig", "AdaptiveCurveConfig", wethWstethMarket.irmConfig)
    {
        AdaptiveCurveConfig irm = AdaptiveCurveConfig(wethWstethMarket.irmConfig);

        expect(irm.CURVE_STEEPNESS, 4 ether);
        expect(irm.ADJUSTMENT_SPEED, 1585489599188);
        expect(irm.TARGET_UTILIZATION, 0.9 ether);
        expect(irm.INITIAL_RATE_AT_TARGET, 637898291);
        expect(irm.MIN_RATE_AT_TARGET, 31709791);
        expect(irm.MAX_RATE_AT_TARGET, 1417551758);
        expect(irm.MAX_BORROW_RATE, 1417551758);
        expect(
            irm.getCurveParams,
            AdaptiveCurveParams({
                curveSteepness: 4 ether,
                adjustmentSpeed: 1585489599188,
                targetUtilization: 0.9 ether,
                initialRateAtTarget: 637898291,
                minRateAtTarget: 31709791,
                maxRateAtTarget: 1417551758,
                maxBorrowRate: 1417551758
            })
        );
    }

    // ---
    // USDC/deJAAA
    // ---

    function test_usdcDejaaa_oracle()
        public
        checks("usdcDejaaa.oracle", "CentrifugeNavOracle", usdcDejaaaMarket.oracle)
    {
        _centrifugeNavOracle({
            market: usdcDejaaaMarket,
            vault: feeds.dejaaaVault,
            parameters: TrailingAnchorOracleBase.Parameters({
                maxPriceAboveAnchor: 0.0015e18,
                maxPriceBelowAnchor: 0.0025e18,
                maxAnchorContinuousRiseRate: 0.07e18,
                maxAnchorContinuousFallRate: 0.01e18,
                maxAnchorBelowBase: 0.03e18,
                maxAnchorAboveBase: 0.006e18,
                reanchorDelay: 12 hours,
                reanchorWindow: 1 days
            }),
            operators: list()
        });
    }

    /// @dev The registry USDC/deJAAA and USDC/deJTRSY share.
    function test_centrifuge_guardianSignals()
        public
        checks("centrifuge.guardianSignals", "GuardianSignals", usdcDejaaaMarket.guardianSignals)
    {
        _guardianSignals({
            registry: usdcDejaaaMarket.guardianSignals,
            guardians: list(committees.riskSteward),
            quorum: 1,
            suspectWindow: 1 days
        });
    }

    function test_usdcDejaaa_controller()
        public
        checks("usdcDejaaa.controller", "LidoLendMarketController", usdcDejaaaMarket.controller)
    {
        _controller({
            market: usdcDejaaaMarket,
            supplyCap: 10_000_000e6,
            activation: CollateralActivationConfig({
                minActivationDelay: 1 hours,
                maxActivationDelay: 4 hours,
                maxDelayInflow: 1_000_000 ether,
                minDepositAmount: 2_500 ether,
                activatingLockDuration: 0,
                minActivationAmount: 25_000 ether,
                maxGuardiansQuorumDelay: 48 hours,
                delayPerStrike: 12 hours,
                delayPerSuspect: 12 hours
            }),
            settlement: SettlementConfig({
                sliceFloorBps: 100, sliceFloorAssets: 20_000e6, fullCutBelowCollateral: 25_000 ether, ltvStepBps: 100
            })
        });
    }

    function test_usdcDejaaa_vault() public checks("usdcDejaaa.vault", "LidoLendERC4626", usdcDejaaaMarket.vault) {
        _vault({
            market: usdcDejaaaMarket, asset: tokens.usdc, name: "Lido Lend USDC (deJAAA)", symbol: "lendUSDCdeJAAA"
        });
    }

    function test_usdcDejaaa_irmConfig()
        public
        checks("usdcDejaaa.irmConfig", "AdaptiveCurveConfig", usdcDejaaaMarket.irmConfig)
    {
        _irmConfig(
            usdcDejaaaMarket.irmConfig,
            AdaptiveCurveParams({
                curveSteepness: 4e18,
                adjustmentSpeed: 50 ether / int256(365 days),
                targetUtilization: 0.95e18,
                initialRateAtTarget: 0.03906 ether / int256(365 days),
                minRateAtTarget: 0.001 ether / int256(365 days),
                maxRateAtTarget: 0.0868 ether / int256(365 days),
                maxBorrowRate: uint256(0.0868 ether) / 365 days
            })
        );
    }

    // ---
    // USDC/deJTRSY
    // ---

    function test_usdcDejtrsy_oracle()
        public
        checks("usdcDejtrsy.oracle", "CentrifugeNavOracle", usdcDejtrsyMarket.oracle)
    {
        _centrifugeNavOracle({
            market: usdcDejtrsyMarket,
            vault: feeds.dejtrsyVault,
            parameters: TrailingAnchorOracleBase.Parameters({
                maxPriceAboveAnchor: 0.0005e18,
                maxPriceBelowAnchor: 0.001e18,
                maxAnchorContinuousRiseRate: 0.055e18,
                maxAnchorContinuousFallRate: 0.005e18,
                maxAnchorBelowBase: 0.019e18,
                maxAnchorAboveBase: 0.0005e18,
                reanchorDelay: 12 hours,
                reanchorWindow: 1 days
            }),
            operators: list()
        });
    }

    function test_usdcDejtrsy_controller()
        public
        checks("usdcDejtrsy.controller", "LidoLendMarketController", usdcDejtrsyMarket.controller)
    {
        _controller({
            market: usdcDejtrsyMarket,
            supplyCap: 10_000_000e6,
            activation: CollateralActivationConfig({
                minActivationDelay: 1 hours,
                maxActivationDelay: 4 hours,
                maxDelayInflow: 1_000_000 ether,
                minDepositAmount: 2_500 ether,
                activatingLockDuration: 0,
                minActivationAmount: 25_000 ether,
                maxGuardiansQuorumDelay: 48 hours,
                delayPerStrike: 12 hours,
                delayPerSuspect: 12 hours
            }),
            settlement: SettlementConfig({
                sliceFloorBps: 100, sliceFloorAssets: 20_000e6, fullCutBelowCollateral: 25_000 ether, ltvStepBps: 100
            })
        });
    }

    function test_usdcDejtrsy_vault() public checks("usdcDejtrsy.vault", "LidoLendERC4626", usdcDejtrsyMarket.vault) {
        _vault({
            market: usdcDejtrsyMarket, asset: tokens.usdc, name: "Lido Lend USDC (deJTRSY)", symbol: "lendUSDCdeJTRSY"
        });
    }

    function test_usdcDejtrsy_irmConfig()
        public
        checks("usdcDejtrsy.irmConfig", "AdaptiveCurveConfig", usdcDejtrsyMarket.irmConfig)
    {
        _irmConfig(
            usdcDejtrsyMarket.irmConfig,
            AdaptiveCurveParams({
                curveSteepness: 4e18,
                adjustmentSpeed: 50 ether / int256(365 days),
                targetUtilization: 0.95e18,
                initialRateAtTarget: 0.02988 ether / int256(365 days),
                minRateAtTarget: 0.001 ether / int256(365 days),
                maxRateAtTarget: 0.0664 ether / int256(365 days),
                maxBorrowRate: uint256(0.0664 ether) / 365 days
            })
        );
    }

    // ---
    // COMMITTEE SAFES
    // ---

    function test_safes_riskSteward()
        public
        checks("safes.riskSteward", "MainnetState.t.sol:ISafe141Views", committees.riskSteward)
    {
        _safe({safe: committees.riskSteward, owners: lendSigners, threshold: 3});
    }

    function test_safes_trustedCaller()
        public
        checks("safes.trustedCaller", "MainnetState.t.sol:ISafe141Views", easyTrack.trustedCaller)
    {
        _safe({safe: easyTrack.trustedCaller, owners: lendSigners, threshold: 5});
    }

    function test_safes_pauser() public checks("safes.pauser", "MainnetState.t.sol:ISafe141Views", committees.pauser) {
        _safe({safe: committees.pauser, owners: emergencyBrakesSigners, threshold: 3});
    }

    // ---
    // SHARED CHECKS
    // ---

    /// @notice A Safe 1.4.1 proxy with the default fallback handler, no guard and no modules.
    function _safe(address safe, address[] memory owners, uint256 threshold) internal {
        ISafe141Views s = ISafe141Views(safe);

        safeProxy(implementations.safe);
        slot(SAFE_FALLBACK_HANDLER_SLOT, bytes32(uint256(uint160(implementations.safeFallbackHandler))));
        slot(SAFE_GUARD_SLOT, bytes32(0));

        expect(s.VERSION, "1.4.1");
        expect(s.getChainId, 1);
        expect(s.getOwners, owners);
        expect(s.getThreshold, threshold);
        expect(s.getModulesPaginated, SAFE_SENTINEL, 100, list(), SAFE_SENTINEL);

        skip(s.approvedHashes.selector);
        skip(s.checkNSignatures.selector);
        skip(s.checkSignatures.selector);
        skip(s.domainSeparator.selector);
        skip(s.encodeTransactionData.selector);
        skip(s.getStorageAt.selector);
        skip(s.getTransactionHash.selector);
        skip(s.isModuleEnabled.selector);
        skip(s.isOwner.selector);
        skip(s.nonce.selector);
        skip(s.signedMessages.selector);
    }

    /// @notice A market's controller: its own values, and the roles and skips every mainnet market shares.
    function _controller(
        Market memory market,
        uint256 supplyCap,
        CollateralActivationConfig memory activation,
        SettlementConfig memory settlement
    ) internal {
        LidoLendMarketController c = LidoLendMarketController(market.controller);

        ossifiableProxy({admin: protocol.agent, implementation: implementations.marketController});

        expect(c.LIDO_LEND, protocol.core);
        expect(c.collateralActivationConfig, activation);
        expect(c.guardianSignals, market.guardianSignals);
        expect(c.hasBadDebt, false);
        expect(c.isFrozen, false);
        expect(c.isPaused, false);
        expect(c.marketId, market.id);
        expect(c.settlementConfig, settlement);
        expect(c.supplyCap, supplyCap);

        roles(c.DEFAULT_ADMIN_ROLE, protocol.agent);
        roles(c.FREEZER_ROLE, protocol.dashboard);
        roles(c.MANAGER_ROLE, protocol.ownerFacade, protocol.dashboard);
        roles(c.PAUSER_ROLE, protocol.circuitBreaker, protocol.resealManager);
        roles(c.RESUMER_ROLE, protocol.resealManager);
        roles(c.UNFREEZER_ROLE, protocol.ownerFacade);

        skip(c.MAX_BORROW_SHARE_RATE.selector);
        skip(c.PAUSE_INFINITELY.selector);
        skip(c.currentActivationDelay.selector);
        skip(c.currentInflow.selector);
        skip(c.getResumeSinceTimestamp.selector);
        skip(c.hasInstantActivation.selector);
        skip(c.maxDeposit.selector);
        skip(c.maxWithdrawableAssets.selector);
        skip(c.nextSettlementBorrower.selector);
        skip(c.positionOf.selector);
        skip(c.settlementBorrowers.selector);
        skip(c.settlementBorrowersCount.selector);
        skip(c.settlementFor.selector);
        skip(c.settlementLtv.selector);
        skip(c.supportsInterface.selector);
    }

    /// @notice A market's vault: its asset, name and symbol, and the skips every mainnet vault shares.
    function _vault(Market memory market, address asset, string memory name, string memory symbol) internal {
        LidoLendERC4626 v = LidoLendERC4626(market.vault);

        ossifiableProxy({admin: protocol.agent, implementation: implementations.vault});

        expect(v.LIDO_LEND, protocol.core);
        expect(v.asset, asset);
        expect(v.controller, market.controller);
        expect(v.decimals, 18);
        expect(v.marketId, market.id);
        expect(v.name, name);
        expect(v.symbol, symbol);

        skip(v.DEFAULT_MAX_SETTLEMENT_ITERATIONS.selector);
        skip(v.allowance.selector);
        skip(v.balanceOf.selector);
        skip(v.convertToAssets.selector);
        skip(v.convertToShares.selector);
        skip(v.managedSupplyShares.selector);
        skip(v.marketParams.selector);
        skip(v.maxDeposit.selector);
        skip(v.maxMint.selector);
        skip(v.maxRedeem.selector);
        skip(v.maxWithdraw.selector);
        skip(v.previewDeposit.selector);
        skip(v.previewMint.selector);
        skip(v.previewRedeem.selector);
        skip(v.previewWithdraw.selector);
        skip(v.totalAssets.selector);
        skip(v.totalSupply.selector);
    }

    /// @notice A trailing anchor oracle over a Centrifuge vault: its vault, parameters and roles, with `operators`
    ///         holding `MANAGER_ROLE` and `PRICE_ACCEPTOR_ROLE`, and pricing not suspended. The anchor and the price
    ///         move with the vault's price, so they are checked against each other: the anchor between the floor and
    ///         the ceiling of `basePrice`, the price within the bounds around the anchor, and a pending anchor outside
    ///         them.
    function _centrifugeNavOracle(
        Market memory market,
        address vault,
        TrailingAnchorOracleBase.Parameters memory parameters,
        address[] memory operators
    ) internal {
        CentrifugeNavOracle o = CentrifugeNavOracle(market.oracle);

        ossifiableProxy({admin: protocol.agent, implementation: market.oracleImpl});

        expect(o.VAULT, vault);
        expect(o.MAX_PRICE_AGE, 7 days);
        expect(o.PRICE_SCALE, 1e6);
        expect(o.MAX_PRICING_SUSPENSION, 7 days);
        expect(o.MIN_REANCHOR_DELAY, 1 hours);
        expect(o.MIN_REANCHOR_WINDOW, 1 hours);
        expect(o.maxPriceAboveAnchor, parameters.maxPriceAboveAnchor);
        expect(o.maxPriceBelowAnchor, parameters.maxPriceBelowAnchor);
        expect(o.maxAnchorContinuousRiseRate, parameters.maxAnchorContinuousRiseRate);
        expect(o.maxAnchorContinuousFallRate, parameters.maxAnchorContinuousFallRate);
        expect(o.maxAnchorBelowBase, parameters.maxAnchorBelowBase);
        expect(o.maxAnchorAboveBase, parameters.maxAnchorAboveBase);
        expect(o.reanchorDelay, parameters.reanchorDelay);
        expect(o.reanchorWindow, parameters.reanchorWindow);
        expect(o.pricingResumesAt, 0);

        roles(o.DEFAULT_ADMIN_ROLE, protocol.agent);
        roles(o.MANAGER_ROLE, operators);
        roles(o.PRICE_ACCEPTOR_ROLE, operators);

        _accessControlEnumerable(o.supportsInterface);

        uint256 base = o.basePrice();
        uint256 anchor = o.anchorPrice();
        uint256 lowerBound = Math.mulDiv(anchor, 1e18 - parameters.maxPriceBelowAnchor, 1e18);
        uint256 upperBound = Math.mulDiv(anchor, 1e18 + parameters.maxPriceAboveAnchor, 1e18);
        expect(o.basePrice, Range(1, type(uint256).max, false));
        expect(
            o.anchorPrice,
            Range(
                base - Math.mulDiv(base, parameters.maxAnchorBelowBase, 1e18),
                base + Math.mulDiv(base, parameters.maxAnchorAboveBase, 1e18),
                false
            )
        );
        expect(o.anchorAt, Range(1, block.timestamp, false));
        expect(o.price, Range(lowerBound * o.PRICE_SCALE(), upperBound * o.PRICE_SCALE(), false));
        expect(o.pendingAnchorAt, Range(0, block.timestamp, false));
        if (o.pendingAnchorAt() == 0) {
            expect(o.pendingAnchorPrice, exactly(0));
        } else if (o.pendingAnchorPrice() > anchor) {
            expect(o.pendingAnchorPrice, Range(upperBound + 1, type(uint256).max, false));
        } else {
            expect(o.pendingAnchorPrice, Range(1, lowerBound - 1, false));
        }
    }

    /// @notice A guardian registry whose guardians set their delegates after the deploy: its committee, roles and
    ///         proxy, with the delegates skipped.
    function _guardianSignals(address registry, address[] memory guardians, uint256 quorum, uint256 suspectWindow)
        internal
    {
        GuardianSignals g = GuardianSignals(registry);

        ossifiableProxy({admin: protocol.agent, implementation: implementations.guardianSignals});

        expect(g.getGuardianCount, guardians.length);
        expect(g.getQuorum, quorum);
        expect(g.getSuspectWindow, suspectWindow);
        // A heartbeat stores the timestamp of a block no later than its own, and the frontier only takes heartbeat
        // values, so neither passes the current timestamp.
        for (uint256 i; i < guardians.length; ++i) {
            expect(g.isGuardian, guardians[i], true);
            expect(g.getHeartbeat, guardians[i], Range(0, block.timestamp, false));
        }
        expect(g.getQuorumFrontier, Range(0, block.timestamp, false));

        roles(g.DEFAULT_ADMIN_ROLE, protocol.agent);
        roles(g.MANAGER_ROLE, protocol.ownerFacade);
        roles(g.ACCESS_LIMITER_ROLE);
        roles(g.ACCESS_RESTORER_ROLE, protocol.ownerFacade);

        // Each guardian sets its delegate after the deploy.
        skip(g.getDelegate.selector);
        skip(g.getGuardians.selector);
        skip(g.MAX_GUARDIANS_COUNT.selector);
        skip(g.MAX_SUSPECT_WINDOW.selector);
        skip(g.getFlaggedBy.selector);
        skip(g.getHeartbeats.selector);
        skip(g.getOpinion.selector);
        skip(g.getSuspectedBy.selector);
        skip(g.isBanned.selector);
        skip(g.supportsInterface.selector);
    }

    /// @notice An IRM config with `curve`.
    function _irmConfig(address config, AdaptiveCurveParams memory curve) internal {
        AdaptiveCurveConfig irm = AdaptiveCurveConfig(config);

        expect(irm.CURVE_STEEPNESS, curve.curveSteepness);
        expect(irm.ADJUSTMENT_SPEED, curve.adjustmentSpeed);
        expect(irm.TARGET_UTILIZATION, curve.targetUtilization);
        expect(irm.INITIAL_RATE_AT_TARGET, curve.initialRateAtTarget);
        expect(irm.MIN_RATE_AT_TARGET, curve.minRateAtTarget);
        expect(irm.MAX_RATE_AT_TARGET, curve.maxRateAtTarget);
        expect(irm.MAX_BORROW_RATE, curve.maxBorrowRate);
        expect(irm.getCurveParams, curve);
    }

    /// @notice The market of `script`: its record, else deployed in the test. Its contracts are named under `label`,
    ///         and `_activateMarkets` activates it.
    function _testMarket(DeployMarketBase script, string memory label) internal returns (Market memory) {
        MarketDeploymentResult memory d = _getOrDeployMarket(script);
        address oracle = d.params.oracle;
        return Market({
            id: d.id,
            oracle: named(oracle, string.concat(label, ".oracle")),
            oracleImpl: named(
                IOssifiableProxyViews(oracle).proxy__getImplementation(), string.concat(label, ".oracle.impl")
            ),
            guardianSignals: d.guardianSignals,
            controller: named(d.controller, string.concat(label, ".controller")),
            vault: named(d.vault, string.concat(label, ".vault")),
            irmConfig: named(d.irmConfig, string.concat(label, ".irmConfig"))
        });
    }

    function _nameAll(address[] storage accounts, string memory group) internal {
        for (uint256 i; i < accounts.length; ++i) {
            named(accounts[i], string.concat(group, vm.toString(i)));
        }
    }
}
