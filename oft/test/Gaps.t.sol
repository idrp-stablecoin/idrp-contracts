// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Gaps around the bridge: admin powers of the adapters, credit redirect, shared rate-limit
// capacity, operations signed before the cutover, monitoring, platform attribution, stuck-message
// handling, fees, and token-side brakes. Run with:
//   forge test --match-test test_gap -vv

import {Vm} from "forge-std/Vm.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {PausableUpgradeable} from "@openzeppelin/contracts-upgradeable/utils/PausableUpgradeable.sol";
import {ProxyAdmin} from "@openzeppelin/contracts/proxy/transparent/ProxyAdmin.sol";
import {ITransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {OFTLockUnlock} from "@layerzerolabs/console-oft-evm-contracts/contracts/OFTLockUnlock.sol";
import {IRateLimiter} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {ICreditRedirect} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Errors} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/Errors.sol";
import {MessagingFee, MessagingReceipt} from "@layerzerolabs/oft-evm/contracts/OFTCore.sol";
import {IOFT, SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {IDRP} from "idrp/IDRP.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {ComplianceAllowlist} from "./helpers/ComplianceAllowlist.sol";
import {LocalMesh, IStablecoinOFTAdmin} from "./LocalMesh.sol";
import {CutoverMesh} from "./CutoverMesh.sol";

interface IStablecoinOFTMoreAdmin {
    function revokeRole(bytes32 role, address account) external;
    function setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig calldata config) external;
    function setRateLimitGlobalConfig(IRateLimiter.RateLimitGlobalConfig memory config) external;
    function setRateLimitAddressExemptions(IRateLimiter.SetRateLimitAddressExemptionParam[] calldata params)
        external;
    function setDefaultFeeBps(uint16 feeBps) external;
    function FEE_CONFIG_MANAGER_ROLE() external view returns (bytes32);
    function setDelegate(address delegate) external;
}

interface IEndpointAdmin {
    function delegates(address oapp) external view returns (address);
    function clear(address oapp, Origin calldata origin, bytes32 guid, bytes calldata message) external;
}

/// Allowlist that refuses everyone (a compromised admin's credit-redirect config).
contract DenyAll {
    function isAllowlisted(address) external pure returns (bool) {
        return false;
    }
}

/// What a malicious adapter implementation could do once installed behind the adapter's proxy.
contract Drainer {
    function sweep(IERC20 token, address to) external {
        token.transfer(to, token.balanceOf(address(this)));
    }

    function pull(IERC20 token, address from, address to) external {
        token.transferFrom(from, to, token.balanceOf(from));
    }
}

