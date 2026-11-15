// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// The cross-chain settings of the shared implementation: the issuance switch, the two-step bridge
// and its emergency brake, the bridgeMint/bridgeBurn checks, mint routes, and the ERC-7201
// storage locations. Run with:
//   forge test --match-contract BridgeSettings -vv

import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {IDRP} from "idrp/IDRP.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {CutoverMesh} from "./CutoverMesh.sol";

contract BridgeSettings is CutoverMesh {
    function _erc7201(string memory id) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256(bytes(id))) - 1)) & ~bytes32(uint256(0xff));
    }

    function _at(bytes32 base, uint256 offset) internal pure returns (bytes32) {
        return bytes32(uint256(base) + offset);
    }

    /// The namespaced storage sits where the ERC-7201 formula puts it, and holds what the views report.
    function test_settings_erc7201Slots() public {
        bytes32 tokenSlot = _erc7201("idrp.storage.Bridge");
        bytes32 ctlSlot = _erc7201("idrp.storage.ControllerBridge");
        assertEq(tokenSlot, 0xd68d3abc85463d09bf8023b341948e4d5a8fedc77253cdd9e9001241e3568000);
        assertEq(ctlSlot, 0xf88a922f9c9991fc0b4d4a08b9f46e46193b9f8b9e1d41fa96bf65b999838700);

        // Token. +0: bridge (bytes 0-19) | issuanceDisabled (byte 20).
        IDRP s1 = chains[S1].token;
        bytes32 word = vm.load(address(s1), tokenSlot);
        assertEq(address(uint160(uint256(word))), s1.bridge());
        assertEq(uint8(uint256(word) >> 160), 1, "issuanceDisabled packed after the bridge");
        assertEq(vm.load(address(chains[HUB].token), tokenSlot), bytes32(0), "hub: nothing set");

        // +1: pendingBridge, +2: pendingBridgeEta, +3: mintRoute mapping.
        address next = makeAddr("nextBridge");
        vm.prank(safe);
        s1.proposeBridge(next);
        assertEq(address(uint160(uint256(vm.load(address(s1), _at(tokenSlot, 1))))), next);
        assertEq(uint256(vm.load(address(s1), _at(tokenSlot, 2))), s1.pendingBridgeEta());
        address route = makeAddr("route");
        vm.prank(safe);
        chains[HUB].token.setMintRoute(route, true);
        bytes32 routeSlot = keccak256(abi.encode(route, uint256(tokenSlot) + 3));
        assertEq(uint256(vm.load(address(chains[HUB].token), routeSlot)), 1);

        // Controller. +0: remoteReceiver, +1: hubAdapter | hubEid, +2: hubController, +3: hubOptions.
        IDRPController ctl = chains[S1].controller;
        address receiver = makeAddr("receiver");
        address hubCtl = address(chains[HUB].controller);
        vm.startPrank(safe);
        ctl.setRemoteReceiver(receiver);
        ctl.setHubRoute(chains[S1].oft, HUB, hubCtl, hex"0003");
        vm.stopPrank();
        assertEq(vm.load(address(ctl), ctlSlot), bytes32(uint256(uint160(receiver))));
        bytes32 w1 = vm.load(address(ctl), _at(ctlSlot, 1));
        assertEq(address(uint160(uint256(w1))), chains[S1].oft);
        assertEq(uint32(uint256(w1) >> 160), HUB);
        assertEq(vm.load(address(ctl), _at(ctlSlot, 2)), bytes32(uint256(uint160(hubCtl))));
        // Short bytes: data left-aligned, length * 2 in the lowest byte.
        assertEq(vm.load(address(ctl), _at(ctlSlot, 3)), bytes32(hex"0003") | bytes32(uint256(4)));
    }

    /// One implementation everywhere; the role is a setting.
    function test_settings_oneImplementation_roleBySettings() public view {
        uint32[3] memory eids = [HUB, S1, S2];
        for (uint256 i; i < eids.length; i++) {
            assertEq(_impl(address(chains[eids[i]].token)), address(tokenImpl));
            assertEq(_impl(address(chains[eids[i]].controller)), address(controllerImpl));
        }
        assertFalse(chains[HUB].token.issuanceDisabled());
        assertEq(chains[HUB].token.bridge(), address(0));
        assertTrue(chains[S1].token.issuanceDisabled() && chains[S2].token.issuanceDisabled());
        assertEq(chains[S1].token.bridge(), chains[S1].oft);
        assertEq(chains[S2].token.bridge(), chains[S2].oft);
    }

    /// With issuance disabled, mint, burn and mintTo revert, called directly or through the quorum.
    function test_settings_issuanceDisabled_blocksMintBurnAndMintTo() public {
        IDRP s1 = chains[S1].token;
        address ctl = address(chains[S1].controller);
        address route = makeAddr("route");
        vm.prank(safe);
        s1.setMintRoute(route, true);

        vm.startPrank(ctl);
        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        s1.mint(1);
        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        s1.burn(ctl, 1);
        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        s1.burn(depository, 1);
        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        s1.mintTo(route, 1);
        vm.stopPrank();

        vm.prank(carol);
        s1.transfer(ctl, 100e6); // a redemption waiting at the spoke Controller
        SignedOp memory burnOp = _signOp(S1, IDRPController.OperationType.Burn, ctl, 100e6, 1 hours);
        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        vm.prank(officer);
        chains[S1].controller.executeOperation(burnOp.op, burnOp.to, burnOp.amount, burnOp.id, burnOp.deadline, burnOp.sigs);

        uint256 hubSupply = chains[HUB].token.totalSupply();
        _tap(HUB, IDRPController.OperationType.Mint, address(0), 1e6);
        assertEq(chains[HUB].token.totalSupply(), hubSupply + 1e6, "the hub still issues");
    }

    /// disableIssuance: admin only, one-way.
    function test_settings_disableIssuance_adminOnly_oneWay() public {
        IDRP hub = chains[HUB].token;
        vm.expectRevert(IDRP.NotAdmin.selector);
        vm.prank(attacker);
        hub.disableIssuance();

        vm.expectEmit(address(hub));
        emit IDRP.NativeIssuanceDisabled();
        vm.prank(safe);
        hub.disableIssuance();
        assertTrue(hub.issuanceDisabled());

        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        vm.prank(safe);
        hub.disableIssuance();
        (bool ok,) = address(hub).call(abi.encodeWithSignature("enableIssuance()"));
        assertFalse(ok, "no way back");
    }

    /// proposeBridge needs issuance disabled, a non-zero address and the admin.
    function test_settings_proposeBridge_requiresIssuanceDisabled() public {
        vm.expectRevert(IDRP.IssuanceNotDisabled.selector);
        vm.prank(safe);
        chains[HUB].token.proposeBridge(makeAddr("bridge"));
        assertEq(chains[HUB].token.pendingBridge(), address(0));

        vm.expectRevert(IDRP.NotAdmin.selector);
        vm.prank(attacker);
        chains[S1].token.proposeBridge(attacker);
        vm.expectRevert(IDRP.InvalidBridge.selector);
        vm.prank(safe);
        chains[S1].token.proposeBridge(address(0));
    }

    /// acceptBridge works only after UPGRADE_DELAY; until then the active bridge is unchanged.
    function test_settings_acceptBridge_beforeEtaReverts() public {
        IDRP s1 = chains[S1].token;
        address current = chains[S1].oft;
        vm.expectRevert(IDRP.NoPendingBridge.selector);
        vm.prank(safe);
        s1.acceptBridge();

        address next = makeAddr("nextBridge");
        uint256 expectedEta = block.timestamp + s1.UPGRADE_DELAY();
        vm.expectEmit(address(s1));
        emit IDRP.BridgeProposed(next, expectedEta);
        vm.prank(safe);
        s1.proposeBridge(next);
        assertEq(s1.pendingBridge(), next);
        assertEq(s1.pendingBridgeEta(), expectedEta);
        assertEq(expectedEta - block.timestamp, 48 hours);
        assertEq(s1.bridge(), current, "active bridge unchanged while pending");

        vm.warp(expectedEta - 1);
        vm.expectRevert(IDRP.BridgeTimelockNotExpired.selector);
        vm.prank(safe);
        s1.acceptBridge();

        // A new proposal replaces the pending one and restarts the delay.
        address other = makeAddr("otherBridge");
        vm.prank(safe);
        s1.proposeBridge(other);
        assertEq(s1.pendingBridgeEta(), block.timestamp + 48 hours);
        vm.warp(expectedEta);
        vm.expectRevert(IDRP.BridgeTimelockNotExpired.selector);
        vm.prank(safe);
        s1.acceptBridge();

        vm.warp(s1.pendingBridgeEta());
        vm.expectRevert(IDRP.NotAdmin.selector);
        vm.prank(attacker);
        s1.acceptBridge();
        vm.expectEmit(address(s1));
        emit IDRP.BridgeAccepted(current, other);
        vm.prank(safe);
        s1.acceptBridge();
        assertEq(s1.bridge(), other);
        assertEq(s1.pendingBridge(), address(0));
        assertEq(s1.pendingBridgeEta(), 0);
    }

    /// clearBridge takes effect in the same block and cancels a pending proposal too.
    function test_settings_clearBridge_isInstant() public {
        IDRP s1 = chains[S1].token;
        address current = chains[S1].oft;
        address next = makeAddr("nextBridge");
        vm.prank(safe);
        s1.proposeBridge(next);

        vm.expectRevert(IDRP.NotAdmin.selector);
        vm.prank(attacker);
        s1.clearBridge();

        uint256 blockBefore = block.number;
        vm.expectEmit(address(s1));
        emit IDRP.BridgeCleared(current, next);
        vm.prank(safe);
        s1.clearBridge();
        assertEq(block.number, blockBefore);
        assertEq(s1.bridge(), address(0));
        assertEq(s1.pendingBridge(), address(0));
        assertEq(s1.pendingBridgeEta(), 0);

        vm.expectRevert(IDRP.NotBridge.selector);
        vm.prank(current);
        s1.bridgeMint(bob, 1);
        vm.expectRevert(IDRP.NotBridge.selector);
        vm.prank(next);
        s1.bridgeMint(bob, 1);
        vm.expectRevert(IDRP.NoPendingBridge.selector);
        vm.prank(safe);
        s1.acceptBridge();
        assertTrue(s1.issuanceDisabled(), "issuance stays off");
    }

    /// bridgeMint and bridgeBurn: the bridge only, not while paused; bridgeMint checks freeze,
    /// sanctions and the supply cap; bridgeBurn burns only the bridge's own balance.
    function test_settings_bridgeMintAndBurn_checks() public {
        IDRP s1 = chains[S1].token;
        address b = chains[S1].oft;
        vm.expectRevert(IDRP.NotBridge.selector);
        vm.prank(attacker);
        s1.bridgeMint(attacker, 1);
        vm.expectRevert(IDRP.NotBridge.selector);
        vm.prank(attacker);
        s1.bridgeBurn(1);
        vm.expectRevert(IDRP.NotBridge.selector);
        vm.prank(chains[HUB].oft);
        chains[HUB].token.bridgeMint(attacker, 1); // the hub has no bridge

        _tap(S1, IDRPController.OperationType.Freeze, bob, 0);
        vm.expectRevert(IDRP.FrozenAccount.selector);
        vm.prank(b);
        s1.bridgeMint(bob, 1);
        _addSanction(S1, eve);
        vm.expectRevert(abi.encodeWithSelector(IDRP.SanctionedRecipient.selector, eve));
        vm.prank(b);
        s1.bridgeMint(eve, 1);
        uint256 cap = s1.totalSupply() + 10;
        vm.prank(safe);
        s1.setMaxSupply(cap);
        vm.expectRevert(bytes("Exceeds max supply"));
        vm.prank(b);
        s1.bridgeMint(carol, 11);
        vm.prank(b);
        s1.bridgeMint(carol, 10);
        assertEq(s1.totalSupply(), cap);

        vm.prank(carol);
        s1.transfer(b, 5);
        vm.prank(b);
        s1.bridgeBurn(5);
        assertEq(s1.totalSupply(), cap - 5);
        assertEq(s1.balanceOf(b), 0);
        vm.expectRevert(); // ERC20InsufficientBalance: only its own balance
        vm.prank(b);
        s1.bridgeBurn(1);

        _tap(S1, IDRPController.OperationType.Pause, address(0), 0);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vm.prank(b);
        s1.bridgeMint(carol, 1);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vm.prank(b);
        s1.bridgeBurn(1);
    }

    /// Mint routes: the admin registers them; mintTo is the Controller's, with mint()'s checks.
    function test_settings_mintRoutes_adminOnly_withMintChecks() public {
        IDRP hub = chains[HUB].token;
        address ctl = address(chains[HUB].controller);
        address route = makeAddr("route");
        vm.expectRevert(IDRP.NotAdmin.selector);
        vm.prank(attacker);
        hub.setMintRoute(route, true);
        vm.expectRevert(IDRP.InvalidMintRoute.selector);
        vm.prank(safe);
        hub.setMintRoute(address(0), true);
        vm.expectEmit(address(hub));
        emit IDRP.MintRouteUpdated(route, true);
        vm.prank(safe);
        hub.setMintRoute(route, true);
        assertTrue(hub.isMintRoute(route));

        vm.expectRevert(IDRP.NotController.selector);
        vm.prank(attacker);
        hub.mintTo(route, 1);
        vm.expectRevert(abi.encodeWithSelector(IDRP.NotMintRoute.selector, attacker));
        vm.prank(ctl);
        hub.mintTo(attacker, 1);

        _tap(HUB, IDRPController.OperationType.Freeze, route, 0);
        vm.expectRevert(IDRP.FrozenAccount.selector);
        vm.prank(ctl);
        hub.mintTo(route, 1);
        _tap(HUB, IDRPController.OperationType.Unfreeze, route, 0);

        uint256 cap = hub.totalSupply() + 10;
        vm.prank(safe);
        hub.setMaxSupply(cap);
        vm.expectRevert(bytes("Exceeds max supply"));
        vm.prank(ctl);
        hub.mintTo(route, 11);
        vm.prank(ctl);
        hub.mintTo(route, 10);
        assertEq(hub.balanceOf(route), 10);

        _tap(HUB, IDRPController.OperationType.Pause, address(0), 0);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        vm.prank(ctl);
        hub.mintTo(route, 1);
    }
}
