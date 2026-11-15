// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// The mesh after the cutover, plus attacker helpers. Shared by most test contracts.

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {OFTLockUnlock} from "@layerzerolabs/console-oft-evm-contracts/contracts/OFTLockUnlock.sol";
import {OApp, Origin, MessagingFee} from "@layerzerolabs/oapp-evm/contracts/oapp/OApp.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {IOFT} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {MessagingReceipt} from "@layerzerolabs/oft-evm/contracts/OFTCore.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {BridgeForwarder} from "../src/BridgeForwarder.sol";
import {LocalMesh} from "./LocalMesh.sol";

/// Worthless token an attacker controls (for the forged-message drills).
contract FakeToken is ERC20 {
    constructor() ERC20("Fake", "FAKE") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

/// Sends raw bytes to a peer. Stands in for any forged-message path: a swapped peer, a changed
/// verifier or library setting, or compromised verifiers.
contract RawForger is OApp {
    constructor(address endpoint_, address owner_) OApp(endpoint_, owner_) Ownable(owner_) {}

    function quoteForge(uint32 dstEid, bytes calldata message, bytes calldata options) external view returns (uint256) {
        return _quote(dstEid, message, options, false).nativeFee;
    }

    function forge(uint32 dstEid, bytes calldata message, bytes calldata options) external payable returns (bytes32) {
        return _lzSend(dstEid, message, options, MessagingFee(msg.value, 0), payable(msg.sender)).guid;
    }

    function _lzReceive(Origin calldata, bytes32, bytes calldata, address, bytes calldata) internal pure override {
        revert("send only");
    }
}

abstract contract CutoverMesh is LocalMesh {
    using OptionsBuilder for bytes;

    address internal attacker = makeAddr("attacker");
    address internal director;
    uint256 internal directorPk;
    uint256 private _unpauseCount;

    function setUp() public virtual override {
        super.setUp();
        (director, directorPk) = makeAddrAndKey("director");
        _preCutoverSupply();
        _cutover();
        _approveAdapter(HUB, alice);
        _approveAdapter(S1, carol);
        _approveAdapter(S2, dave);
    }

    function _sig(uint256 pk, bytes32 h) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, h);
        return abi.encodePacked(r, s, v);
    }

    /// Unpause needs officer + manager + director (or manager + director + commissioner). The
    /// Controller also looks up a quorum rule for Unpause first, which the base setup does not set.
    function _prepareUnpause(uint32 eid) internal {
        IDRPController ctl = chains[eid].controller;
        vm.startPrank(safe);
        ctl.grantRole(ctl.DIRECTOR_ROLE(), director);
        try ctl.getQuorumRule(IDRPController.OperationType.Unpause, 0) {}
        catch {
            bytes32[] memory roles = new bytes32[](3);
            (roles[0], roles[1], roles[2]) = (ctl.OFFICER_ROLE(), ctl.MANAGER_ROLE(), ctl.DIRECTOR_ROLE());
            IDRPController.QuorumRule[] memory rules = new IDRPController.QuorumRule[](1);
            rules[0] = IDRPController.QuorumRule({minAmount: 0, maxAmount: type(uint256).max, requiredRoles: roles});
            ctl.setQuorumRules(IDRPController.OperationType.Unpause, rules);
        }
        vm.stopPrank();
    }

    /// A quorum Unpause on one chain, signed by officer, manager and director.
    function _unpause(uint32 eid) internal {
        _prepareUnpause(eid);
        IDRPController ctl = chains[eid].controller;
        string memory id = string.concat(chains[eid].name, "-unpause-", vm.toString(++_unpauseCount));
        uint256 deadline = block.timestamp + 1 hours;
        bytes32 h = ctl.getOperationHash(address(0), uint8(IDRPController.OperationType.Unpause), 0, id, deadline);
        bytes[] memory sigs = new bytes[](3);
        sigs[0] = _sig(officerPk, h);
        sigs[1] = _sig(managerPk, h);
        sigs[2] = _sig(directorPk, h);
        vm.prank(officer);
        ctl.executeOperation(IDRPController.OperationType.Unpause, address(0), 0, id, deadline, sigs);
    }

    /// Replace a spoke's bridge through the token's own two steps: propose, wait, accept.
    function _rebridge(uint32 eid, address newBridge) internal {
        vm.prank(safe);
        chains[eid].token.proposeBridge(newBridge);
        vm.warp(block.timestamp + chains[eid].token.UPGRADE_DELAY());
        vm.prank(safe);
        chains[eid].token.acceptBridge();
    }

    /// A keyless forwarding address on chain `from` that bridges its whole balance to `recipient`
    /// on chain `to`.
    function _forwarder(uint32 from, uint32 to, address recipient) internal returns (BridgeForwarder) {
        return new BridgeForwarder(
            IERC20(address(chains[from].token)),
            IOFT(chains[from].oft),
            to,
            recipient,
            OptionsBuilder.newOptions().addExecutorLzReceiveOption(LZ_RECEIVE_GAS, 0)
        );
    }

    function _forward(BridgeForwarder f, address caller) internal {
        uint256 fee = f.quote().nativeFee;
        vm.deal(caller, 1 ether);
        vm.prank(caller);
        f.forward{value: fee}();
    }

    /// External wrapper so a test can expect a revert from a whole forward, quote included.
    function forwardExternal(BridgeForwarder f) external {
        _forward(f, anyone);
    }

    function _addSanction(uint32 eid, address who) internal {
        address[] memory list = new address[](1);
        list[0] = who;
        vm.prank(safe);
        chains[eid].sanctions.addToSanctionsList(list);
    }

    /// An attacker's own adapter on chain `onEid`, backed by a worthless token, peered to the real
    /// adapter on `target`. Stands in for any forged-message path: a swapped peer, a DVN or
    /// library config pointed at the attacker, or compromised verifiers.
    function _fakeBox(uint32 onEid, uint32 target) internal returns (OFTLockUnlock box) {
        FakeToken fake = new FakeToken();
        vm.startPrank(attacker);
        OFTLockUnlock impl = new OFTLockUnlock(address(fake), endpoints[onEid], 0);
        box = OFTLockUnlock(
            address(
                new TransparentUpgradeableProxy(address(impl), attacker, abi.encodeCall(impl.initialize, (attacker, attacker)))
            )
        );
        box.grantRole(box.RATE_LIMITER_MANAGER_ROLE(), attacker);
        box.setRateLimitConfigs(_limitParams(target, type(uint96).max, type(uint96).max));
        box.setPeer(target, addressToBytes32(chains[target].oft));
        fake.mint(attacker, type(uint96).max);
        fake.approve(address(box), type(uint256).max);
        vm.stopPrank();
        vm.deal(attacker, 100 ether);
    }

    /// Send a forged transfer from the attacker's adapter on `onEid` to `target`.
    function _forge(uint32 onEid, OFTLockUnlock box, uint32 target, uint256 amount)
        internal
        returns (MessagingReceipt memory receipt)
    {
        address real = chains[onEid].oft;
        chains[onEid].oft = address(box); // let _send drive the attacker's contract
        receipt = _send(onEid, attacker, target, attacker, amount);
        chains[onEid].oft = real;
    }
}