contract Gaps is CutoverMesh {
    bytes32 internal constant ERC1967_ADMIN_SLOT = 0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103;

    function _more(uint32 eid) internal view returns (IStablecoinOFTMoreAdmin) {
        return IStablecoinOFTMoreAdmin(chains[eid].oft);
    }

    function _upgradeAdapter(uint32 eid, address newImpl) internal {
        address proxy = chains[eid].oft;
        ProxyAdmin admin = ProxyAdmin(address(uint160(uint256(vm.load(proxy, ERC1967_ADMIN_SLOT)))));
        vm.prank(safe); // the ProxyAdmin owner
        admin.upgradeAndCall(ITransparentUpgradeableProxy(proxy), newImpl, "");
    }

    // ── 1. adapter admin powers ──────────────────────────────────────────────────

    /// The inbound limit does NOT cap a compromised adapter admin: DEFAULT_ADMIN_ROLE can grant
    /// itself the rate-limiter role and switch limits off. It caps only a compromise that cannot
    /// change limits (e.g. forged messages through a verifier or a peer the admin didn't approve).
    function test_gap_adapterAdmin_canLiftTheInboundCap() public {
        _limit(S1, HUB, DEFAULT_LIMIT, 10_000e6);
        bytes32 limiterRole = IStablecoinOFTAdmin(chains[S1].oft).RATE_LIMITER_MANAGER_ROLE();
        vm.prank(safe);
        _more(S1).revokeRole(limiterRole, safe); // roles separated: the admin no longer manages limits

        OFTLockUnlock box = _fakeBox(HUB, S1);
        vm.startPrank(safe); // from here on, `safe` is the compromised admin key
        IStablecoinOFTAdmin(chains[S1].oft).setPeer(HUB, addressToBytes32(address(box)));
        IStablecoinOFTAdmin(chains[S1].oft).grantRole(limiterRole, safe);
        _more(S1).setRateLimitGlobalConfig(IRateLimiter.RateLimitGlobalConfig(false, true));
        vm.stopPrank();

        _forge(HUB, box, S1, 50_000e6);
        _deliver(S1);
        assertEq(_bal(S1, attacker), 50_000e6, "5x the inbound limit, minted unbacked");
        assertEq(_spokeSupply() - _lockbox(), 50_000e6);
    }

    /// The adapter admin is also its LayerZero endpoint delegate (verifier and library config),
    /// and the two cannot be split.
    function test_gap_adapterAdmin_isAlsoTheEndpointDelegate() public {
        uint32[3] memory eids = [HUB, S1, S2];
        for (uint256 i; i < eids.length; i++) {
            assertEq(IEndpointAdmin(endpoints[eids[i]]).delegates(chains[eids[i]].oft), safe);
        }
        vm.prank(safe);
        vm.expectRevert(bytes4(keccak256("CannotDirectlySetDelegate()")));
        _more(S1).setDelegate(makeAddr("verifierOps"));

        // The two-step admin handover has no delay: begin and accept in the same block, and the
        // delegate moves with it. A delay has to come from a timelock in front of the admin.
        address newAdmin = makeAddr("newAdmin");
        vm.prank(safe);
        IAdmin2Step(chains[S1].oft).beginDefaultAdminTransfer(newAdmin);
        vm.prank(newAdmin);
        IAdmin2Step(chains[S1].oft).acceptDefaultAdminTransfer();
        assertEq(IEndpointAdmin(endpoints[S1]).delegates(chains[S1].oft), newAdmin, "delegate moved, same block");
    }

    /// Whoever owns an adapter's ProxyAdmin can replace its code: drain the hub lockbox (every
    /// spoke becomes unbacked) and pull any balance a user approved to the adapter.
    function test_gap_proxyAdmin_canDrainTheLockboxAndApprovals() public {
        address hubToken = address(chains[HUB].token);
        uint256 locked = _lockbox();
        uint256 aliceBalance = _bal(HUB, alice); // alice gave the lockbox an unlimited approval

        _upgradeAdapter(HUB, address(new Drainer()));
        Drainer(chains[HUB].oft).sweep(IERC20(hubToken), attacker);
        Drainer(chains[HUB].oft).pull(IERC20(hubToken), alice, attacker);

        assertEq(_bal(HUB, attacker), locked + aliceBalance);
        assertEq(_lockbox(), 0);
        assertEq(_spokeSupply(), SPOKE1_NATIVE + SPOKE2_NATIVE, "every spoke token now unbacked");
    }

    /// A quorum Freeze of the lockbox protects the locked backing from a malicious adapter
    /// upgrade, but not the users' approvals: the adapter is only the spender there.
    function test_gap_quorumFreezeOfLockbox_protectsBackingNotApprovals() public {
        address hubToken = address(chains[HUB].token);
        uint256 locked = _lockbox();
        uint256 aliceBalance = _bal(HUB, alice);
        _tap(HUB, IDRPController.OperationType.Freeze, chains[HUB].oft, 0);

        _upgradeAdapter(HUB, address(new Drainer()));
        vm.expectRevert(abi.encodeWithSelector(IDRP.FrozenAccount.selector));
        Drainer(chains[HUB].oft).sweep(IERC20(hubToken), attacker);
        Drainer(chains[HUB].oft).pull(IERC20(hubToken), alice, attacker);

        assertEq(_lockbox(), locked, "backing intact");
        assertEq(_bal(HUB, attacker), aliceBalance, "approved balance still pulled");
    }

    // ── 2. credit redirect ───────────────────────────────────────────────────────

    /// Credit redirect sends any credit whose recipient isn't allowlisted to an escrow. Set by a
    /// compromised admin, it diverts real hub unlocks; the invariant still holds, so backing
    /// monitoring alone does not see it.
    function test_gap_creditRedirect_canDivertRealUnlocks() public {
        address denyAll = address(new DenyAll()); // deployed first: `new` would consume the prank
        vm.prank(safe);
        _more(HUB).setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig(denyAll, attacker));
        _send(S1, carol, HUB, carol, 500e6);
        _deliver(HUB);
        assertEq(_bal(HUB, carol), 0);
        assertEq(_bal(HUB, attacker), 500e6, "real IDRP diverted");
        _assertBacked();
    }

    /// The same feature used on purpose: an allowlist that mirrors the token's freeze and
    /// sanctions rules, with each chain's Controller as the escrow. Blocked deliveries land in
    /// the escrow instead of waiting forever, and clean recipients are unaffected.
    function test_gap_creditRedirect_asComplianceEscrow_noStuckMessages() public {
        address hubEscrow = address(chains[HUB].controller);
        address s1Escrow = address(chains[S1].controller);
        vm.startPrank(safe);
        _more(HUB).setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(new ComplianceAllowlist(address(chains[HUB].token))), hubEscrow)
        );
        _more(S1).setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(address(new ComplianceAllowlist(address(chains[S1].token))), s1Escrow)
        );
        vm.stopPrank();

        _addSanction(HUB, carol);
        _send(S1, carol, HUB, carol, 500e6);
        _deliver(HUB); // no revert, nothing pending
        assertEq(_bal(HUB, hubEscrow), 500e6);

        _tap(S1, IDRPController.OperationType.Freeze, bob, 0);
        _send(HUB, alice, S1, bob, 1_000e6);
        _deliver(S1);
        assertEq(_bal(S1, bob), 0);
        assertEq(_bal(S1, s1Escrow), 1_000e6);

        _send(HUB, alice, S1, eve, 100e6);
        _deliver(S1);
        assertEq(_bal(S1, eve), 100e6, "clean recipients unaffected");
        _assertBacked();
    }

    // ── 3. rate limits are shared capacity ───────────────────────────────────────

    /// One large transfer can use up a pathway's window and block the platform's on-ramps.
    /// An address exemption helps on the source side only: on the destination the inbound limit
    /// is checked against the recipient, not against who sent it.
    function test_gap_rateLimitCapacity_isShared_exemptionIsPerSide() public {
        IRateLimiter.SetRateLimitConfigParam[] memory p = _limitParams(S1, 10_000e6, DEFAULT_LIMIT);
        p[0].config.addressExemptionEnabled = true;
        vm.prank(safe);
        IStablecoinOFTAdmin(chains[HUB].oft).setRateLimitConfigs(p);
        p = _limitParams(HUB, DEFAULT_LIMIT, 10_000e6);
        p[0].config.addressExemptionEnabled = true;
        vm.prank(safe);
        IStablecoinOFTAdmin(chains[S1].oft).setRateLimitConfigs(p);

        _send(HUB, alice, S1, bob, 10_000e6); // a whale uses the whole window, both sides
        _deliver(S1);

        _tap(HUB, IDRPController.OperationType.Mint, address(0), 2_000e6); // an on-ramp for eve
        _approveAdapter(HUB, depository);
        vm.expectRevert(abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 0, 2_000e6));
        this.sendExternal(HUB, depository, S1, eve, 2_000e6);

        IRateLimiter.SetRateLimitAddressExemptionParam[] memory ex = new IRateLimiter.SetRateLimitAddressExemptionParam[](1);
        ex[0] = IRateLimiter.SetRateLimitAddressExemptionParam(depository, true);
        vm.prank(safe);
        _more(HUB).setRateLimitAddressExemptions(ex);
        _send(HUB, depository, S1, eve, 2_000e6); // the source side now passes
        bytes memory packet = _verifyOnly(S1);
        _executeReverts(packet, abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 0, 2_000e6));
    }

    // ── 4. monitoring and accounting ─────────────────────────────────────────────

    /// The invariant is an inequality while value is in flight, in both directions:
    /// lockbox >= spoke supply. Only "spoke supply > lockbox" means unbacked.
    function test_gap_invariant_lockboxNeverBelowSpokeSupplyInFlight() public {
        _send(HUB, alice, S1, bob, 1_000e6);
        assertEq(_lockbox() - _spokeSupply(), 1_000e6, "locked on the hub, not yet minted");
        _deliver(S1);
        _assertBacked();

        _send(S1, carol, HUB, carol, 500e6);
        assertEq(_lockbox() - _spokeSupply(), 500e6, "burned on the spoke, not yet unlocked");
        _deliver(HUB);
        _assertBacked();
    }

    /// Bridge fees keep the invariant: the fee goes to the fee address and only the net amount
    /// is locked or burned.
    function test_gap_bridgeFee_keepsTheInvariant() public {
        vm.startPrank(safe);
        for (uint256 i; i < 2; i++) {
            uint32 eid = i == 0 ? HUB : S1;
            IStablecoinOFTAdmin(chains[eid].oft).grantRole(_more(eid).FEE_CONFIG_MANAGER_ROLE(), safe);
            _more(eid).setDefaultFeeBps(10); // 0.1%
        }
        vm.stopPrank();

        _sendMin(HUB, alice, S1, bob, 10_000e6, 9_990e6);
        _deliver(S1);
        assertEq(_bal(S1, bob), 9_990e6);
        assertEq(_bal(HUB, feeDeposit), 10e6);
        _assertBacked();

        _approveAdapter(S1, bob);
        _sendMin(S1, bob, HUB, bob, 5_000e6, 4_995e6);
        _deliver(HUB);
        assertEq(_bal(HUB, bob), 4_995e6);
        assertEq(_bal(S1, feeDeposit), 5e6, "the spoke fee stays spoke supply, still backed");
        _assertBacked();
    }

    // ── 5. the platform ──────────────────────────────────────────────────────────

    /// Off-ramp from a spoke: on the hub the Controller receives IDRP from the lockbox, not from
    /// the user. The user is only on the spoke's OFTSent event; the GUID joins the two.
    function test_gap_offRampAttribution_hubSeesTheLockboxNotTheUser() public {
        address ctl = address(chains[HUB].controller);
        vm.recordLogs();
        MessagingReceipt memory r = _send(S1, carol, HUB, ctl, 1_000e6);
        _deliver(HUB);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        bytes32 transferSig = keccak256("Transfer(address,address,uint256)");
        bytes32 sentSig = keccak256("OFTSent(bytes32,uint32,address,uint256,uint256)");
        bytes32 receivedSig = keccak256("OFTReceived(bytes32,uint32,address,uint256)");
        address hubFrom;
        address spokeSender;
        bytes32 receivedGuid;
        for (uint256 i; i < logs.length; i++) {
            Vm.Log memory l = logs[i];
            if (l.emitter == address(chains[HUB].token) && l.topics[0] == transferSig && l.topics[2] == bytes32(uint256(uint160(ctl)))) {
                hubFrom = address(uint160(uint256(l.topics[1])));
            } else if (l.emitter == chains[S1].oft && l.topics[0] == sentSig) {
                assertEq(l.topics[1], r.guid);
                spokeSender = address(uint160(uint256(l.topics[2])));
            } else if (l.emitter == chains[HUB].oft && l.topics[0] == receivedSig) {
                receivedGuid = l.topics[1];
            }
        }
        assertEq(hubFrom, chains[HUB].oft, "hub Transfer comes from the lockbox");
        assertEq(spokeSender, carol, "the user appears only on the spoke");
        assertEq(receivedGuid, r.guid, "GUID links the two");
    }

    // ── 6. stuck messages ────────────────────────────────────────────────────────

    /// The delegate can clear a stuck message. The value then stays burned on the spoke and
    /// locked on the hub for good: over-backed, but the user is out of pocket until refunded.
    function test_gap_delegateClear_dropsAStuckMessage() public {
        _addSanction(HUB, carol);
        _send(S1, carol, HUB, carol, 500e6);
        bytes memory packet = _verifyOnly(HUB);
        _executeReverts(packet, abi.encodeWithSelector(IDRP.SanctionedRecipient.selector, carol));

        (Origin memory origin, address receiver, bytes32 guid, bytes memory message,) = this.decodePacket(packet);
        vm.prank(safe); // adapter admin == endpoint delegate
        IEndpointAdmin(endpoints[HUB]).clear(receiver, origin, guid, message);

        vm.expectPartialRevert(Errors.LZ_PayloadHashNotFound.selector);
        vm.prank(anyone);
        IEndpointAdmin2(endpoints[HUB]).lzReceive{gas: LZ_RECEIVE_GAS}(origin, receiver, guid, message, "");
        assertEq(_lockbox() - _spokeSupply(), 500e6, "burned on the spoke, locked on the hub for good");
    }

    // ── 7. brakes ────────────────────────────────────────────────────────────────

    /// Pausing the hub token (quorum Pause) stops hub legs only. Spoke-to-spoke transfers keep
    /// flowing, so a mesh-wide stop needs spoke-side brakes too.
    function test_gap_hubPause_doesNotStopSpokeToSpoke() public {
        _tap(HUB, IDRPController.OperationType.Pause, address(0), 0);
        vm.expectRevert(PausableUpgradeable.EnforcedPause.selector);
        this.sendExternal(HUB, alice, S1, bob, 100e6);

        _send(S1, carol, HUB, carol, 100e6);
        bytes memory packet = _verifyOnly(HUB);
        _executeReverts(packet, abi.encodeWithSelector(PausableUpgradeable.EnforcedPause.selector));

        _send(S1, carol, S2, eve, 300e6);
        _deliver(S2);
        assertEq(_bal(S2, eve), 300e6, "spoke to spoke unaffected");
    }

    /// The token admin clearing a spoke's bridge stops that spoke both ways at once, without
    /// touching the adapter (so it works even if the adapter admin is compromised). Turning the
    /// bridge back on goes through the token's bridge delay; the waiting delivery then lands.
    function test_gap_tokenSideBrake_clearingTheBridgeHaltsTheSpoke() public {
        IDRP s1Token = chains[S1].token;
        vm.prank(safe);
        s1Token.clearBridge();

        _send(HUB, alice, S1, bob, 1_000e6);
        bytes memory packet = _verifyOnly(S1);
        _executeReverts(packet, abi.encodeWithSelector(IDRP.NotBridge.selector));
        vm.expectRevert(abi.encodeWithSelector(IDRP.NotBridge.selector));
        this.sendExternal(S1, carol, HUB, carol, 100e6);

        _rebridge(S1, chains[S1].oft); // propose, wait UPGRADE_DELAY, accept
        _execute(packet);
        assertEq(_bal(S1, bob), 1_000e6);
        _assertBacked();
    }

    /// A zero-amount send is refused by the token (zero-value transfers revert), so the bridge
    /// cannot carry a message without moving IDRP.
    function test_gap_zeroAmountSend_isRefusedByTheToken() public {
        SendParam memory p = _param(S1, bob, 0);
        IOFT hub = IOFT(chains[HUB].oft);
        MessagingFee memory fee = hub.quoteSend(p, false);
        vm.expectRevert(bytes("Transfer amount must be greater than zero"));
        vm.prank(alice);
        hub.send{value: fee.nativeFee}(p, fee, alice);
    }

    // ── 8. exposure ──────────────────────────────────────────────────────────────

    /// Worst-case forged minting is the sum of a chain's inbound limits over ALL its pathways,
    /// not one limit. In a full mesh each spoke has one inbound pathway per other chain.
    function test_gap_exposure_isPerPathway() public {
        _limit(S1, HUB, DEFAULT_LIMIT, 10_000e6);
        _limit(S1, S2, DEFAULT_LIMIT, 10_000e6);
        OFTLockUnlock fromHub = _fakeBox(HUB, S1);
        OFTLockUnlock fromS2 = _fakeBox(S2, S1);
        vm.startPrank(safe);
        IStablecoinOFTAdmin(chains[S1].oft).setPeer(HUB, addressToBytes32(address(fromHub)));
        IStablecoinOFTAdmin(chains[S1].oft).setPeer(S2, addressToBytes32(address(fromS2)));
        vm.stopPrank();

        _forge(HUB, fromHub, S1, 10_000e6);
        _forge(S2, fromS2, S1, 10_000e6);
        _deliver(S1);
        assertEq(_bal(S1, attacker), 20_000e6, "two pathways, two limits");
    }
}

