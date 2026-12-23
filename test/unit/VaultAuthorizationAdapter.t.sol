// SPDX-License-Identifier: BUSL-1.1
pragma solidity ^0.8.0;

import {Midnight} from "@midnight/Midnight.sol";
import {IBundler3, Call} from "@bundler3/interfaces/IBundler3.sol";
import {ErrorsLib} from "@bundler3/libraries/ErrorsLib.sol";
import {IVaultV2} from "@vault-v2/interfaces/IVaultV2.sol";
import {IVaultV2Factory} from "@vault-v2/interfaces/IVaultV2Factory.sol";
import {AuthorizationAdapter} from "../../src/bundler/AuthorizationAdapter.sol";
import {VaultAuthorizationAdapter} from "../../src/bundler/VaultAuthorizationAdapter.sol";
import {MockERC20} from "../helpers/mocks/MockERC20.sol";
import {Fixtures} from "../helpers/Fixtures.sol";
import {enableDefaultLltvs} from "../helpers/LltvHelper.sol";

interface ITestMidnightAdapterFactory {
    function createMidnightAdapter(
        address parentVault,
        uint256[] calldata durations,
        address enterGateFactory,
        bytes32 preSalt
    ) external returns (address);
}

interface ITestMidnightAdapterRatifier {
    function isRootRatified(address maker, bytes32 root) external view returns (bool);
}

