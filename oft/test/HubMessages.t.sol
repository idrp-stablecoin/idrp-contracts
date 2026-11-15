// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// The compliance path from the hub to the spokes, brakes only. A freeze or a pause decided by the
// hub quorum is relayed as a LayerZero message and applied on each spoke without the spoke's own
// quorum. Releases (unfreeze, unpause) are never relayed, and a release message is never applied:
// each spoke's own quorum releases. The spokes' own quorums keep working alongside. Run with:
//   forge test --match-test test_hubmsg -vv

import {Vm} from "forge-std/Vm.sol";
import {IDRP} from "idrp/IDRP.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {ILayerZeroEndpointV2, Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {HubComplianceRelay} from "../src/HubComplianceRelay.sol";
import {SpokeComplianceReceiver} from "../src/SpokeComplianceReceiver.sol";
import {CutoverMesh, RawForger} from "./CutoverMesh.sol";

contract HubMessages is CutoverMesh {
    using OptionsBuilder for bytes;

    uint8 internal constant MINT = 0;
    uint8 internal constant BURN = 1;
    uint8 internal constant FREEZE = 2;
    uint8 internal constant UNFREEZE = 3;
    uint8 internal constant PAUSE = 4;
    uint8 internal constant UNPAUSE = 5;

    HubComplianceRelay internal relay;
    SpokeComplianceReceiver internal rcv1;
    SpokeComplianceReceiver internal rcv2;

    function setUp() public override {
        super.setUp();
        relay = new HubComplianceRelay(endpoints[HUB], safe, address(chains[HUB].token), _opts());
        rcv1 = _receiver(S1);
        rcv2 = _receiver(S2);
    }

    function _opts() internal pure returns (bytes memory) {
        return OptionsBuilder.newOptions().addExecutorLzReceiveOption(LZ_RECEIVE_GAS, 0);
    }

    function _receiver(uint32 eid) internal returns (SpokeComplianceReceiver r) {
        r = new SpokeComplianceReceiver(endpoints[eid], safe, address(chains[eid].controller));
        vm.startPrank(safe);
        r.setPeer(HUB, addressToBytes32(address(relay)));
        relay.setPeer(eid, addressToBytes32(address(r)));
        chains[eid].controller.setRemoteReceiver(address(r));
        vm.stopPrank();
    }

    function _both() internal pure returns (uint32[] memory d) {
        d = new uint32[](2);
        (d[0], d[1]) = (S1, S2);
    }

    function _only(uint32 eid) internal pure returns (uint32[] memory d) {
        d = new uint32[](1);
        d[0] = eid;
    }

    /// `from` relays the hub's current state for `subject`. Permissionless.
    function _relay(address from, uint8 op, address subject, uint32[] memory dst) internal returns (bytes32[] memory guids) {
        uint256 fee = relay.quote(op, subject, dst);
        vm.deal(from, 1 ether);
        vm.prank(from);
        guids = relay.relay{value: fee}(op, subject, dst);
    }

    function _deliverMsgs(uint32[] memory dst) internal {
        for (uint256 i; i < dst.length; i++) {
            verifyPackets(dst[i], addressToBytes32(address(dst[i] == S1 ? rcv1 : rcv2)));
        }
    }

    /// An attacker's sender, with spoke 1's receiver repointed to it. Stands in for any
    /// forged-message path: a swapped peer, a verifier or library setting changed, or compromised
    /// verifiers. It can send any message, releases included.
    function _forger() internal returns (RawForger f) {
        f = new RawForger(endpoints[HUB], attacker);
        vm.prank(attacker);
        f.setPeer(S1, addressToBytes32(address(rcv1)));
        vm.prank(safe);
        rcv1.setPeer(HUB, addressToBytes32(address(f))); // the compromise
    }

    function _forgeMsg(RawForger f, uint8 op, address subject, uint64 seq) internal {
        bytes memory message = abi.encode(op, subject, seq);
        uint256 fee = f.quoteForge(S1, message, _opts());
        vm.deal(attacker, 1 ether);
        vm.prank(attacker);
        f.forge{value: fee}(S1, message, _opts());
    }

    /// The operations rcv1 reported as ignored, in order.
    function _ignored(Vm.Log[] memory logs) internal view returns (uint8[] memory ops) {
        uint256 n;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(rcv1) && logs[i].topics[0] == SpokeComplianceReceiver.Ignored.selector) n++;
        }
        ops = new uint8[](n);
        n = 0;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(rcv1) && logs[i].topics[0] == SpokeComplianceReceiver.Ignored.selector) {
                (ops[n++],) = abi.decode(logs[i].data, (uint8, uint64));
            }
        }
    }

    // ── the genuine path ─────────────────────────────────────────────────────────

    /// One approval on the hub freezes or pauses every spoke; no spoke signatures. A release is
    /// not relayed: each spoke's own quorum, with its own unpause rule, restarts it.
    function test_hubmsg_oneHubApprovalBrakesEverySpoke_releasesStayLocal() public {
        _tap(HUB, IDRPController.OperationType.Freeze, eve, 0);
        _relay(anyone, FREEZE, eve, _both());
        _deliverMsgs(_both());
        assertTrue(chains[S1].token.frozen(eve) && chains[S2].token.frozen(eve), "frozen on both spokes");

        _tap(HUB, IDRPController.OperationType.Pause, address(0), 0);
        _relay(anyone, PAUSE, address(0), _both());
        _deliverMsgs(_both());
        assertTrue(chains[S1].token.paused() && chains[S2].token.paused(), "paused on both spokes");

        _unpause(HUB);
        vm.expectRevert(abi.encodeWithSelector(HubComplianceRelay.OperationNotRelayed.selector, UNPAUSE));
        relay.relay(UNPAUSE, address(0), _both());
        _tap(HUB, IDRPController.OperationType.Unfreeze, eve, 0);
        vm.expectRevert(abi.encodeWithSelector(HubComplianceRelay.OperationNotRelayed.selector, UNFREEZE));
        relay.relay(UNFREEZE, eve, _both());
        assertTrue(chains[S1].token.paused() && chains[S2].token.paused(), "still paused on the spokes");

        _unpause(S1);
        _unpause(S2);
        _tap(S1, IDRPController.OperationType.Unfreeze, eve, 0);
        _tap(S2, IDRPController.OperationType.Unfreeze, eve, 0);
        assertFalse(chains[S1].token.paused() || chains[S2].token.paused(), "restarted by each spoke's quorum");
        assertFalse(chains[S1].token.frozen(eve) || chains[S2].token.frozen(eve), "released by each spoke's quorum");
    }

    /// The relay sends only a brake the hub has applied, and only freeze and pause.
    function test_hubmsg_relaySendsOnlyTheHubsCurrentBrakes() public {
        uint8[5] memory notRelayed = [MINT, BURN, UNFREEZE, UNPAUSE, 6];
        for (uint256 i; i < notRelayed.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(HubComplianceRelay.OperationNotRelayed.selector, notRelayed[i]));
            relay.quote(notRelayed[i], carol, _both());
            vm.expectRevert(abi.encodeWithSelector(HubComplianceRelay.OperationNotRelayed.selector, notRelayed[i]));
            relay.relay(notRelayed[i], carol, _both());
        }

        vm.expectRevert(HubComplianceRelay.StateNotMatching.selector);
        relay.relay(FREEZE, carol, _both()); // carol is not frozen on the hub
        vm.expectRevert(HubComplianceRelay.StateNotMatching.selector);
        relay.relay(PAUSE, address(0), _both()); // the hub is not paused
        _tap(HUB, IDRPController.OperationType.Pause, address(0), 0);
        vm.expectRevert(HubComplianceRelay.StateNotMatching.selector);
        relay.relay(PAUSE, carol, _both()); // a pause has no subject

        _tap(HUB, IDRPController.OperationType.Freeze, carol, 0);
        uint256 fee = relay.quote(FREEZE, carol, _both());
        vm.deal(anyone, 1 ether);
        vm.expectRevert(abi.encodeWithSelector(HubComplianceRelay.NotEnoughFee.selector, fee, fee - 1));
        vm.prank(anyone);
        relay.relay{value: fee - 1}(FREEZE, carol, _both());
        uint256 eth0 = anyone.balance;
        vm.prank(anyone);
        relay.relay{value: fee + 0.1 ether}(FREEZE, carol, _both());
        assertEq(eth0 - anyone.balance, fee, "paid exactly the fees; the excess came back");
        assertEq(relay.sequence(carol), 1);
    }

    /// LayerZero lets anyone execute verified messages, in any order. With brakes only, every
    /// message is a freeze or a pause, so the order cannot undo the hub's latest decision.
    function test_hubmsg_reorderedMessagesHaveNothingToUndo() public {
        _tap(HUB, IDRPController.OperationType.Freeze, carol, 0);
        bytes memory older = packets[_relay(anyone, FREEZE, carol, _only(S1))[0]];
        _tap(HUB, IDRPController.OperationType.Unfreeze, carol, 0); // the hub releases: nothing is relayed
        vm.warp(block.timestamp + 1 hours);
        _tap(HUB, IDRPController.OperationType.Freeze, carol, 0); // new evidence: freeze again
        bytes memory newer = packets[_relay(anyone, FREEZE, carol, _only(S1))[0]];
        this.validatePacket(older, "");
        this.validatePacket(newer, "");

        _execute(newer);
        _execute(older);
        assertTrue(chains[HUB].token.frozen(carol), "hub: frozen");
        assertTrue(chains[S1].token.frozen(carol), "spoke 1: frozen, whatever the order");
    }

    /// Spoke 1's own quorum freezes carol for a spoke-1 reason. Nothing the hub path can send
    /// lifts it: there is no release message, and the hub never froze her.
    function test_hubmsg_spokeOwnFreezeCannotBeLiftedFromTheHub() public {
        _tap(S1, IDRPController.OperationType.Freeze, carol, 0);

        vm.expectRevert(abi.encodeWithSelector(HubComplianceRelay.OperationNotRelayed.selector, UNFREEZE));
        vm.prank(carol);
        relay.relay(UNFREEZE, carol, _only(S1));
        vm.expectRevert(HubComplianceRelay.StateNotMatching.selector);
        vm.prank(carol);
        relay.relay(FREEZE, carol, _only(S1));

        assertTrue(chains[S1].token.frozen(carol), "spoke 1's own freeze stands");
        vm.expectRevert(IDRP.FrozenAccount.selector);
        vm.prank(carol);
        chains[S1].token.transfer(bob, 1e6);
    }

    // ── forged messages ──────────────────────────────────────────────────────────

    /// A forged release is delivered but ignored, with an event. A forged pause does stop spoke 1;
    /// spoke 1's own quorum restarts it.
    function test_hubmsg_forgedReleaseIgnored_forgedPauseUndoneLocally() public {
        _tap(S1, IDRPController.OperationType.Freeze, carol, 0);
        RawForger f = _forger();

        vm.recordLogs();
        _forgeMsg(f, UNFREEZE, carol, 1);
        _deliverMsgs(_only(S1));
        uint8[] memory ignored = _ignored(vm.getRecordedLogs());
        assertEq(ignored.length, 1);
        assertEq(ignored[0], UNFREEZE);
        assertTrue(chains[S1].token.frozen(carol), "a forged release is ignored");

        _forgeMsg(f, PAUSE, address(0), 2);
        _deliverMsgs(_only(S1));
        assertTrue(chains[S1].token.paused(), "a forged pause stops spoke 1");
        _forgeMsg(f, UNPAUSE, address(0), 3);
        _deliverMsgs(_only(S1));
        assertTrue(chains[S1].token.paused(), "a forged unpause is ignored");
        _unpause(S1); // spoke 1's own quorum, with its stricter unpause rule
        assertFalse(chains[S1].token.paused(), "and spoke 1's quorum restarts it");
    }

    /// Anything that is not a freeze or a pause is ignored without reverting, so it does not sit
    /// in the endpoint as a retryable failure.
    function test_hubmsg_nonBrakeMessagesAreIgnored() public {
        RawForger f = _forger();
        uint256 supply = chains[S1].token.totalSupply();
        uint8[5] memory ops = [MINT, BURN, UNFREEZE, UNPAUSE, 9];
        vm.recordLogs();
        for (uint256 i; i < ops.length; i++) {
            _forgeMsg(f, ops[i], carol, uint64(i + 1));
        }
        _deliverMsgs(_only(S1));
        uint8[] memory ignored = _ignored(vm.getRecordedLogs());
        assertEq(ignored.length, ops.length, "every non-brake message ignored");
        for (uint256 i; i < ops.length; i++) {
            assertEq(ignored[i], ops[i]);
        }
        assertEq(chains[S1].token.totalSupply(), supply);
        assertFalse(chains[S1].token.frozen(carol) || chains[S1].token.paused());
    }

    /// The Controller is the second line: even its own receiver can only freeze and pause.
    function test_hubmsg_controllerRefusesReleasesEvenFromTheReceiver() public {
        IDRPController ctl = chains[S1].controller;
        IDRPController.OperationType[4] memory refused = [
            IDRPController.OperationType.Unfreeze,
            IDRPController.OperationType.Unpause,
            IDRPController.OperationType.Mint,
            IDRPController.OperationType.Burn
        ];
        for (uint256 i; i < refused.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(IDRPController.RemoteOperationNotAllowed.selector, refused[i]));
            vm.prank(address(rcv1));
            ctl.executeRemoteOperation(refused[i], carol);
        }

        vm.expectRevert(IDRPController.NotRemoteReceiver.selector);
        vm.prank(attacker);
        ctl.executeRemoteOperation(IDRPController.OperationType.Freeze, carol);

        vm.prank(address(rcv1));
        ctl.executeRemoteOperation(IDRPController.OperationType.Freeze, carol);
        assertTrue(chains[S1].token.frozen(carol));

        // The Controller's admin switches the path off; a delivery then fails and waits.
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", attacker, bytes32(0)));
        vm.prank(attacker);
        ctl.setRemoteReceiver(attacker);
        vm.prank(safe);
        ctl.setRemoteReceiver(address(0));
        assertEq(ctl.remoteReceiver(), address(0));
        vm.expectRevert(IDRPController.NotRemoteReceiver.selector);
        vm.prank(address(rcv1));
        ctl.executeRemoteOperation(IDRPController.OperationType.Pause, address(0));
    }

    // ── a late freeze after a local release ──────────────────────────────────────

    /// The hub froze carol; the message to spoke 1 is confirmed there but not carried out. Spoke 1's
    /// own quorum had frozen her too. The case is cleared: the hub unfreezes, and spoke 1's quorum
    /// unfreezes her. If the old freeze is carried out now, it freezes her again: the safe direction,
    /// but a surprise for the operators.
    function _lateFreeze() internal returns (bytes memory late) {
        _tap(HUB, IDRPController.OperationType.Freeze, carol, 0);
        late = packets[_relay(anyone, FREEZE, carol, _only(S1))[0]];
        this.validatePacket(late, ""); // confirmed on spoke 1, not carried out
        _tap(HUB, IDRPController.OperationType.Unfreeze, carol, 0);
        _tap(S1, IDRPController.OperationType.Freeze, carol, 0);
        _tap(S1, IDRPController.OperationType.Unfreeze, carol, 0); // spoke 1's own release
        assertFalse(chains[S1].token.frozen(carol));
    }

    function test_hubmsg_lateFreezeRefreezesAfterLocalRelease() public {
        bytes memory late = _lateFreeze();
        _execute(late);
        assertTrue(chains[S1].token.frozen(carol), "the old freeze froze her again");
    }

    /// The receiver's delegate can clear a pending message without running it (EndpointV2.clear).
    function test_hubmsg_lateFreezeCanBeClearedByTheDelegate() public {
        bytes memory late = _lateFreeze();
        (Origin memory o,, bytes32 guid, bytes memory message,) = this.decodePacket(late);
        vm.prank(safe); // the receiver's owner, also its LayerZero delegate
        ILayerZeroEndpointV2(endpoints[S1]).clear(address(rcv1), o, guid, message);
        vm.expectRevert();
        this.executeAgain(late);
        assertFalse(chains[S1].token.frozen(carol), "cleared: not applied");
    }

    function executeAgain(bytes calldata late) external {
        _execute(late);
    }

    /// A relayed pause that reaches a spoke already paused by its own quorum fails (the token's
    /// pause() reverts when paused) and stays retryable. Anyone who executes it after the spoke's
    /// own unpause pauses the spoke again: the safe direction, but operators should clear it.
    function test_hubmsg_pauseToAPausedSpoke_waitsAndCanRepauseLater() public {
        _tap(S1, IDRPController.OperationType.Pause, address(0), 0);
        _tap(HUB, IDRPController.OperationType.Pause, address(0), 0);
        bytes memory packet = packets[_relay(anyone, PAUSE, address(0), _only(S1))[0]];
        this.validatePacket(packet, "");
        vm.expectRevert(abi.encodeWithSignature("EnforcedPause()"));
        this.executeAgain(packet);

        _unpause(S1);
        assertFalse(chains[S1].token.paused());
        _execute(packet);
        assertTrue(chains[S1].token.paused(), "the stale pause landed after the local unpause");
    }
}
