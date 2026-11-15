// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Can a message the hub never sent reach a spoke receiver WITHOUT anyone stealing a key?
// LayerZero's endpoint owner can change the DEFAULT receive library and the DEFAULT verifier set
// (MessageLibManager.setDefaultReceiveLibrary, UlnBase.setDefaultUlnConfigs). An app left on
// defaults follows them; an app that pinned its own library and verifier set does not. With the
// receiver brakes-only, such a message can freeze or pause, never release.
// Run with:
//   forge test --match-test test_forge -vv

import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {ILayerZeroEndpointV2, Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IMessageLib, MessageLibType} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLib.sol";
import {SetConfigParam} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {Packet} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ISendLib.sol";
import {PacketV1Codec} from "@layerzerolabs/lz-evm-protocol-v2/contracts/messagelib/libs/PacketV1Codec.sol";
import {UlnConfig, SetDefaultUlnConfigParam} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {HubComplianceRelay} from "../src/HubComplianceRelay.sol";
import {SpokeComplianceReceiver} from "../src/SpokeComplianceReceiver.sol";
import {CutoverMesh} from "./CutoverMesh.sol";

interface IReceiveUln {
    function verify(bytes calldata header, bytes32 payloadHash, uint64 confirmations) external;
    function commitVerification(bytes calldata header, bytes32 payloadHash) external;
    function setDefaultUlnConfigs(SetDefaultUlnConfigParam[] calldata params) external;
    function getConfig(uint32 eid, address oapp, uint32 configType) external view returns (bytes memory);
}

/// A receive library that verifies whatever it is told. Registered and made default by the
/// endpoint owner, it stands in for "LayerZero's default library changed".
contract RogueReceiveLib is IMessageLib {
    function forge(address endpoint, Origin calldata origin, address receiver, bytes32 payloadHash) external {
        ILayerZeroEndpointV2(endpoint).verify(origin, receiver, payloadHash);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IMessageLib).interfaceId || id == type(IERC165).interfaceId;
    }

    function setConfig(address, SetConfigParam[] calldata) external {}

    function getConfig(uint32, address, uint32) external pure returns (bytes memory) {
        return "";
    }

    function isSupportedEid(uint32) external pure returns (bool) {
        return true;
    }

    function version() external pure returns (uint64, uint8, uint8) {
        return (9, 0, 2);
    }

    function messageLibType() external pure returns (MessageLibType) {
        return MessageLibType.Receive;
    }
}

