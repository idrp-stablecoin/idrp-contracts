// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Three "chains" in one local EVM, each with LayerZero's EndpointV2 + ULN302 message libraries
// (TestHelperOz5's OpenZeppelin 5 port of the production code; the DVN, executor and price feed
// are mocks), and each running IDRP + IDRPController behind proxies, with the real SanctionsList.
//
// Every chain starts on the previous implementations (contracts/test-only/*PreOFT.sol) and is
// upgraded in place, through the real 48-hour timelocks, to ONE new implementation of each
// contract, shared by all three chains. Settings then choose the role:
//   HUB   — issuance on, no bridge, plus LayerZero's OFTLockUnlock. The only place IDRP is
//           issued or redeemed (through the quorum).
//   S1/S2 — spokes: issuance disabled, bridge = LayerZero's OFTBurnSelfMint (accepted after the
//           token's bridge delay). They receive IDRP only over the bridge.
//
// Invariant after the cutover: hub lockbox balance == total supply on the spokes.

import {TestHelperOz5} from "@layerzerolabs/test-devtools-evm-foundry/contracts/TestHelperOz5.sol";
import {OptionsBuilder} from "@layerzerolabs/oapp-evm/contracts/oapp/libs/OptionsBuilder.sol";
import {IOFT, SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {MessagingFee, MessagingReceipt} from "@layerzerolabs/oft-evm/contracts/OFTCore.sol";
import {ILayerZeroEndpointV2, Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {PacketV1Codec} from "@layerzerolabs/lz-evm-protocol-v2/contracts/messagelib/libs/PacketV1Codec.sol";
import {OFTLockUnlock} from "@layerzerolabs/console-oft-evm-contracts/contracts/OFTLockUnlock.sol";
import {OFTBurnSelfMint} from "@layerzerolabs/console-oft-evm-contracts/contracts/OFTBurnSelfMint.sol";
import {IRateLimiter} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {TransparentUpgradeableProxy} from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";
import {console2} from "forge-std/console2.sol";

import {IDRP} from "idrp/IDRP.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {IDRPPreOFT} from "idrp/test-only/IDRPPreOFT.sol";
import {IDRPControllerPreOFT} from "idrp/test-only/IDRPControllerPreOFT.sol";
import {SanctionsList} from "idrp/sanctions/SanctionsList.sol";

interface IStablecoinOFTAdmin {
    function setPeer(uint32 eid, bytes32 peer) external;
    function setRateLimitConfigs(IRateLimiter.SetRateLimitConfigParam[] calldata params) external;
    function setDefaultPaused(bool paused) external;
    function grantRole(bytes32 role, address account) external;
    function RATE_LIMITER_MANAGER_ROLE() external view returns (bytes32);
    function PAUSER_ROLE() external view returns (bytes32);
    function UNPAUSER_ROLE() external view returns (bytes32);
}

abstract contract LocalMesh is TestHelperOz5 {
    using OptionsBuilder for bytes;
    using PacketV1Codec for bytes;

    uint32 internal constant HUB = 1;
    uint32 internal constant S1 = 2;
    uint32 internal constant S2 = 3;

    uint128 internal constant LZ_RECEIVE_GAS = 200_000;
    uint32 internal constant WINDOW = 1 days;
    uint96 internal constant DEFAULT_LIMIT = 1_000_000e6; // per pathway, per direction, per window

    uint256 internal constant SPOKE1_NATIVE = 5_000e6; // spoke supply issued natively before cutover
    uint256 internal constant SPOKE2_NATIVE = 3_000e6;
    uint256 internal constant HUB_ALICE = 100_000e6;

    bytes32 internal constant ERC1967_IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    struct Net {
        string name;
        IDRP token; // proxy
        IDRPController controller; // proxy
        SanctionsList sanctions;
        address oft; // OFTLockUnlock on the hub, OFTBurnSelfMint on spokes
    }

    mapping(uint32 => Net) internal chains;

    // One implementation of each contract for every chain, deployed by _upgradeAll.
    IDRP internal tokenImpl;
    IDRPController internal controllerImpl;

    address internal safe = makeAddr("safe"); // token admin/upgrader, Controller admin, OFT admin
    address internal depository = makeAddr("depository");
    address internal feeDeposit = makeAddr("feeDeposit");
    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");
    address internal dave = makeAddr("dave");
    address internal eve = makeAddr("eve");
    address internal anyone = makeAddr("anyone"); // permissionless executor for retries

    // Quorum signers. Every operation in this setup needs OFFICER + MANAGER (illustrative tiers).
    address internal officer;
    uint256 internal officerPk;
    address internal manager;
    uint256 internal managerPk;
    uint256 private _opCount;

    function setUp() public virtual override {
        super.setUp();
        setUpEndpoints(3, LibraryType.UltraLightNode);
        (officer, officerPk) = makeAddrAndKey("officer");
        (manager, managerPk) = makeAddrAndKey("manager");
        _deployChain(HUB, "hub");
        _deployChain(S1, "spoke1");
        _deployChain(S2, "spoke2");
        address[6] memory funded = [alice, bob, carol, dave, eve, depository];
        for (uint256 i; i < funded.length; i++) vm.deal(funded[i], 100 ether); // LayerZero fees
    }

    // ── today's state: previous token + Controller + sanctions list on every chain ──

    function _deployChain(uint32 eid, string memory name) internal {
        Net storage c = chains[eid];
        c.name = name;

        vm.startPrank(safe);
        c.sanctions = new SanctionsList();
        c.token = IDRP(
            address(new ERC1967Proxy(address(new IDRPPreOFT()), abi.encodeCall(IDRPPreOFT.initialize, (safe))))
        );
        c.controller = IDRPController(
            address(
                new ERC1967Proxy(
                    address(new IDRPControllerPreOFT()),
                    abi.encodeCall(IDRPControllerPreOFT.initialize, (address(c.token), safe))
                )
            )
        );
        c.token.setController(address(c.controller));
        c.token.setDepositoryWallet(depository);
        c.token.setSanctionsList(address(c.sanctions));

        c.controller.grantRole(c.controller.OFFICER_ROLE(), officer);
        c.controller.grantRole(c.controller.MANAGER_ROLE(), manager);
        bytes32[] memory roles = new bytes32[](2);
        roles[0] = c.controller.OFFICER_ROLE();
        roles[1] = c.controller.MANAGER_ROLE();
        IDRPController.QuorumRule[] memory rules = new IDRPController.QuorumRule[](1);
        rules[0] = IDRPController.QuorumRule({minAmount: 0, maxAmount: type(uint256).max, requiredRoles: roles});
        for (uint8 op; op <= uint8(IDRPController.OperationType.Pause); op++) {
            c.controller.setQuorumRules(IDRPController.OperationType(op), rules);
        }
        vm.stopPrank();
    }

    /// A quorum operation signed now, to be submitted later (signatures stay valid until `deadline`).
    struct SignedOp {
        uint32 eid;
        IDRPController.OperationType op;
        address to;
        uint256 amount;
        string id;
        uint256 deadline;
        bytes[] sigs;
    }

    function _signOp(uint32 eid, IDRPController.OperationType op, address to, uint256 amount, uint256 validFor)
        internal
        returns (SignedOp memory s)
    {
        IDRPController ctl = chains[eid].controller;
        s.eid = eid;
        s.op = op;
        s.to = to;
        s.amount = amount;
        s.id = string.concat(chains[eid].name, "-op-", vm.toString(++_opCount));
        s.deadline = block.timestamp + validFor;
        bytes32 h = ctl.getOperationHash(to, uint8(op), amount, s.id, s.deadline);
        s.sigs = new bytes[](2);
        s.sigs[0] = _sign(officerPk, h);
        s.sigs[1] = _sign(managerPk, h);
    }

    function _submitOp(SignedOp memory s) internal {
        vm.prank(officer);
        chains[s.eid].controller.executeOperation(s.op, s.to, s.amount, s.id, s.deadline, s.sigs);
    }

    /// A quorum operation through the real Controller: EIP-712 hash, two role signatures, submit.
    function _tap(uint32 eid, IDRPController.OperationType op, address to, uint256 amount) internal {
        _submitOp(_signOp(eid, op, to, amount, 1 hours));
    }

    function _sign(uint256 pk, bytes32 h) private pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(pk, h);
        return abi.encodePacked(r, s, v);
    }

    /// The deployed issuance flow: quorum Mint lands in the depository, which then pays out.
    function _tapMintTo(uint32 eid, address to, uint256 amount) internal {
        _tap(eid, IDRPController.OperationType.Mint, address(0), amount);
        vm.prank(depository);
        chains[eid].token.transfer(to, amount);
    }

    function _preCutoverSupply() internal {
        _tapMintTo(S1, carol, SPOKE1_NATIVE);
        _tapMintTo(S2, dave, SPOKE2_NATIVE);
        _tapMintTo(HUB, alice, HUB_ALICE);
    }

    // ── the cutover ──────────────────────────────────────────────────────────────

    function _impl(address proxy) internal view returns (address) {
        return address(uint160(uint256(vm.load(proxy, ERC1967_IMPLEMENTATION_SLOT))));
    }

    /// Every token and Controller proxy: same address, new implementation (one of each for all
    /// chains), through each contract's real 48-hour upgrade timelock.
    function _upgradeAll() internal {
        tokenImpl = new IDRP();
        controllerImpl = new IDRPController();
        uint32[3] memory eids = [HUB, S1, S2];
        vm.startPrank(safe);
        for (uint256 i; i < eids.length; i++) {
            chains[eids[i]].token.scheduleUpgrade(address(tokenImpl));
            chains[eids[i]].controller.scheduleUpgrade(address(controllerImpl));
        }
        vm.stopPrank();
        vm.warp(block.timestamp + 48 hours);
        vm.startPrank(safe);
        for (uint256 i; i < eids.length; i++) {
            UUPSUpgradeable(address(chains[eids[i]].token)).upgradeToAndCall(address(tokenImpl), "");
            UUPSUpgradeable(address(chains[eids[i]].controller)).upgradeToAndCall(address(controllerImpl), "");
        }
        vm.stopPrank();
    }

    function _deployHubLockbox() internal {
        OFTLockUnlock impl = new OFTLockUnlock(address(chains[HUB].token), endpoints[HUB], 0);
        chains[HUB].oft = _proxy(address(impl), abi.encodeCall(impl.initialize, (safe, feeDeposit)));
        _grantOps(chains[HUB].oft);
    }

    function _deploySpokeAdapter(uint32 eid) internal {
        address token = address(chains[eid].token);
        OFTBurnSelfMint impl = new OFTBurnSelfMint(
            token,
            token,
            endpoints[eid],
            IDRP.bridgeBurn.selector, // burns the adapter's own balance after transferFrom
            IDRP.bridgeMint.selector, // (address,uint256); checks freeze, sanctions, cap
            0
        );
        chains[eid].oft = _proxy(address(impl), abi.encodeCall(impl.initialize, (safe, feeDeposit)));
        _grantOps(chains[eid].oft);
    }

    /// Spoke settings on the shared implementation: issuance off for good, then the adapter is
    /// proposed as the bridge. It becomes active through _acceptBridge after the delay.
    function _makeSpoke(uint32 eid) internal {
        vm.startPrank(safe);
        chains[eid].token.disableIssuance();
        chains[eid].token.proposeBridge(chains[eid].oft);
        vm.stopPrank();
    }

    function _acceptBridge(uint32 eid) internal {
        vm.prank(safe);
        chains[eid].token.acceptBridge();
    }

    function _proxy(address impl, bytes memory init) internal returns (address) {
        return address(new TransparentUpgradeableProxy(impl, safe, init));
    }

    function _grantOps(address oft) internal {
        IStablecoinOFTAdmin o = IStablecoinOFTAdmin(oft);
        vm.startPrank(safe);
        o.grantRole(o.RATE_LIMITER_MANAGER_ROLE(), safe);
        o.grantRole(o.PAUSER_ROLE(), safe);
        o.grantRole(o.UNPAUSER_ROLE(), safe);
        vm.stopPrank();
    }

    function _wire(uint32 a, uint32 b) internal {
        vm.startPrank(safe);
        IStablecoinOFTAdmin(chains[a].oft).setPeer(b, addressToBytes32(chains[b].oft));
        IStablecoinOFTAdmin(chains[b].oft).setPeer(a, addressToBytes32(chains[a].oft));
        vm.stopPrank();
        _limit(a, b, DEFAULT_LIMIT, DEFAULT_LIMIT);
        _limit(b, a, DEFAULT_LIMIT, DEFAULT_LIMIT);
    }

    /// Rate limits on `eid`'s adapter for the pathway to/from `remote`.
    function _limit(uint32 eid, uint32 remote, uint96 outbound, uint96 inbound) internal {
        vm.prank(safe);
        IStablecoinOFTAdmin(chains[eid].oft).setRateLimitConfigs(_limitParams(remote, outbound, inbound));
    }

    function _limitParams(uint32 remote, uint96 outbound, uint96 inbound)
        internal
        pure
        returns (IRateLimiter.SetRateLimitConfigParam[] memory p)
    {
        p = new IRateLimiter.SetRateLimitConfigParam[](1);
        p[0] = IRateLimiter.SetRateLimitConfigParam({
            id: remote,
            config: IRateLimiter.RateLimitConfig({
                overrideDefaultConfig: true,
                outboundEnabled: true,
                inboundEnabled: true,
                netAccountingEnabled: false,
                addressExemptionEnabled: false,
                outboundLimit: outbound,
                inboundLimit: inbound,
                outboundWindow: WINDOW,
                inboundWindow: WINDOW
            })
        });
    }

    /// Backfill: one quorum Mint on the hub equal to the spoke supply, parked in the lockbox.
    /// It re-homes the backing of supply that already exists; it is not new circulating supply.
    function _backfill() internal {
        _tapMintTo(HUB, chains[HUB].oft, _spokeSupply());
    }

    function _cutover() internal {
        _upgradeAll();
        _deployHubLockbox();
        _deploySpokeAdapter(S1);
        _deploySpokeAdapter(S2);
        _makeSpoke(S1);
        _makeSpoke(S2);
        vm.warp(block.timestamp + 48 hours); // the token's bridge delay (UPGRADE_DELAY)
        _acceptBridge(S1);
        _acceptBridge(S2);
        _wire(HUB, S1);
        _wire(HUB, S2);
        _wire(S1, S2);
        _backfill();
    }

    // ── bridging ─────────────────────────────────────────────────────────────────

    function _approveAdapter(uint32 eid, address owner) internal {
        vm.prank(owner);
        chains[eid].token.approve(chains[eid].oft, type(uint256).max);
    }

    function _param(uint32 dstEid, address to, uint256 amount) internal pure returns (SendParam memory) {
        bytes memory opts = OptionsBuilder.newOptions().addExecutorLzReceiveOption(LZ_RECEIVE_GAS, 0);
        return SendParam(dstEid, addressToBytes32(to), amount, amount, opts, "", "");
    }

    /// `from` sends `amount` from chain `src` to `to` on chain `dst`. Source side only.
    function _send(uint32 src, address from, uint32 dst, address to, uint256 amount)
        internal
        returns (MessagingReceipt memory receipt)
    {
        return _sendMin(src, from, dst, to, amount, amount);
    }

    /// As `_send`, with an explicit minimum received (below `amount` when a bridge fee applies).
    function _sendMin(uint32 src, address from, uint32 dst, address to, uint256 amount, uint256 minReceived)
        internal
        returns (MessagingReceipt memory receipt)
    {
        IOFT oft = IOFT(chains[src].oft);
        SendParam memory p = _param(dst, to, amount);
        p.minAmountLD = minReceived;
        MessagingFee memory fee = oft.quoteSend(p, false);
        vm.prank(from);
        (receipt,) = oft.send{value: fee.nativeFee}(p, fee, payable(from));
    }

    /// External wrapper so a test can expect a revert from a whole send.
    function sendExternal(uint32 src, address from, uint32 dst, address to, uint256 amount) external {
        _send(src, from, dst, to, amount);
    }

    /// Verify + execute everything in flight to chain `dst` (the happy path).
    function _deliver(uint32 dst) internal {
        verifyPackets(dst, addressToBytes32(chains[dst].oft));
    }

    /// DVN verification only. If lzReceive then fails, the packet stays verified and anyone can
    /// retry it later, as on a live chain.
    function _verifyOnly(uint32 dst) internal returns (bytes memory packet) {
        packet = getNextInflightPacket(uint16(dst), addressToBytes32(chains[dst].oft));
        require(packet.length > 0, "no inflight packet");
        this.validatePacket(packet, "");
    }

    /// Execute a verified packet. EndpointV2.lzReceive is permissionless.
    function _execute(bytes memory packet) internal {
        _executeImpl(packet, false, "");
    }

    /// Execute and require the exact revert data the adapter bubbles up through the endpoint.
    function _executeReverts(bytes memory packet, bytes memory reason) internal {
        _executeImpl(packet, true, reason);
    }

    function _executeImpl(bytes memory packet, bool expectRevert, bytes memory reason) private {
        (Origin memory origin, address receiver, bytes32 guid, bytes memory message, uint32 dstEid) =
            this.decodePacket(packet);
        if (expectRevert) vm.expectRevert(reason); // after decodePacket: it applies to the next call
        vm.prank(anyone);
        ILayerZeroEndpointV2(endpoints[dstEid]).lzReceive{gas: LZ_RECEIVE_GAS}(origin, receiver, guid, message, "");
    }

    function decodePacket(bytes calldata p)
        external
        pure
        returns (Origin memory, address, bytes32, bytes memory, uint32)
    {
        return (Origin(p.srcEid(), p.sender(), p.nonce()), p.receiverB20(), p.guid(), p.message(), p.dstEid());
    }

    // ── accounting ───────────────────────────────────────────────────────────────

    function _bal(uint32 eid, address who) internal view returns (uint256) {
        return chains[eid].token.balanceOf(who);
    }

    function _spokeSupply() internal view returns (uint256) {
        return chains[S1].token.totalSupply() + chains[S2].token.totalSupply();
    }

    function _lockbox() internal view returns (uint256) {
        return _bal(HUB, chains[HUB].oft);
    }

    function _assertBacked() internal view {
        assertEq(_lockbox(), _spokeSupply(), "hub lockbox == total spoke supply");
    }

    function _logState(string memory step) internal view {
        console2.log("");
        console2.log(step);
        console2.log("  hub official supply (quorum-issued) :", chains[HUB].token.totalSupply() / 1e6);
        console2.log("  hub lockbox (backs the spokes)      :", chains[HUB].oft == address(0) ? 0 : _lockbox() / 1e6);
        console2.log("  spoke1 supply                       :", chains[S1].token.totalSupply() / 1e6);
        console2.log("  spoke2 supply                       :", chains[S2].token.totalSupply() / 1e6);
    }
}
