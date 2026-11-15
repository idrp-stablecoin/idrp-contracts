// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Day-to-day operations after the cutover: purchases and redemptions for spoke users that keep
// the custodian and the user on plain transfers, and a pause on one spoke. Run with:
//   forge test --match-test test_ops -vv

import {console2} from "forge-std/console2.sol";
import {MessagingFee} from "@layerzerolabs/oft-evm/contracts/OFTCore.sol";
import {IDRP} from "idrp/IDRP.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {BridgeForwarder} from "../src/BridgeForwarder.sol";
import {CutoverMesh} from "./CutoverMesh.sol";

contract Operations is CutoverMesh {
    /// Purchase for a user on spoke 1. The quorum mints on the hub into the depository, as today.
    /// The custodian then makes two plain transfers: on the hub to the forwarding address for spoke 1,
    /// and on spoke 1 from its own depository to the user. Whoever triggers the bridge step, the
    /// IDRP can only arrive at the depository on spoke 1.
    function test_ops_purchaseToSpoke_custodianOnlyTransfers() public {
        BridgeForwarder toSpoke1 = _forwarder(HUB, S1, depository);
        uint256 depoSpoke0 = _bal(S1, depository);

        _tap(HUB, IDRPController.OperationType.Mint, address(0), 2_000e6); // unchanged: into the hub depository
        vm.prank(depository);
        chains[HUB].token.transfer(address(toSpoke1), 2_000e6); // custodian: plain transfer

        _forward(toSpoke1, attacker); // anyone can press the button; the destination is fixed
        _deliver(S1);
        assertEq(_bal(S1, depository) - depoSpoke0, 2_000e6, "arrived at the custodian's own spoke wallet");

        vm.prank(depository);
        chains[S1].token.transfer(bob, 2_000e6); // custodian: plain transfer, as today
        assertEq(_bal(S1, bob), 2_000e6);
        assertEq(_bal(HUB, address(toSpoke1)), 0);
        _assertBacked();
    }

    /// Redemption by users on spoke 1. Each user makes a plain transfer on spoke 1 to the redemption
    /// address, which the platform screens as it screens transfers to the Controller today. One
    /// bridge message carries the batch to the hub Controller; the quorum burns there.
    /// The spoke's own quorum still governs the address: a frozen user cannot send to it.
    function test_ops_redemptionFromSpoke_userOnlyTransfers() public {
        BridgeForwarder redeem1 = _forwarder(S1, HUB, address(chains[HUB].controller));
        address hubCtl = address(chains[HUB].controller);
        vm.prank(carol);
        chains[S1].token.transfer(bob, 200e6);

        vm.prank(carol);
        chains[S1].token.transfer(address(redeem1), 300e6); // user: plain transfer on spoke 1
        vm.prank(bob);
        chains[S1].token.transfer(address(redeem1), 200e6);

        _tap(S1, IDRPController.OperationType.Freeze, carol, 0);
        vm.prank(carol);
        vm.expectRevert(IDRP.FrozenAccount.selector);
        chains[S1].token.transfer(address(redeem1), 1e6);

        uint256 hubSupply0 = chains[HUB].token.totalSupply();
        uint256 spokeSupply0 = _spokeSupply();
        MessagingFee memory fee = redeem1.quote();
        console2.log("one LayerZero fee for the whole batch (wei):", fee.nativeFee);
        _forward(redeem1, anyone);
        _deliver(HUB);
        assertEq(_bal(HUB, hubCtl), 500e6, "batch arrived at the hub Controller");

        _tap(HUB, IDRPController.OperationType.Burn, hubCtl, 500e6); // unchanged operation, on the hub
        assertEq(hubSupply0 - chains[HUB].token.totalSupply(), 500e6, "burned on the hub");
        assertEq(spokeSupply0 - _spokeSupply(), 500e6, "and gone from spoke 1");
        _assertBacked();
    }

    /// A quorum Pause of spoke 1 stops everything on spoke 1, including the bridge: sends from it
    /// revert, deliveries to it wait. After Unpause (its stricter signer rule), the waiting delivery
    /// is retried and lands. The hub and spoke 2 are not affected.
    function test_ops_spokePause_holdsDeliveriesUntilUnpause() public {
        _tap(S1, IDRPController.OperationType.Pause, address(0), 0);

        vm.expectRevert(abi.encodeWithSignature("EnforcedPause()"));
        this.sendExternal(S1, carol, HUB, carol, 100e6);

        bytes memory toSpoke1 = packets[_send(HUB, alice, S1, bob, 1_000e6).guid];
        this.validatePacket(toSpoke1, "");
        _executeReverts(toSpoke1, abi.encodeWithSignature("EnforcedPause()"));

        _send(HUB, alice, S2, eve, 700e6); // other pathways keep working
        _deliver(S2);
        assertEq(_bal(S2, eve), 700e6);

        _unpause(S1);
        _execute(toSpoke1);
        assertEq(_bal(S1, bob), 1_000e6, "the held delivery landed after Unpause");
        _assertBacked();
    }
}
