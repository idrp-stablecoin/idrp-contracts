// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// The hub-and-spoke story end to end, narrated. Run with:
//   forge test --match-test test_scenario -vv

import {console2} from "forge-std/console2.sol";
import {IDRP} from "idrp/IDRP.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {LocalMesh} from "./LocalMesh.sol";

contract Scenario is LocalMesh {
    function test_scenario_canonicalHubAndSpoke() public {
        // 0. Today: three chains on the previous implementations, each issuing through its own quorum.
        _preCutoverSupply();
        _logState("0. Today: each chain issues through its own quorum");

        // 1. Cutover. Every token and Controller is upgraded in place to the same implementation:
        //    same address, same balances. The role comes from settings, not from different code.
        address s1Before = address(chains[S1].token);
        uint256 carolBefore = _bal(S1, carol);
        _upgradeAll();
        assertEq(address(chains[S1].token), s1Before, "spoke token address unchanged");
        assertEq(_bal(S1, carol), carolBefore, "balances survive the upgrade");
        uint32[3] memory eids = [HUB, S1, S2];
        for (uint256 i; i < eids.length; i++) {
            assertEq(_impl(address(chains[eids[i]].token)), address(tokenImpl), "one token implementation");
            assertEq(_impl(address(chains[eids[i]].controller)), address(controllerImpl), "one Controller implementation");
            assertEq(chains[eids[i]].token.bridge(), address(0), "bridge slot starts empty");
            assertFalse(chains[eids[i]].token.issuanceDisabled(), "issuance starts on");
        }

        _deployHubLockbox();
        _deploySpokeAdapter(S1);
        _deploySpokeAdapter(S2);
        _makeSpoke(S1); // issuance off for good, adapter proposed as the bridge
        _makeSpoke(S2);
        vm.warp(block.timestamp + 48 hours);
        _acceptBridge(S1);
        _acceptBridge(S2);
        assertEq(chains[S1].token.bridge(), chains[S1].oft);
        assertTrue(chains[S1].token.issuanceDisabled() && chains[S2].token.issuanceDisabled(), "spokes: issuance off");
        assertFalse(chains[HUB].token.issuanceDisabled(), "hub: issuance on");
        _wire(HUB, S1);
        _wire(HUB, S2);
        _wire(S1, S2);

        uint256 officialBeforeBackfill = chains[HUB].token.totalSupply();
        _backfill();
        _assertBacked();
        _logState("1. Cutover: one implementation everywhere, spokes set up, backfill locked on the hub");
        console2.log("  backfill quorum Mint on the hub     :", (chains[HUB].token.totalSupply() - officialBeforeBackfill) / 1e6);

        _approveAdapter(HUB, alice);
        _approveAdapter(S1, carol);
        _approveAdapter(S1, bob);
        uint256 official = chains[HUB].token.totalSupply();

        // 2. Hub -> spoke: lock on the hub, mint on spoke 1.
        _send(HUB, alice, S1, bob, 1_000e6);
        _deliver(S1);
        assertEq(_bal(S1, bob), 1_000e6);
        _assertBacked();
        _logState("2. alice (hub) -> bob (spoke1), 1,000: locked on the hub, minted on spoke1");

        // 3. Spoke -> spoke: burn on spoke 1, mint on spoke 2. The hub doesn't move.
        _send(S1, bob, S2, eve, 400e6);
        _deliver(S2);
        assertEq(_bal(S2, eve), 400e6);
        _assertBacked();
        _logState("3. bob (spoke1) -> eve (spoke2), 400: burned on spoke1, minted on spoke2");

        // 4. Spoke -> hub: burn on spoke 1, unlock on the hub.
        _send(S1, carol, HUB, carol, 500e6);
        _deliver(HUB);
        assertEq(_bal(HUB, carol), 500e6);
        _assertBacked();
        _logState("4. carol (spoke1) -> carol (hub), 500: burned on spoke1, unlocked on the hub");
        assertEq(chains[HUB].token.totalSupply(), official, "bridging never changes the official supply");

        // 5. On-ramp straight to a spoke: quorum Mint on the hub, then the depository bridges it.
        _tap(HUB, IDRPController.OperationType.Mint, address(0), 2_000e6);
        _approveAdapter(HUB, depository);
        _send(HUB, depository, S2, dave, 2_000e6);
        _deliver(S2);
        assertEq(_bal(S2, dave), 3_000e6 + 2_000e6);
        assertEq(chains[HUB].token.totalSupply(), official + 2_000e6, "issued only through the hub quorum");
        _assertBacked();
        _logState("5. On-ramp to spoke2: quorum Mint 2,000 on the hub + bridge to dave");

        // 6. Off-ramp from a spoke: bridge to the hub Controller, then a normal quorum Burn there.
        address hubController = address(chains[HUB].controller);
        _send(S1, carol, HUB, hubController, 1_000e6);
        _deliver(HUB);
        _tap(HUB, IDRPController.OperationType.Burn, hubController, 1_000e6);
        assertEq(chains[HUB].token.totalSupply(), official + 2_000e6 - 1_000e6);
        _assertBacked();
        _logState("6. Off-ramp from spoke1: carol bridges 1,000 to the hub Controller + quorum Burn");

        // 7. A spoke cannot issue: its quorum Mint is refused by the token.
        LocalMesh.SignedOp memory spokeMint = _signOp(S1, IDRPController.OperationType.Mint, address(0), 1e6, 1 hours);
        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        vm.prank(officer);
        chains[S1].controller.executeOperation(
            spokeMint.op, spokeMint.to, spokeMint.amount, spokeMint.id, spokeMint.deadline, spokeMint.sigs
        );

        console2.log("");
        console2.log("Invariant held after every step: hub lockbox == spoke1 supply + spoke2 supply");
    }
}