contract VaultAuthorizationAdapterTest is Fixtures {
    bytes4 internal constant UNAUTHORIZED = bytes4(keccak256("Unauthorized()"));
    bytes32 internal constant ROOT = keccak256("root");

    Midnight internal midnight;
    IBundler3 internal bundler3;
    VaultAuthorizationAdapter internal vaultAuthAdapter;
    AuthorizationAdapter internal authAdapter;
    IVaultV2 internal vault;
    address internal midnightAdapter;
    address internal rateRatifier;
    address internal priceRatifier;

    address internal owner = makeAddr("owner");
    address internal curator = makeAddr("curator");
    address internal allocator = makeAddr("allocator");
    address internal sentinel = makeAddr("sentinel");
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        midnight = new Midnight();
        enableDefaultLltvs(midnight);
        bundler3 = deployBundler3();
        vaultAuthAdapter = new VaultAuthorizationAdapter(address(bundler3));
        authAdapter = new AuthorizationAdapter(address(bundler3), address(midnight));
        rateRatifier = deployCode("MidnightAdapterRateRatifierV1.sol:MidnightAdapterRateRatifierV1");
        priceRatifier = deployCode("MidnightAdapterPriceRatifierV1.sol:MidnightAdapterPriceRatifierV1");

        IVaultV2Factory vaultFactory = IVaultV2Factory(deployCode("VaultV2Factory.sol:VaultV2Factory"));
        ITestMidnightAdapterFactory adapterFactory = ITestMidnightAdapterFactory(
            deployCode("MidnightAdapterFactory.sol:MidnightAdapterFactory", abi.encode(address(midnight)))
        );
        vault = IVaultV2(vaultFactory.createVaultV2(owner, address(new MockERC20("Loan", "LOAN", 18)), bytes32(0)));
        vm.prank(owner);
        vault.setCurator(curator);
        midnightAdapter = adapterFactory.createMidnightAdapter(address(vault), new uint256[](0), address(0), bytes32(0));

        _submitAndExec(abi.encodeCall(IVaultV2.setIsAllocator, (allocator, true)));
        vm.prank(owner);
        vault.setIsSentinel(sentinel, true);

        address[3] memory actors = [allocator, sentinel, stranger];
        for (uint256 i; i < actors.length; i++) {
            vm.prank(actors[i]);
            midnight.setIsAuthorized(address(vaultAuthAdapter), true, actors[i]);
        }
    }

    function _submitAndExec(bytes memory data) internal {
        vm.prank(curator);
        vault.submit(data);
        (bool success,) = address(vault).call(data);
        require(success, "vault call failed");
    }

    function _ratifyCall(address ratifier, bool value) internal view returns (Call memory) {
        return _call(
            address(vaultAuthAdapter),
            abi.encodeCall(
                vaultAuthAdapter.midnightAdapterRatifierSetIsRootRatified, (ratifier, midnightAdapter, ROOT, value)
            )
        );
    }

    function _ratify(address initiator, address ratifier, bool value) internal {
        Call[] memory calls = new Call[](1);
        calls[0] = _ratifyCall(ratifier, value);
        vm.prank(initiator);
        bundler3.multicall(calls);
    }

    function _isRatified(address ratifier) internal view returns (bool) {
        return ITestMidnightAdapterRatifier(ratifier).isRootRatified(midnightAdapter, ROOT);
    }

    function test_allocatorRatifiesOnRateRatifier() public {
        _ratify(allocator, rateRatifier, true);
        assertTrue(_isRatified(rateRatifier), "ratified");
        assertFalse(_isRatified(priceRatifier), "other ratifier untouched");
    }

    function test_allocatorRatifiesOnPriceRatifier() public {
        _ratify(allocator, priceRatifier, true);
        assertTrue(_isRatified(priceRatifier), "ratified");
    }

    function test_allocatorUnratifies() public {
        _ratify(allocator, rateRatifier, true);
        _ratify(allocator, rateRatifier, false);
        assertFalse(_isRatified(rateRatifier), "unratified");
    }

    function test_sentinelUnratifiesOnly() public {
        _ratify(allocator, rateRatifier, true);

        Call[] memory calls = new Call[](1);
        calls[0] = _ratifyCall(rateRatifier, true);
        vm.prank(sentinel);
        vm.expectRevert(UNAUTHORIZED);
        bundler3.multicall(calls);

        _ratify(sentinel, rateRatifier, false);
        assertFalse(_isRatified(rateRatifier), "unratified by the sentinel");
    }

    function test_revertsForNonAllocator() public {
        Call[] memory calls = new Call[](1);
        calls[0] = _ratifyCall(rateRatifier, true);
        vm.prank(stranger);
        vm.expectRevert(UNAUTHORIZED);
        bundler3.multicall(calls);
    }

    function test_revertsWithoutMidnightAuthorization() public {
        vm.prank(allocator);
        midnight.setIsAuthorized(address(vaultAuthAdapter), false, allocator);

        Call[] memory calls = new Call[](1);
        calls[0] = _ratifyCall(rateRatifier, true);
        vm.prank(allocator);
        vm.expectRevert(UNAUTHORIZED);
        bundler3.multicall(calls);
    }

    /// @dev The allocator only authorized AuthorizationAdapter; the bundle authorizes this adapter, then ratifies.
    function test_authorizeAndRatifyInOneBundle() public {
        vm.startPrank(allocator);
        midnight.setIsAuthorized(address(vaultAuthAdapter), false, allocator);
        midnight.setIsAuthorized(address(authAdapter), true, allocator);
        vm.stopPrank();

        Call[] memory calls = new Call[](2);
        calls[0] = _call(
            address(authAdapter), abi.encodeCall(authAdapter.midnightSetIsAuthorized, (address(vaultAuthAdapter), true))
        );
        calls[1] = _ratifyCall(rateRatifier, true);
        vm.prank(allocator);
        bundler3.multicall(calls);

        assertTrue(_isRatified(rateRatifier), "ratified");
    }

    function test_onlyBundler3_directCallReverts() public {
        vm.prank(allocator);
        vm.expectRevert(ErrorsLib.UnauthorizedSender.selector);
        vaultAuthAdapter.midnightAdapterRatifierSetIsRootRatified(rateRatifier, midnightAdapter, ROOT, true);
    }

    function test_constructor_setsBundler3() public view {
        assertEq(vaultAuthAdapter.BUNDLER3(), address(bundler3));
    }
}
