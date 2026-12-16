// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity 0.8.36;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ILidoLendERC4626} from "../../src/interfaces/ILidoLendERC4626.sol";
import {CentrifugeNavOracle, ICentrifugeVault} from "../../src/oracle/CentrifugeNavOracle.sol";
import {TrailingAnchorOracleBase} from "../../src/oracle/TrailingAnchorOracleBase.sol";
import {IOndoPriceGetter, UsdyNavOracle} from "../../src/oracle/UsdyNavOracle.sol";
import {OssifiableProxy} from "../../src/proxy/OssifiableProxy.sol";
import {DeployMarketBase, MarketDeployConfig, MarketDeploymentResult} from "../../script/deploy/DeployMarketBase.s.sol";
import {MarketDeployer} from "../../script/lib/MarketDeployer.sol";
import {DeployUsdcDejaaaMainnet} from "../../script/deploy/mainnet/markets/DeployUsdcDejaaaMainnet.s.sol";
import {DeployUsdcDejtrsyMainnet} from "../../script/deploy/mainnet/markets/DeployUsdcDejtrsyMainnet.s.sol";
import {DeployUsdcJaaaMainnet} from "../../script/deploy/mainnet/markets/DeployUsdcJaaaMainnet.s.sol";
import {DeployUsdcJtrsyMainnet} from "../../script/deploy/mainnet/markets/DeployUsdcJtrsyMainnet.s.sol";
import {DeployUsdcUsdyMainnet} from "../../script/deploy/mainnet/markets/DeployUsdcUsdyMainnet.s.sol";

import {ForkStack} from "../fork/helpers/ForkStack.sol";
import {IOssifiableProxy} from "../setup/IOssifiableProxy.sol";
import {MockERC20} from "../setup/Mocks.sol";
import {MockOndoPriceGetter} from "../setup/NavSourceMocks.sol";
import {TrailingAnchorOracleModel} from "../setup/TrailingAnchorOracleModel.sol";

