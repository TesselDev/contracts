// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {LocalUSDG} from "../src/mocks/LocalTokens.sol";

/// @dev EIP-3009 on the local USDG used for x402 payments.
contract LocalUSDGTest is Test {
    LocalUSDG internal usdg;
    uint256 internal pk = 0xA11CE;
    address internal payer;
    address internal payTo = makeAddr("payTo");
    address internal relayer = makeAddr("relayer");

    function setUp() public {
        vm.warp(1_800_000_000);
        payer = vm.addr(pk);
        usdg = new LocalUSDG(payer, 100e6);
    }

    function _sign(uint256 key, address from, address to, uint256 value, uint256 va, uint256 vb, bytes32 nonce)
        internal
        view
        returns (uint8 v, bytes32 r, bytes32 s)
    {
        bytes32 structHash =
            keccak256(abi.encode(usdg.TRANSFER_WITH_AUTHORIZATION_TYPEHASH(), from, to, value, va, vb, nonce));
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", usdg.DOMAIN_SEPARATOR(), structHash));
        return vm.sign(key, digest);
    }

    function test_domainMatchesUsdg() public view {
        bytes32 expected = keccak256(
            abi.encode(
                keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
                keccak256("Global Dollar"),
                keccak256("1"),
                block.chainid,
                address(usdg)
            )
        );
        assertEq(usdg.DOMAIN_SEPARATOR(), expected);
        assertEq(usdg.decimals(), 6);
    }

    function test_relayerSettlesSignedTransferOnce() public {
        uint256 va = block.timestamp - 60;
        uint256 vb = block.timestamp + 120;
        (uint8 v, bytes32 r, bytes32 s) = _sign(pk, payer, payTo, 10_000, va, vb, bytes32(uint256(1)));
        vm.prank(relayer);
        usdg.transferWithAuthorization(payer, payTo, 10_000, va, vb, bytes32(uint256(1)), v, r, s);
        assertEq(usdg.balanceOf(payTo), 10_000);
        assertEq(usdg.balanceOf(relayer), 0, "the relayer never holds the payment");
        assertTrue(usdg.authorizationState(payer, bytes32(uint256(1))));

        vm.prank(relayer);
        vm.expectRevert(LocalUSDG.AuthorizationUsedAlready.selector);
        usdg.transferWithAuthorization(payer, payTo, 10_000, va, vb, bytes32(uint256(1)), v, r, s);
    }

    function test_rejectsTamperingAndTimeWindow() public {
        uint256 va = block.timestamp - 60;
        uint256 vb = block.timestamp + 120;
        bytes32 n = bytes32(uint256(2));
        (uint8 v, bytes32 r, bytes32 s) = _sign(pk, payer, payTo, 10_000, va, vb, n);

        vm.expectRevert(LocalUSDG.InvalidSignature.selector);
        usdg.transferWithAuthorization(payer, payTo, 20_000, va, vb, n, v, r, s); // value raised

        vm.expectRevert(LocalUSDG.InvalidSignature.selector);
        usdg.transferWithAuthorization(payer, relayer, 10_000, va, vb, n, v, r, s); // recipient swapped

        (v, r, s) = _sign(0xB0B, payer, payTo, 10_000, va, vb, n); // someone else signs for the payer
        vm.expectRevert(LocalUSDG.InvalidSignature.selector);
        usdg.transferWithAuthorization(payer, payTo, 10_000, va, vb, n, v, r, s);

        (v, r, s) = _sign(pk, payer, payTo, 10_000, block.timestamp + 10, vb, n);
        vm.expectRevert(LocalUSDG.AuthorizationNotYetValid.selector);
        usdg.transferWithAuthorization(payer, payTo, 10_000, block.timestamp + 10, vb, n, v, r, s);

        (v, r, s) = _sign(pk, payer, payTo, 10_000, va, block.timestamp, n);
        vm.expectRevert(LocalUSDG.AuthorizationExpired.selector);
        usdg.transferWithAuthorization(payer, payTo, 10_000, va, block.timestamp, n, v, r, s);
        assertEq(usdg.balanceOf(payTo), 0);
    }
}
