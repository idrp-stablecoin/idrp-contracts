// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Failure and emergency drills on the hub-and-spoke setup. Run with:
//   forge test --match-test test_drill -vv

import {OFTLockUnlock} from "@layerzerolabs/console-oft-evm-contracts/contracts/OFTLockUnlock.sol";
import {OFTBurnSelfMint} from "@layerzerolabs/console-oft-evm-contracts/contracts/OFTBurnSelfMint.sol";
import {IRateLimiter} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {IPauseByID} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IPauseByID.sol";
import {IDRP} from "idrp/IDRP.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {IStablecoinOFTAdmin} from "./LocalMesh.sol";
import {CutoverMesh} from "./CutoverMesh.sol";

contract Drills is CutoverMesh {
    /// A frozen recipient makes the delivery revert. It stays retryable and goes through after
    /// the quorum unfreezes the account.
    function test_drill_frozenSpokeRecipient_waitsThenRetries() public {
        _tap(S1, IDRPController.OperationType.Freeze, bob, 0);
        _send(HUB, alice, S1, bob, 1_000e6);
        bytes memory packet = _verifyOnly(S1);
        _executeReverts(packet, abi.encodeWithSelector(IDRP.FrozenAccount.selector));

        _tap(S1, IDRPController.OperationType.Unfreeze, bob, 0);
        _execute(packet);
        assertEq(_bal(S1, bob), 1_000e6);
        _assertBacked();
    }

    /// A sanctioned recipient on the hub: the unlock waits; nothing is lost or released.
    function test_drill_sanctionedHubRecipient_waits() public {
        _addSanction(HUB, carol);
        uint256 lockboxBefore = _lockbox();
        _send(S1, carol, HUB, carol, 500e6);
        bytes memory packet = _verifyOnly(HUB);
        _executeReverts(packet, abi.encodeWithSelector(IDRP.SanctionedRecipient.selector, carol));
        assertEq(_lockbox(), lockboxBefore, "nothing released");
        assertEq(_lockbox() - _spokeSupply(), 500e6, "in flight: burned on the spoke, still locked on the hub");
    }

    /// A sanctioned recipient on a spoke: bridgeMint refuses it, the delivery waits.
    function test_drill_sanctionedSpokeRecipient_waits() public {
        _addSanction(S1, bob);
        _send(HUB, alice, S1, bob, 1_000e6);
        bytes memory packet = _verifyOnly(S1);
        _executeReverts(packet, abi.encodeWithSelector(IDRP.SanctionedRecipient.selector, bob));
        assertEq(_bal(S1, bob), 0);
        assertEq(_lockbox() - _spokeSupply(), 1_000e6, "in flight: locked on the hub, not minted");
    }

    /// A failed delivery does not block later messages on the same pathway.
    function test_drill_failedDelivery_doesNotBlockLaterMessages() public {
        _tap(S1, IDRPController.OperationType.Freeze, bob, 0);
        bytes memory first = packets[_send(HUB, alice, S1, bob, 1_000e6).guid]; // nonce 1: will fail
        bytes memory second = packets[_send(HUB, alice, S1, eve, 700e6).guid]; // nonce 2
        this.validatePacket(first, "");
        this.validatePacket(second, "");

        _executeReverts(first, abi.encodeWithSelector(IDRP.FrozenAccount.selector));
        _execute(second);
        assertEq(_bal(S1, eve), 700e6, "later message delivered");
        assertEq(_bal(S1, bob), 0, "the failed one is still pending");

        _tap(S1, IDRPController.OperationType.Unfreeze, bob, 0);
        _execute(first); // retried after the later one, out of order
        assertEq(_bal(S1, bob), 1_000e6);
        _assertBacked();
    }

    /// Inbound limit 0 is an instant inbound brake. Messages wait and resume after reopening.
    function test_drill_inboundLimitZero_isABrake() public {
        _limit(S1, HUB, DEFAULT_LIMIT, 0);
        _send(HUB, alice, S1, bob, 1_000e6);
        bytes memory packet = _verifyOnly(S1);
        _executeReverts(packet, abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 0, 1_000e6));

        _limit(S1, HUB, DEFAULT_LIMIT, DEFAULT_LIMIT);
        _execute(packet);
        assertEq(_bal(S1, bob), 1_000e6);
        _assertBacked();
    }

    /// The adapter's own pause stops sends only. Deliveries already in flight still execute.
    function test_drill_adapterPause_blocksSendsOnly() public {
        vm.prank(safe);
        IStablecoinOFTAdmin(chains[S1].oft).setDefaultPaused(true);
        vm.expectRevert(abi.encodeWithSelector(IPauseByID.Paused.selector, uint256(HUB)));
        this.sendExternal(S1, carol, HUB, carol, 100e6);

        _send(HUB, alice, S1, bob, 1_000e6);
        _deliver(S1);
        assertEq(_bal(S1, bob), 1_000e6, "inbound still delivered while paused");
    }

    /// The existing quorum Freeze, applied to the hub lockbox, halts the hub in both directions.
    function test_drill_quorumFreezeOfLockbox_haltsTheHub() public {
        address box = chains[HUB].oft;
        _tap(HUB, IDRPController.OperationType.Freeze, box, 0);

        vm.expectRevert(abi.encodeWithSelector(IDRP.FrozenAccount.selector));
        this.sendExternal(HUB, alice, S1, bob, 1_000e6); // lock: transfer into a frozen lockbox

        _send(S1, carol, HUB, carol, 500e6);
        bytes memory packet = _verifyOnly(HUB);
        _executeReverts(packet, abi.encodeWithSelector(IDRP.FrozenAccount.selector)); // unlock: out of it

        _tap(HUB, IDRPController.OperationType.Unfreeze, box, 0);
        _execute(packet);
        assertEq(_bal(HUB, carol), 500e6);
        _assertBacked();
    }

    /// A freshly deployed adapter moves nothing until rate limits are configured (fails closed).
    function test_drill_failClosed_withoutRateLimits() public {
        OFTBurnSelfMint fresh = new OFTBurnSelfMint(
            address(chains[S2].token),
            address(chains[S2].token),
            endpoints[S2],
            bytes4(keccak256("bridgeBurn(uint256)")),
            bytes4(keccak256("bridgeMint(address,uint256)")),
            0
        );
        OFTBurnSelfMint oft = OFTBurnSelfMint(_proxy(address(fresh), abi.encodeCall(fresh.initialize, (safe, feeDeposit))));
        vm.prank(safe);
        oft.setPeer(HUB, addressToBytes32(chains[HUB].oft));
        _rebridge(S2, address(oft)); // propose, wait the delay, accept
        chains[S2].oft = address(oft); // route _send through the fresh adapter
        _approveAdapter(S2, dave);
        vm.expectRevert(abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 0, 10e6));
        this.sendExternal(S2, dave, HUB, dave, 10e6);
    }

    /// Native issuance is off on spokes: a quorum Mint there is refused, so the spoke stays backed.
    function test_drill_nativeSpokeMint_isRefused() public {
        SignedOp memory op = _signOp(S1, IDRPController.OperationType.Mint, address(0), 1_000e6, 1 hours);
        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        vm.prank(officer);
        chains[S1].controller.executeOperation(op.op, op.to, op.amount, op.id, op.deadline, op.sigs);
        _assertBacked();
    }

    /// A compromised OFT admin points spoke 1's hub peer at an attacker's contract. The inbound
    /// limit is what caps the unbacked minting; the backing gap makes it visible.
    function test_drill_compromisedPeer_cappedByInboundLimit() public {
        _limit(S1, HUB, DEFAULT_LIMIT, 10_000e6); // spoke 1 accepts at most 10,000 per window from the hub
        address fakeBox = address(_fakeBox(HUB, S1));
        vm.prank(safe);
        IStablecoinOFTAdmin(chains[S1].oft).setPeer(HUB, addressToBytes32(fakeBox)); // the compromise

        _forge(HUB, OFTLockUnlock(fakeBox), S1, 6_000e6);
        _deliver(S1);
        _forge(HUB, OFTLockUnlock(fakeBox), S1, 6_000e6);
        bytes memory packet = _verifyOnly(S1);
        _executeReverts(packet, abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 4_000e6, 6_000e6));

        assertEq(_bal(S1, attacker), 6_000e6, "damage capped by the inbound limit");
        assertEq(_spokeSupply() - _lockbox(), 6_000e6, "backing gap = forged amount (visible on-chain)");
    }
}