interface IAdmin2Step {
    function beginDefaultAdminTransfer(address newAdmin) external;
    function acceptDefaultAdminTransfer() external;
}

interface IEndpointAdmin2 {
    function lzReceive(Origin calldata origin, address receiver, bytes32 guid, bytes calldata message, bytes calldata extraData)
        external
        payable;
}

/// Operations signed before the cutover stay valid for up to 7 days (MAX_DEADLINE_DURATION).
contract GapsAroundCutover is LocalMesh {
    /// A spoke Mint or Burn signed before the cutover and submitted after it would break the
    /// backing (the backfill only covers the supply that existed at the cutover). With issuance
    /// disabled on the spoke, both are refused by the token.
    function test_gap_presignedSpokeMintAndBurn_refusedAfterCutover() public {
        _preCutoverSupply();
        vm.prank(carol);
        chains[S1].token.transfer(address(chains[S1].controller), 100e6); // a redemption waiting to be burned
        SignedOp memory pendingMint = _signOp(S1, IDRPController.OperationType.Mint, address(0), 1_000e6, 7 days);
        SignedOp memory pendingBurn =
            _signOp(S1, IDRPController.OperationType.Burn, address(chains[S1].controller), 100e6, 7 days);
        _cutover(); // the 48-hour upgrade timelock, then the 48-hour bridge delay
        assertGe(pendingMint.deadline, block.timestamp, "the signatures are still valid");

        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        vm.prank(officer);
        chains[S1].controller.executeOperation(
            pendingMint.op, pendingMint.to, pendingMint.amount, pendingMint.id, pendingMint.deadline, pendingMint.sigs
        );
        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        vm.prank(officer);
        chains[S1].controller.executeOperation(
            pendingBurn.op, pendingBurn.to, pendingBurn.amount, pendingBurn.id, pendingBurn.deadline, pendingBurn.sigs
        );
        _assertBacked();
    }
}
