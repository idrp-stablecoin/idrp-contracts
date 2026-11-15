// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Redeeming from a spoke, two more ways besides the redemption address (test_ops):
//   same address as today — users keep transferring to their own chain's Controller; the
//                            Controller sends the batch to the hub Controller over the bridge,
//                            and the quorum burns it there;
//   bridge with a note     — the user bridges to a hub contract with an order ID (LayerZero
//                            "compose"); the hub records who redeemed and passes the IDRP on.
// Run with:
//   forge test --match-test test_redeem -vv

import {Vm} from "forge-std/Vm.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {IOFT, SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {MessagingFee} from "@layerzerolabs/oft-evm/contracts/OFTCore.sol";
import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {RedemptionComposer} from "./helpers/RedemptionComposer.sol";
import {CutoverMesh} from "./CutoverMesh.sol";

contract Redemptions is CutoverMesh {
    using OptionsBuilder for bytes;

    /// Users transfer to the same Controller address on spoke 1 as today. Before anything is sent,
    /// a rejected redemption can still be returned on spoke 1. A role holder sends the batch to the
    /// hub Controller; the quorum burns it on the hub. Supply and backing stay in step.
    function _hubOptions() internal pure returns (bytes memory) {
        return OptionsBuilder.newOptions().addExecutorLzReceiveOption(LZ_RECEIVE_GAS, 0);
    }

    function _setHubRoute(uint32 eid) internal returns (IDRPController ctl) {
        ctl = chains[eid].controller;
        vm.prank(safe);
        ctl.setHubRoute(chains[eid].oft, HUB, address(chains[HUB].controller), _hubOptions());
    }

    function test_redeem_sameControllerAddress_controllerForwardsToHub() public {
        IDRPController s1Ctl = _setHubRoute(S1);
        address hubCtl = address(chains[HUB].controller);

        vm.prank(carol);
        chains[S1].token.transfer(bob, 200e6);
        vm.prank(carol);
        chains[S1].token.transfer(address(s1Ctl), 300e6); // as today: to the Controller on her chain
        vm.prank(bob);
        chains[S1].token.transfer(address(s1Ctl), 200e6);

        vm.prank(safe); // bob's redemption is rejected: returned on spoke 1 (today's admin withdrawal)
        s1Ctl.withdrawToken(address(chains[S1].token), bob, 200e6);
        assertEq(_bal(S1, bob), 200e6, "returned without the bridge");

        uint256 hubSupply0 = chains[HUB].token.totalSupply();
        uint256 spokeSupply0 = _spokeSupply();
        uint256 fee = s1Ctl.quoteForwardToHub(300e6);
        vm.deal(officer, 1 ether);
        vm.prank(officer);
        s1Ctl.forwardRedemptionsToHub{value: fee}(300e6);
        _deliver(HUB);
        assertEq(_bal(HUB, hubCtl), 300e6, "arrived at the hub Controller");

        _tap(HUB, IDRPController.OperationType.Burn, hubCtl, 300e6);
        assertEq(hubSupply0 - chains[HUB].token.totalSupply(), 300e6, "burned on the hub");
        assertEq(spokeSupply0 - _spokeSupply(), 300e6, "and gone from spoke 1");
        _assertBacked();

        vm.expectRevert(bytes("Caller does not have the required role"));
        vm.prank(attacker);
        s1Ctl.forwardRedemptionsToHub(1);
    }

    /// The user bridges to a hub contract with an order ID. After the bridge credits it, the
    /// endpoint calls it with the original sender on spoke 1, the amount and the note. The hub sees
    /// who redeemed, not only the lockbox. The IDRP goes on to the hub Controller.
    function test_redeem_bridgeWithNote_hubKnowsWhoRedeemed() public {
        address hubCtl = address(chains[HUB].controller);
        RedemptionComposer composer =
            new RedemptionComposer(address(chains[HUB].token), endpoints[HUB], chains[HUB].oft, hubCtl);
        bytes32 orderId = keccak256("platform-order-1234");

        bytes memory opts =
            OptionsBuilder.newOptions().addExecutorLzReceiveOption(LZ_RECEIVE_GAS, 0).addExecutorLzComposeOption(0, 200_000, 0);
        SendParam memory p =
            SendParam(HUB, addressToBytes32(address(composer)), 300e6, 300e6, opts, abi.encode(orderId), "");
        MessagingFee memory fee = IOFT(chains[S1].oft).quoteSend(p, false);
        vm.prank(carol);
        IOFT(chains[S1].oft).send{value: fee.nativeFee}(p, fee, carol);

        vm.recordLogs();
        _deliver(HUB); // the bridge credits the composer and queues the compose call
        (address from, address to, bytes32 guid, uint16 index, bytes memory message) =
            _composeSent(vm.getRecordedLogs());
        assertEq(_bal(HUB, address(composer)), 300e6);

        vm.expectEmit(true, true, true, true, address(composer));
        emit RedemptionComposer.RedemptionReceived(guid, S1, carol, 300e6, orderId);
        vm.prank(anyone); // the executor; anyone may
        ILayerZeroEndpointV2(endpoints[HUB]).lzCompose(from, to, guid, index, message, "");
        assertEq(_bal(HUB, hubCtl), 300e6, "passed to the hub Controller");

        _tap(HUB, IDRPController.OperationType.Burn, hubCtl, 300e6);
        _assertBacked();

        vm.expectRevert(bytes("Only the endpoint"));
        composer.lzCompose(chains[HUB].oft, guid, message, address(0), "");

        // Any contract can queue a compose call to the composer through the endpoint. One that does
        // not come from the hub's bridge adapter is refused (here: a fake 300 "redemption" by eve).
        deal(address(chains[HUB].token), address(composer), 300e6); // as if other redemptions were waiting
        bytes memory fake = abi.encodePacked(
            uint64(1), uint32(S1), uint256(300e6), addressToBytes32(eve), abi.encode(keccak256("fake"))
        );
        vm.prank(attacker);
        ILayerZeroEndpointV2(endpoints[HUB]).sendCompose(address(composer), bytes32("fake"), 0, fake);
        vm.expectRevert(bytes("Only the hub adapter"));
        ILayerZeroEndpointV2(endpoints[HUB]).lzCompose(attacker, address(composer), bytes32("fake"), 0, fake, "");
    }

    function _composeSent(Vm.Log[] memory logs)
        internal
        view
        returns (address from, address to, bytes32 guid, uint16 index, bytes memory message)
    {
        bytes32 sig = keccak256("ComposeSent(address,address,bytes32,uint16,bytes)");
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == endpoints[HUB] && logs[i].topics[0] == sig) {
                return abi.decode(logs[i].data, (address, address, bytes32, uint16, bytes));
            }
        }
        revert("no ComposeSent");
    }

    /// The admin fixes the route; the caller pays exactly the fee (the rest is refunded) and the
    /// adapter gets exactly the amount it moves: no allowance is left behind.
    function test_redeem_forwardToHub_routeFeeRefundAndExactApproval() public {
        IDRPController s1Ctl = chains[S1].controller;
        vm.deal(officer, 1 ether);
        vm.expectRevert(IDRPController.HubRouteNotSet.selector);
        vm.prank(officer);
        s1Ctl.forwardRedemptionsToHub(1);

        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", attacker, bytes32(0)));
        vm.prank(attacker);
        s1Ctl.setHubRoute(chains[S1].oft, HUB, attacker, _hubOptions());
        vm.expectRevert(IDRPController.InvalidHubRoute.selector);
        vm.prank(safe);
        s1Ctl.setHubRoute(address(0), HUB, address(chains[HUB].controller), _hubOptions());

        _setHubRoute(S1);
        (address adapter, uint32 hubEid, address hubController, bytes memory options) = s1Ctl.hubRoute();
        assertEq(adapter, chains[S1].oft);
        assertEq(hubEid, HUB);
        assertEq(hubController, address(chains[HUB].controller));
        assertEq(options, _hubOptions());

        vm.prank(carol);
        chains[S1].token.transfer(address(s1Ctl), 300e6);
        uint256 fee = s1Ctl.quoteForwardToHub(300e6);
        vm.expectRevert(abi.encodeWithSelector(IDRPController.FeeTooLow.selector, fee, fee - 1));
        vm.prank(officer);
        s1Ctl.forwardRedemptionsToHub{value: fee - 1}(300e6);

        uint256 eth0 = officer.balance;
        vm.prank(officer);
        s1Ctl.forwardRedemptionsToHub{value: fee + 0.01 ether}(300e6);
        assertEq(eth0 - officer.balance, fee, "paid exactly the fee; the excess came back");
        assertEq(chains[S1].token.allowance(address(s1Ctl), chains[S1].oft), 0, "no allowance left");
        _deliver(HUB);
        assertEq(_bal(HUB, address(chains[HUB].controller)), 300e6);
        _assertBacked();
    }
}
