// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {Test} from "forge-std/Test.sol";

import {ILidoLend} from "@lido-lend/src/interfaces/ILidoLend.sol";

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {DeployMarketBase} from "../../../script/deploy/DeployMarketBase.s.sol";
import {ActivationParams, MarketDeploymentResult} from "../../../script/lib/MarketDeployer.sol";
import {ProtocolAddresses} from "../../../script/lib/ProtocolDeployer.sol";
import {RecordedProtocol} from "../../../script/lib/RecordedProtocol.sol";
import {ActivateMarketMotions} from "../../../script/motions/ActivateMarketMotions.sol";
import {
    EasyTrackMotions,
    IEasyTrack,
    IEVMScriptExecutor,
    IEVMScriptFactory,
    Motion
} from "../../../script/motions/EasyTrackMotions.sol";
import {MotionBase} from "../../../script/motions/MotionBase.s.sol";
import {PendingMotions} from "../../../script/motions/PendingMotions.s.sol";

/// @dev The Easy Track activation factory, which names the Preseeder whose balance seeds a market its motion creates.
interface IActivateMarketFactory is IEVMScriptFactory {
    function lidoLendPreseeder() external view returns (address);
}

/// @dev The Preseeder: the core and vault assets of the loan token that a market's preseed takes from its balance.
interface ILidoLendPreseeder {
    function previewPreseed(address vault) external view returns (uint256 coreAssets, uint256 vaultAssets);
}

/// @notice Activation motions on a fork, for the fork suites and the state tests: the Preseeder funded for the motions
///         a test creates, the motions of the markets a test deploys, and the network's pending motion scripts enacted
///         in process.
abstract contract ActivationMotions is Test {
    /// @dev The address that every script of {_getOrDeployMarket} runs from.
    address private constant MARKET_SENDER = address(uint160(uint256(keccak256("ActivationMotions.marketSender"))));

    /// @dev The activations of the markets that {_getOrDeployMarket} returned and the core lacks.
    ActivationParams[] private _toActivate;

    /// @notice Deals the Preseeder, per loan token, what its balance lacks for the preseeds of `activations`, the
    ///         activation motions that the test creates. Governance funds the preseeds of the motions in flight.
    function _dealPreseeds(ActivationParams[] memory activations) internal {
        if (activations.length == 0) return;
        ILidoLendPreseeder preseeder =
            ILidoLendPreseeder(IActivateMarketFactory(RecordedProtocol.activateMarketFactory()).lidoLendPreseeder());
        for (uint256 i; i < activations.length; ++i) {
            address token = activations[i].marketParams.loanToken;
            uint256 preseeds;
            for (uint256 k; k < activations.length; ++k) {
                if (activations[k].marketParams.loanToken != token) continue;
                (uint256 coreAssets, uint256 vaultAssets) = preseeder.previewPreseed(activations[k].preseedVault);
                preseeds += coreAssets + vaultAssets;
            }
            if (IERC20(token).balanceOf(address(preseeder)) < preseeds) deal(token, address(preseeder), preseeds);
        }
    }

    /// @notice Enacts in process, in one objection window, the Easy Track motions that activate `activations`: the
    ///         ones in flight, else new ones from the trusted caller, with the Preseeder dealt what their preseeds
    /// lack. Returns the motions' ids.
    function _activateByMotions(IEasyTrack easyTrack, ActivationParams[] memory activations)
        internal
        returns (uint256[] memory)
    {
        Motion[] memory motions = new Motion[](activations.length);
        for (uint256 i; i < activations.length; ++i) {
            motions[i] = ActivateMarketMotions.motion(activations[i]);
        }
        uint256[] memory found = EasyTrackMotions.inFlight(easyTrack, motions);
        uint256 n;
        for (uint256 i; i < found.length; ++i) {
            if (found[i] == 0) ++n;
        }
        ActivationParams[] memory created = new ActivationParams[](n);
        n = 0;
        for (uint256 i; i < found.length; ++i) {
            if (found[i] == 0) created[n++] = activations[i];
        }
        _dealPreseeds(created);
        return EasyTrackMotions.enactInProcess(easyTrack, motions, found);
    }

    /// @notice The market of `script` on the recorded protocol: its record, else deployed in the test by `getOrDeploy`.
    ///         Every script runs from one address, as one deployer sends a launch's markets, so a later market of an
    ///         earlier one's guardian group and committee takes its registry. A market the core lacks waits for
    ///         {_activateMarkets}.
    function _getOrDeployMarket(DeployMarketBase script) internal returns (MarketDeploymentResult memory d) {
        ProtocolAddresses memory p = RecordedProtocol.current();
        // The scripts keep no state across calls but `protocol` and `deployer`, which each deploy sets.
        vm.etch(MARKET_SENDER, address(script).code);
        d = DeployMarketBase(MARKET_SENDER).getOrDeploy(p);
        if (ILidoLend(p.core).market(d.id).lastUpdate == 0) _toActivate.push(script.activationParams(d));
    }

    /// @notice Activates the markets that {_getOrDeployMarket} left, by their motions in one objection window, as the
    ///         launch's pending motion script does (see {_activateByMotions}).
    function _activateMarkets() internal {
        if (_toActivate.length == 0) return;
        _activateByMotions(IEasyTrack(IEVMScriptExecutor(RecordedProtocol.current().executor).easyTrack()), _toActivate);
        delete _toActivate;
    }

    /// @notice Enacts in process the pending motion scripts of `network`, the fork's, as one set (see
    ///         {PendingMotions}), with the Preseeder dealt what the preseeds of the set's new activations lack.
    function _enactPendingMotions(string memory network) internal {
        PendingMotions pending = new PendingMotions();
        assertEq(pending.network(), network, "the fork's network");
        MotionBase[] memory scripts = pending.scripts();
        _dealPreseeds(pending.newActivations(scripts));
        pending.enactInProcess(scripts);
    }
}