contract ForgeRoutes is CutoverMesh {
    using PacketV1Codec for bytes;
    using OptionsBuilder for bytes;

    uint8 internal constant FREEZE = 2;
    uint8 internal constant UNFREEZE = 3;
    uint8 internal constant PAUSE = 4;
    uint32 internal constant CONFIG_TYPE_ULN = 2;
    uint8 internal constant NIL_DVN_COUNT = type(uint8).max;

    HubComplianceRelay internal relay;
    SpokeComplianceReceiver internal rcv;
    address internal rogueDvn = makeAddr("rogueDvn");

    function setUp() public override {
        super.setUp();
        relay = new HubComplianceRelay(
            endpoints[HUB],
            safe,
            address(chains[HUB].token),
            OptionsBuilder.newOptions().addExecutorLzReceiveOption(LZ_RECEIVE_GAS, 0)
        );
    }

    function _connect() internal {
        rcv = new SpokeComplianceReceiver(endpoints[S1], safe, address(chains[S1].controller));
        vm.startPrank(safe);
        rcv.setPeer(HUB, addressToBytes32(address(relay)));
        relay.setPeer(S1, addressToBytes32(address(rcv)));
        chains[S1].controller.setRemoteReceiver(address(rcv));
        vm.stopPrank();
    }

    function _endpoint() internal view returns (ILayerZeroEndpointV2) {
        return ILayerZeroEndpointV2(endpoints[S1]);
    }

    function _uln() internal view returns (address lib) {
        (lib,) = _endpoint().getReceiveLibrary(address(rcv), HUB);
    }

    /// Our own setting, by our delegate (the receiver's owner): the library and verifier set that are
    /// in force today, written explicitly so a change of LayerZero's defaults does not reach us.
    function _pin() internal {
        address uln = _uln();
        UlnConfig memory cfg = abi.decode(IReceiveUln(uln).getConfig(HUB, address(rcv), CONFIG_TYPE_ULN), (UlnConfig));
        cfg.optionalDVNCount = NIL_DVN_COUNT;
        cfg.optionalDVNThreshold = 0;
        cfg.optionalDVNs = new address[](0);
        SetConfigParam[] memory p = new SetConfigParam[](1);
        p[0] = SetConfigParam(HUB, CONFIG_TYPE_ULN, abi.encode(cfg));
        vm.startPrank(safe);
        _endpoint().setReceiveLibrary(address(rcv), HUB, uln, 0);
        _endpoint().setConfig(address(rcv), uln, p);
        vm.stopPrank();
    }

    /// LayerZero's endpoint owner replaces the DEFAULT verifier set for messages from the hub with
    /// one verifier it chose. No key of ours is involved.
    function _lzChangesDefaultVerifiers() internal {
        address uln = _uln();
        address[] memory req = new address[](1);
        req[0] = rogueDvn;
        SetDefaultUlnConfigParam[] memory p = new SetDefaultUlnConfigParam[](1);
        p[0] = SetDefaultUlnConfigParam(HUB, UlnConfig(1, 1, 0, 0, req, new address[](0)));
        vm.prank(Ownable(uln).owner());
        IReceiveUln(uln).setDefaultUlnConfigs(p);
    }

    /// LayerZero's endpoint owner registers a new library and makes it the DEFAULT for messages from
    /// the hub, with no grace period.
    function _lzChangesDefaultLibrary() internal returns (RogueReceiveLib lib) {
        lib = new RogueReceiveLib();
        address owner = Ownable(endpoints[S1]).owner();
        vm.startPrank(owner);
        (bool ok,) = endpoints[S1].call(abi.encodeWithSignature("registerLibrary(address)", address(lib)));
        require(ok, "register");
        (ok,) = endpoints[S1].call(
            abi.encodeWithSignature("setDefaultReceiveLibrary(uint32,address,uint256)", HUB, address(lib), 0)
        );
        require(ok, "set default");
        vm.stopPrank();
    }

    /// A packet the hub never sent: "from" the real relay, to our receiver, with the next nonce.
    function _forged(uint8 op, address subject) internal view returns (Packet memory pkt) {
        uint64 nonce = _endpoint().inboundNonce(address(rcv), HUB, addressToBytes32(address(relay))) + 1;
        pkt = Packet(nonce, HUB, address(relay), S1, addressToBytes32(address(rcv)), keccak256("forged"), abi.encode(op, subject, uint64(999)));
    }

    function _payloadHash(Packet memory pkt) internal pure returns (bytes32) {
        return keccak256(PacketV1Codec.encodePayload(pkt));
    }

    function _origin(Packet memory pkt) internal pure returns (Origin memory) {
        return Origin(pkt.srcEid, bytes32(uint256(uint160(pkt.sender))), pkt.nonce);
    }

    /// Route 1: the rogue verifier attests, anyone commits, anyone executes.
    function _forgeViaVerifiers(Packet memory pkt) internal {
        bytes memory header = PacketV1Codec.encodePacketHeader(pkt);
        IReceiveUln uln = IReceiveUln(_uln()); // look up before pranking: an external call uses up the prank
        bytes32 h = _payloadHash(pkt);
        vm.prank(rogueDvn);
        uln.verify(header, h, 1);
        vm.prank(anyone);
        uln.commitVerification(header, h);
        _executeForged(pkt);
    }

    /// Route 2: the rogue library writes the payload hash into the endpoint, anyone executes.
    function _forgeViaLibrary(RogueReceiveLib lib, Packet memory pkt) internal {
        lib.forge(endpoints[S1], _origin(pkt), address(rcv), _payloadHash(pkt));
        _executeForged(pkt);
    }

    function _executeForged(Packet memory pkt) internal {
        vm.prank(anyone);
        _endpoint().lzReceive(_origin(pkt), address(rcv), pkt.guid, pkt.message, "");
    }

    // ── left on LayerZero's defaults: a change of defaults delivers a message the hub never sent ──
    // Brakes only, so what it can do is freeze or pause; a forged release is delivered and ignored.

    function test_forge_onDefaults_lzVerifierChange_deliversAForgedFreeze() public {
        _connect();
        _tap(S1, IDRPController.OperationType.Freeze, carol, 0);
        _lzChangesDefaultVerifiers();
        _forgeViaVerifiers(_forged(FREEZE, bob));
        assertTrue(chains[S1].token.frozen(bob), "frozen by a message the hub never sent; no key of ours used");
        _forgeViaVerifiers(_forged(UNFREEZE, carol));
        assertTrue(chains[S1].token.frozen(carol), "a forged release is delivered but ignored");
    }

    function test_forge_onDefaults_lzLibraryChange_deliversAForgedFreeze() public {
        _connect();
        _tap(S1, IDRPController.OperationType.Freeze, carol, 0);
        RogueReceiveLib lib = _lzChangesDefaultLibrary();
        _forgeViaLibrary(lib, _forged(FREEZE, bob));
        assertTrue(chains[S1].token.frozen(bob), "frozen through a new default library");
        _forgeViaLibrary(lib, _forged(UNFREEZE, carol));
        assertTrue(chains[S1].token.frozen(carol), "a forged release is delivered but ignored");
    }

    // ── pinned: our own library and verifier set; LayerZero's default changes do not reach us ──

    function test_forge_pinned_lzVerifierChange_isRefused() public {
        _connect();
        _pin();
        _lzChangesDefaultVerifiers();
        Packet memory pkt = _forged(FREEZE, bob);
        bytes memory header = PacketV1Codec.encodePacketHeader(pkt);
        IReceiveUln uln = IReceiveUln(_uln());
        bytes32 h = _payloadHash(pkt);
        vm.prank(rogueDvn);
        uln.verify(header, h, 1);
        vm.prank(anyone);
        vm.expectRevert(bytes4(keccak256("LZ_ULN_Verifying()"))); // our pinned verifier never attested it
        uln.commitVerification(header, h);
        assertFalse(chains[S1].token.frozen(bob), "not frozen");
    }

    function test_forge_pinned_lzLibraryChange_isRefused() public {
        _connect();
        _pin();
        RogueReceiveLib lib = _lzChangesDefaultLibrary();
        Packet memory pkt = _forged(FREEZE, bob);
        Origin memory o = _origin(pkt);
        bytes32 h = _payloadHash(pkt);
        address ep = endpoints[S1];
        address r = address(rcv);
        vm.expectRevert(bytes4(keccak256("LZ_InvalidReceiveLibrary()"))); // pinned to its own library
        lib.forge(ep, o, r, h);
        assertFalse(chains[S1].token.frozen(bob), "not frozen");
    }

    /// Pinning does not break the genuine path: a real hub freeze still arrives.
    function test_forge_pinned_genuineHubFreezeStillArrives() public {
        _connect();
        _pin();
        _tap(HUB, IDRPController.OperationType.Freeze, carol, 0);
        uint32[] memory dst = new uint32[](1);
        dst[0] = S1;
        uint256 fee = relay.quote(FREEZE, carol, dst);
        vm.deal(anyone, 1 ether);
        vm.prank(anyone);
        relay.relay{value: fee}(FREEZE, carol, dst);
        verifyPackets(S1, addressToBytes32(address(rcv)));
        assertTrue(chains[S1].token.frozen(carol), "the genuine freeze arrived");
    }

    // ── even on defaults: a forged message can only stop things ──

    function test_forge_onDefaults_forgedReleaseIgnored_forgedPauseUndoneLocally() public {
        _connect();
        _tap(S1, IDRPController.OperationType.Freeze, carol, 0);
        _lzChangesDefaultVerifiers();
        _forgeViaVerifiers(_forged(UNFREEZE, carol));
        assertTrue(chains[S1].token.frozen(carol), "a forged release is ignored");

        _forgeViaVerifiers(_forged(PAUSE, address(0)));
        assertTrue(chains[S1].token.paused(), "a forged pause stops spoke 1");
        _unpause(S1); // spoke 1's own quorum restarts it
        assertFalse(chains[S1].token.paused());
    }
}
