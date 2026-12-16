// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {AdaptiveCurveParams} from "@lido-lend-irm/src/adaptive-curve-irm/interfaces/IAdaptiveCurveTypes.sol";
import {CollateralActivationConfig} from "../../../../src/types/CollateralActivationTypes.sol";
import {SettlementConfig} from "../../../../src/types/SettlementTypes.sol";
import {CentrifugeNavOracle} from "../../../../src/oracle/CentrifugeNavOracle.sol";
import {TrailingAnchorOracleBase} from "../../../../src/oracle/TrailingAnchorOracleBase.sol";
import {ActivationMotionConfig, MarketDeployConfig, MarketDeploymentRecord} from "../../DeployMarketBase.s.sol";
import {DeployTrailingAnchorMarketBase} from "../../DeployTrailingAnchorMarketBase.s.sol";

/// @notice USDC/deJAAA with the JAAA pair's launch parameters.
contract DeployUsdcDejaaaMainnet is DeployTrailingAnchorMarketBase {
    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant DEJAAA = 0xAAA0008C8CF3A7Dca931adaF04336A5D808C82Cc;
    /// @dev deJAAA's Centrifuge vault, whose asset is USDC.
    address internal constant VAULT = 0x4865BC9701fBD1207A7B50e2aF442C7DAf154c9c;

    function getDeployConfig() public pure override returns (MarketDeployConfig memory c) {
        int256 dejaaaAPY90d = 0.0434 ether; // https://app.centrifuge.io/pool/281474976710659 2026-12-04

        c.guardianGroup = keccak256("centrifuge"); // one guardian registry for the markets on Centrifuge tokens

        c.market.loanToken = USDC;
        c.market.collateralToken = DEJAAA;
        c.market.guardianSignals = 0x2B3288bf649437302E1235890FF7c731991C65c1; // shared by USDC/deJAAA and USDC/deJTRSY
        c.market.lltv = 0.94e18;
        c.market.supplyCap = 10_000_000e6;
        c.market.activationConfig = CollateralActivationConfig({
            minActivationDelay: 1 hours,
            maxActivationDelay: 4 hours,
            maxDelayInflow: 1_000_000 ether,
            minDepositAmount: 2_500 ether,
            activatingLockDuration: 0,
            minActivationAmount: 25_000 ether,
            maxGuardiansQuorumDelay: 48 hours,
            delayPerStrike: 12 hours,
            delayPerSuspect: 12 hours
        });
        c.market.settlementConfig = SettlementConfig({
            sliceFloorBps: 100, sliceFloorAssets: 20_000e6, fullCutBelowCollateral: 25_000 ether, ltvStepBps: 100
        });

        c.wrapper.name = "Lido Lend USDC (deJAAA)";
        c.wrapper.symbol = "lendUSDCdeJAAA";

        c.committee.guardians = new address[](1);
        c.committee.guardians[0] = 0x1011E8a0668da8bbED925cB5A6DA5aa128C2BB5E; // Risk Steward
        c.committee.quorum = 1;
        c.committee.suspectWindow = 1 days;

        c.curve = AdaptiveCurveParams({
            curveSteepness: 4e18,
            adjustmentSpeed: 50 ether / int256(365 days),
            targetUtilization: 0.95e18,
            initialRateAtTarget: dejaaaAPY90d * 9 / 10 / int256(365 days),
            minRateAtTarget: 0.001 ether / int256(365 days),
            maxRateAtTarget: 2 * dejaaaAPY90d / int256(365 days),
            maxBorrowRate: 2 * uint256(dejaaaAPY90d) / 365 days
        });
    }

    function getActivationMotionConfig() public pure override returns (ActivationMotionConfig memory a) {
        a.pauser = 0x604B13eD638663AA0C1eEF0c3482e51f228BA2E1;
        a.steward = 0x1011E8a0668da8bbED925cB5A6DA5aa128C2BB5E; // Risk Steward
        a.enableSettlement = true;
        a.fee = 0.05e18;
    }

    function getOrDeployPriceOracle() internal override returns (address oracle) {
        // The seed range is about 1% around 1.0586, the vault's price at block 26595455 (2026-12-09).
        oracle = _deployTrailingAnchorOracle({
            implementation: address(
                new CentrifugeNavOracle({vault: VAULT, maxPriceAge: 7 days, loanToken: USDC, collateralToken: DEJAAA})
            ),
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
            seedMinPrice: 1.048e18,
            seedMaxPrice: 1.069e18
        });
    }

    function getDeployment() internal pure override returns (MarketDeploymentRecord memory d) {
        d.deployedBlock = 26642904;
        d.oracle = 0xdB1D4eFB37462BA50610708c13F0d0c8b27BE228;
        d.guardianSignals = 0x2B3288bf649437302E1235890FF7c731991C65c1;
        d.controller = 0x6577Afc377b17605CD4574CFe92078F5b498ae97;
        d.vault = 0x2c0D8c1F458a70B082B80d9492E0b0Dec8C0EEC5;
        d.irmConfig = 0x3E08c820a1D4BF8d12FCA115b53e3f778e3e9524;
    }
}
