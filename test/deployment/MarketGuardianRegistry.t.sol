// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {LidoLendMarketFactory} from "../../src/periphery/LidoLendMarketFactory.sol";
import {DeployMarketBase, MarketDeployConfig, MarketDeploymentResult} from "../../script/deploy/DeployMarketBase.s.sol";
import {MarketDeployer} from "../../script/lib/MarketDeployer.sol";
import {DeployUsdcDejaaaMainnet} from "../../script/deploy/mainnet/markets/DeployUsdcDejaaaMainnet.s.sol";
import {DeployUsdcDejtrsyMainnet} from "../../script/deploy/mainnet/markets/DeployUsdcDejtrsyMainnet.s.sol";
import {DeployWethWstethMainnet} from "../../script/deploy/mainnet/markets/DeployWethWstethMainnet.s.sol";

import {ForkStack} from "../fork/helpers/ForkStack.sol";

/// @notice The guardian registry of a mainnet market script, on a mainnet fork over the deployed protocol. The factory
///         creates a registry at a `CREATE2` address under its caller's salt, over the committee's guardians and
///         quorum; a zero `guardianSignals` takes the registry that the deployer's earlier market of the same group
///         and committee created there, else deploys one.
contract MarketGuardianRegistryTest is ForkStack {
    /// @dev The sender of the WETH/wstETH broadcast and the registry it created.
    address internal constant WETH_WSTETH_DEPLOYER = 0x44810Fd195015649d7F884a63926a55F0a538511;
    address internal constant WETH_WSTETH_REGISTRY = 0xc8a8CBBF4c55980F85332fD8470DF0fC52d690aC;

    /// @dev A market script with no registry address.
    DeployMarketBase internal dejtrsy;

    function setUp() public {
        _forkNetwork("mainnet");
        protocol = network.core.getOrDeploy();
        dejtrsy = new DeployUsdcDejtrsyMainnet();
    }

    /// @dev The address computed from the WETH/wstETH broadcast's sender, group and committee is its recorded
    ///      registry: the build's proxy creation code is the one the deployed factory used.
    function test_guardianSignalsAddress_isTheRecordedWethWstethRegistry() external {
        assertEq(
            _registryOf(new DeployWethWstethMainnet().getDeployConfig(), WETH_WSTETH_DEPLOYER), WETH_WSTETH_REGISTRY
        );
    }

    /// @dev A second market of the group and committee from the same deployer takes the first market's registry,
    ///      where a new deploy would collide with it.
    function test_secondMarketOfTheGroup_reusesTheDeployersRegistry() external {
        MarketDeploymentResult memory first = dejtrsy.deploy(protocol, dejtrsy.getDeployConfig());
        assertEq(first.guardianSignals, _registryOf(dejtrsy.getDeployConfig(), address(dejtrsy)), "first: new registry");
        MarketDeploymentResult memory second = dejtrsy.deploy(protocol, _secondMarket());
        assertEq(second.guardianSignals, first.guardianSignals, "second: the first's registry");
        assertNotEq(second.controller, first.controller, "own controller");
    }

    /// @dev USDC/deJAAA and USDC/deJTRSY have one group and committee, so the markets of one deployer share a
    ///      registry.
    function test_dejaaaAndDejtrsy_shareTheDeployersRegistry() external {
        address deployer = makeAddr("deployer");
        assertEq(
            _registryOf(new DeployUsdcDejtrsyMainnet().getDeployConfig(), deployer),
            _registryOf(new DeployUsdcDejaaaMainnet().getDeployConfig(), deployer)
        );
    }

    /// @dev Another guardian list or quorum is another registry: the committee is part of its address.
    function test_secondMarket_otherCommittee_deploysItsOwnRegistry() external {
        MarketDeploymentResult memory first = dejtrsy.deploy(protocol, dejtrsy.getDeployConfig());

        MarketDeployConfig memory parameters = _secondMarket();
        address[] memory guardians = new address[](2);
        guardians[0] = parameters.committee.guardians[0];
        guardians[1] = makeAddr("guardian");
        parameters.committee.guardians = guardians;
        MarketDeploymentResult memory second = dejtrsy.deploy(protocol, parameters);
        assertNotEq(second.guardianSignals, first.guardianSignals, "other guardians");
        assertEq(second.guardianSignals, _registryOf(parameters, address(dejtrsy)), "other guardians: its address");

        parameters.committee.quorum = 2;
        parameters.wrapper.symbol = "lendUSDCdeJTRSY3";
        MarketDeploymentResult memory third = dejtrsy.deploy(protocol, parameters);
        assertNotEq(third.guardianSignals, second.guardianSignals, "other quorum");
        assertEq(third.guardianSignals, _registryOf(parameters, address(dejtrsy)), "other quorum: its address");
    }

    /// @dev The same guardians and quorum with another suspect window reach the deployer's registry, which the
    ///      factory refuses for its suspect window.
    function testRevert_secondMarket_otherSuspectWindow() external {
        dejtrsy.deploy(protocol, dejtrsy.getDeployConfig());
        MarketDeployConfig memory parameters = _secondMarket();
        parameters.committee.suspectWindow = 2 days;
        vm.expectRevert(
            abi.encodeWithSelector(LidoLendMarketFactory.GuardianSuspectWindowMismatch.selector, 2 days, 1 days)
        );
        dejtrsy.deploy(protocol, parameters);
    }

    // ---
    // HELPERS
    // ---

    /// @dev The registry that `parameters`' group and committee give a market `deployer` deploys.
    function _registryOf(MarketDeployConfig memory parameters, address deployer) internal view returns (address) {
        return MarketDeployer.guardianSignalsAddress(
            LidoLendMarketFactory(protocol.factory), parameters.committee, parameters.guardianGroup, deployer
        );
    }

    /// @dev A USDC/deJTRSY market at another LLTV with the script's group and committee.
    function _secondMarket() internal view returns (MarketDeployConfig memory p) {
        p = dejtrsy.getDeployConfig();
        p.market.lltv = 0.915e18;
        p.wrapper.symbol = "lendUSDCdeJTRSY2";
    }
}