/// @notice The mainnet market scripts over a trailing anchor oracle, on a mainnet fork over the deployed protocol and
///         the live tokens and sources. Each script deploys its market over a new oracle that the Agent holds alone,
///         seeded at the source's price; a market over a reused oracle requires the script's tokens, parameters and
///         roles.
contract TrailingAnchorMarketScriptsTest is ForkStack {
    uint256 internal constant WAD = 1e18;

    address internal constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address internal constant USDY = 0x96F6eF951840721AdBF46Ac996b59E0235CB985C;
    address internal constant DEJTRSY = 0xA6233014B9b7aaa74f38fa1977ffC7A89642dC72;
    address internal constant JTRSY = 0x8c213ee79581Ff4984583C6a801e5263418C4b86;
    address internal constant JAAA = 0x5a0F93D040De44e78F251b03c43be9CF317Dcf64;
    address internal constant DEJAAA = 0xAAA0008C8CF3A7Dca931adaF04336A5D808C82Cc;
    address internal constant ONDO_USDY_ORACLE = 0x87b126e5518b6a1Bb8465779b4607C45C643DF90;
    address internal constant JTRSY_VAULT = 0xFE6920eB6C421f1179cA8c8d4170530CDBdfd77A;
    address internal constant JAAA_VAULT = 0x4880799eE5200fC58DA299e965df644fBf46780B;
    address internal constant DEJTRSY_VAULT = 0x18Ab9fC0B2e4Fef9e0e03c8EC63BA287a3238257;
    address internal constant DEJAAA_VAULT = 0x4865BC9701fBD1207A7B50e2aF442C7DAf154c9c;

    /// @dev The USDC/USDY script's seed range.
    uint256 internal constant USDY_SEED_MIN = 1.142e18;
    uint256 internal constant USDY_SEED_MAX = 1.166e18;

    address internal other = makeAddr("other");
    DeployMarketBase internal usdy;

    function setUp() public {
        _forkNetwork("mainnet");
        protocol = network.core.getOrDeploy();
        usdy = new DeployUsdcUsdyMainnet();
    }

    /// @dev USDC/USDY: the oracle is the USDY adapter on Ondo's getter behind an Agent-administered proxy, seeded at
    ///      the source's price with the working parameters, with the Agent its only admin and no manager or price
    ///      acceptor. The market's components read that oracle.
    function test_usdcUsdy_deploysTheUsdyNavOracleForTheAgent() external {
        uint256 source = IOndoPriceGetter(ONDO_USDY_ORACLE).getPrice();
        MarketDeploymentResult memory d = _deploy(usdy);
        TrailingAnchorOracleBase nav = TrailingAnchorOracleBase(d.params.oracle);

        assertEq(IOssifiableProxy(address(nav)).proxy__getAdmin(), protocol.agent, "proxy admin");
        assertEq(address(nav).codehash, keccak256(type(OssifiableProxy).runtimeCode), "proxy code");
        assertEq(
            IOssifiableProxy(address(nav)).proxy__getImplementation().codehash,
            address(new UsdyNavOracle(ONDO_USDY_ORACLE, USDC, USDY)).codehash,
            "implementation"
        );
        _assertHandedToTheAgent(nav, address(usdy));
        assertEq(nav.anchorPrice(), source, "anchor");
        assertEq(nav.basePrice(), source, "base price");
        assertEq(nav.pendingAnchorAt(), 0, "no pending anchor");
        _assertParameters(nav, TrailingAnchorOracleModel.defaultParameters());
        assertEq(nav.price(), source * 1e6, "price at the 6/18-decimal scale");

        assertEq(d.params.loanToken, USDC, "market loan token");
        assertEq(d.params.collateralToken, USDY, "market collateral token");
        assertEq(d.params.irm, protocol.irmRouter, "market IRM");
        assertEq(d.params.lltv, 0.98e18, "market LLTV");
        assertEq(address(ILidoLendERC4626(d.vault).controller()), d.controller, "vault controller");
    }

    /// @dev USDC/deJTRSY: the Centrifuge adapter on deJTRSY's USDC vault, with the JTRSY pair's oracle parameters.
    function test_usdcDejtrsy_deploysTheCentrifugeNavOracle() external {
        _assertCentrifuge(new DeployUsdcDejtrsyMainnet(), DEJTRSY, DEJTRSY_VAULT, 1e6, _jtrsyPairParameters());
    }

    /// @dev USDC/JTRSY: the Centrifuge adapter on JTRSY's USDC vault, at the 6/6-decimal scale.
    function test_usdcJtrsy_deploysTheCentrifugeNavOracle() external {
        _assertCentrifuge(
            new DeployUsdcJtrsyMainnet(), JTRSY, JTRSY_VAULT, 1e18, TrailingAnchorOracleModel.defaultParameters()
        );
    }

    /// @dev USDC/JAAA: the Centrifuge adapter on JAAA's USDC vault, at the 6/6-decimal scale.
    function test_usdcJaaa_deploysTheCentrifugeNavOracle() external {
        _assertCentrifuge(
            new DeployUsdcJaaaMainnet(), JAAA, JAAA_VAULT, 1e18, TrailingAnchorOracleModel.defaultParameters()
        );
    }

    /// @dev USDC/deJAAA: the Centrifuge adapter on deJAAA's USDC vault, with the JAAA pair's oracle parameters.
    function test_usdcDejaaa_deploysTheCentrifugeNavOracle() external {
        _assertCentrifuge(new DeployUsdcDejaaaMainnet(), DEJAAA, DEJAAA_VAULT, 1e6, _jaaaPairParameters());
    }

    /// @dev A source one wei outside the script's seed range, on either side, deploys nothing: an oracle seeded from
    ///      an unreviewed price would set its floor and ceiling around it.
    function testRevert_sourceOutsideTheSeedRange() external {
        MarketDeployConfig memory parameters = usdy.getDeployConfig();
        _setUsdyPrice(USDY_SEED_MIN - 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                TrailingAnchorOracleBase.UnexpectedPrice.selector, USDY_SEED_MIN - 1, USDY_SEED_MIN, USDY_SEED_MAX
            )
        );
        usdy.deploy(protocol, parameters);
        _setUsdyPrice(USDY_SEED_MAX + 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                TrailingAnchorOracleBase.UnexpectedPrice.selector, USDY_SEED_MAX + 1, USDY_SEED_MIN, USDY_SEED_MAX
            )
        );
        usdy.deploy(protocol, parameters);
    }

    /// @dev A market whose tokens are not the script's is refused before an oracle is deployed, and so is one over a
    ///      reused oracle: the codehash does not bind the tokens.
    function testRevert_marketTokensOtherThanTheScripts() external {
        address token = address(new MockERC20("Tether USD", "USDT", 6));
        MarketDeployConfig memory parameters = usdy.getDeployConfig();
        parameters.market.loanToken = token;
        vm.expectRevert(
            abi.encodeWithSelector(MarketDeployer.IncompatibleDependency.selector, bytes32("loanToken"), USDC, token)
        );
        usdy.deploy(protocol, parameters);

        parameters = usdy.getDeployConfig();
        parameters.market.collateralToken = token;
        vm.expectRevert(
            abi.encodeWithSelector(
                MarketDeployer.IncompatibleDependency.selector, bytes32("collateralToken"), USDY, token
            )
        );
        usdy.deploy(protocol, parameters);

        parameters = _secondMarket(_deploy(usdy));
        parameters.market.loanToken = token;
        vm.expectRevert(
            abi.encodeWithSelector(MarketDeployer.IncompatibleDependency.selector, bytes32("loanToken"), USDC, token)
        );
        usdy.deploy(protocol, parameters);
    }

    /// @dev A second market reuses the first market's oracle when it still has the script's parameters and roles.
    function test_secondMarket_reusesAMatchingOracle() external {
        MarketDeploymentResult memory first = _deploy(usdy);
        MarketDeploymentResult memory second = usdy.deploy(protocol, _secondMarket(first));
        assertEq(second.params.oracle, first.params.oracle, "same oracle");
        assertNotEq(second.controller, first.controller, "own controller");
    }

    /// @dev A reused oracle whose proxy admin is not the Agent is refused.
    function testRevert_reusedOracle_otherProxyAdmin() external {
        MarketDeploymentResult memory first = _deploy(usdy);
        vm.prank(protocol.agent);
        IOssifiableProxy(first.params.oracle).proxy__changeAdmin(other);
        MarketDeployConfig memory parameters = _secondMarket(first);
        vm.expectRevert(
            abi.encodeWithSelector(
                MarketDeployer.IncompatibleDependency.selector, bytes32("priceFeed.admin"), protocol.agent, other
            )
        );
        usdy.deploy(protocol, parameters);
    }

    /// @dev An oracle over another source has another implementation, refused by its codehash.
    function testRevert_reusedOracle_otherSource() external {
        MockOndoPriceGetter otherGetter = new MockOndoPriceGetter();
        otherGetter.setCurrentPrice(IOndoPriceGetter(ONDO_USDY_ORACLE).getPrice());
        address implementation = address(new UsdyNavOracle(address(otherGetter), USDC, USDY));
        address oracle = address(
            new OssifiableProxy(
                implementation,
                protocol.agent,
                TrailingAnchorOracleModel.initializeCall(
                    protocol.agent, TrailingAnchorOracleModel.defaultParameters(), USDY_SEED_MIN, USDY_SEED_MAX
                )
            )
        );
        MarketDeployConfig memory parameters = usdy.getDeployConfig();
        parameters.market.oracle = oracle;
        vm.expectRevert(abi.encodeWithSelector(MarketDeployer.PriceFeedCodeMismatch.selector, implementation));
        usdy.deploy(protocol, parameters);
    }

    /// @dev A source one wei above the reused oracle's upper bound fails the run with the oracle's own revert.
    function testRevert_reusedOracle_outsideItsBounds() external {
        uint256 anchor = IOndoPriceGetter(ONDO_USDY_ORACLE).getPrice();
        MarketDeploymentResult memory first = _deploy(usdy);
        uint256 lowerBound = Math.mulDiv(anchor, WAD - TrailingAnchorOracleModel.MAX_PRICE_BELOW_ANCHOR, WAD);
        uint256 upperBound = Math.mulDiv(anchor, WAD + TrailingAnchorOracleModel.MAX_PRICE_ABOVE_ANCHOR, WAD);
        _setUsdyPrice(upperBound + 1);
        MarketDeployConfig memory parameters = _secondMarket(first);
        vm.expectRevert(
            abi.encodeWithSelector(
                TrailingAnchorOracleBase.PriceOutOfBounds.selector, upperBound + 1, lowerBound, upperBound
            )
        );
        usdy.deploy(protocol, parameters);
    }

    /// @dev A reused oracle whose pricing is suspended is refused.
    function testRevert_reusedOracle_suspended() external {
        MarketDeploymentResult memory first = _deploy(usdy);
        uint40 resumesAt = uint40(block.timestamp + 3 days);
        TrailingAnchorOracleBase oracle = TrailingAnchorOracleBase(first.params.oracle);
        vm.startPrank(protocol.agent);
        oracle.grantRole(oracle.MANAGER_ROLE(), protocol.agent);
        oracle.setPricingResumesAt(resumesAt);
        vm.stopPrank();
        MarketDeployConfig memory parameters = _secondMarket(first);
        vm.expectRevert(abi.encodeWithSelector(TrailingAnchorOracleBase.PricingSuspended.selector, resumesAt));
        usdy.deploy(protocol, parameters);
    }

    // ---
    // HELPERS
    // ---

    /// @dev The market of `script` with the script's own config.
    function _deploy(DeployMarketBase script) internal returns (MarketDeploymentResult memory) {
        return script.deploy(protocol, script.getDeployConfig());
    }

    /// @dev A USDC/USDY market at another LLTV over the first market's oracle and guardian registry.
    function _secondMarket(MarketDeploymentResult memory first) internal view returns (MarketDeployConfig memory p) {
        p = usdy.getDeployConfig();
        p.market.lltv = 0.96e18;
        p.market.oracle = first.params.oracle;
        p.market.guardianSignals = first.guardianSignals;
        p.wrapper.symbol = "lendUSDCUSDY2";
    }

    /// @dev Ondo's getter returns `price` from now on.
    function _setUsdyPrice(uint256 price) internal {
        vm.mockCall(ONDO_USDY_ORACLE, abi.encodeCall(IOndoPriceGetter.getPrice, ()), abi.encode(price));
    }

    /// @dev The anchor is the vault's value of `10^36 / PRICE_SCALE` share units, the 18-decimal share price.
    function _assertCentrifuge(
        DeployMarketBase script,
        address share,
        address vault,
        uint256 priceScale,
        TrailingAnchorOracleBase.Parameters memory parameters
    ) internal {
        uint256 source = ICentrifugeVault(vault).convertToAssets(1e36 / priceScale);
        MarketDeploymentResult memory d = _deploy(script);
        CentrifugeNavOracle nav = CentrifugeNavOracle(d.params.oracle);
        assertEq(address(nav.VAULT()), vault, "VAULT");
        assertEq(nav.MAX_PRICE_AGE(), 7 days, "MAX_PRICE_AGE");
        assertEq(nav.PRICE_SCALE(), priceScale, "PRICE_SCALE");
        assertEq(nav.anchorPrice(), source, "anchor");
        _assertHandedToTheAgent(TrailingAnchorOracleBase(address(nav)), address(script));
        _assertParameters(TrailingAnchorOracleBase(address(nav)), parameters);
        assertEq(d.params.collateralToken, share, "market collateral token");
    }

    /// @dev The Agent alone holds `DEFAULT_ADMIN_ROLE`, and no one holds another role until the Agent grants it.
    function _assertHandedToTheAgent(TrailingAnchorOracleBase nav, address deployer) internal view {
        bytes32 admin = nav.DEFAULT_ADMIN_ROLE();
        assertEq(nav.getRoleMemberCount(admin), 1, "one admin");
        assertEq(nav.getRoleMember(admin, 0), protocol.agent, "the Agent is the admin");
        assertFalse(nav.hasRole(admin, deployer), "the deployer is no admin");
        assertEq(nav.getRoleMemberCount(nav.MANAGER_ROLE()), 0, "no manager");
        assertEq(nav.getRoleMemberCount(nav.PRICE_ACCEPTOR_ROLE()), 0, "no price acceptor");
    }

    /// @dev The launch parameters of the JAAA pair's oracle.
    function _jaaaPairParameters() internal pure returns (TrailingAnchorOracleBase.Parameters memory) {
        return TrailingAnchorOracleBase.Parameters({
            maxPriceAboveAnchor: 0.0015e18,
            maxPriceBelowAnchor: 0.0025e18,
            maxAnchorContinuousRiseRate: 0.07e18,
            maxAnchorContinuousFallRate: 0.01e18,
            maxAnchorBelowBase: 0.03e18,
            maxAnchorAboveBase: 0.006e18,
            reanchorDelay: 12 hours,
            reanchorWindow: 1 days
        });
    }

    /// @dev The launch parameters of the JTRSY pair's oracle.
    function _jtrsyPairParameters() internal pure returns (TrailingAnchorOracleBase.Parameters memory) {
        return TrailingAnchorOracleBase.Parameters({
            maxPriceAboveAnchor: 0.0005e18,
            maxPriceBelowAnchor: 0.001e18,
            maxAnchorContinuousRiseRate: 0.055e18,
            maxAnchorContinuousFallRate: 0.005e18,
            maxAnchorBelowBase: 0.019e18,
            maxAnchorAboveBase: 0.0005e18,
            reanchorDelay: 12 hours,
            reanchorWindow: 1 days
        });
    }

    function _assertParameters(TrailingAnchorOracleBase nav, TrailingAnchorOracleBase.Parameters memory p)
        internal
        view
    {
        assertEq(nav.maxPriceAboveAnchor(), p.maxPriceAboveAnchor, "maxPriceAboveAnchor");
        assertEq(nav.maxPriceBelowAnchor(), p.maxPriceBelowAnchor, "maxPriceBelowAnchor");
        assertEq(nav.maxAnchorContinuousRiseRate(), p.maxAnchorContinuousRiseRate, "maxAnchorContinuousRiseRate");
        assertEq(nav.maxAnchorContinuousFallRate(), p.maxAnchorContinuousFallRate, "maxAnchorContinuousFallRate");
        assertEq(nav.maxAnchorBelowBase(), p.maxAnchorBelowBase, "maxAnchorBelowBase");
        assertEq(nav.maxAnchorAboveBase(), p.maxAnchorAboveBase, "maxAnchorAboveBase");
        assertEq(nav.reanchorDelay(), p.reanchorDelay, "reanchorDelay");
        assertEq(nav.reanchorWindow(), p.reanchorWindow, "reanchorWindow");
    }
}
