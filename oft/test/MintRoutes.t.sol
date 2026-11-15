// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// "Mint straight to a spoke". The quorum mints on the hub into a registered route: a keyless
// forwarding address whose only destination is the custodian's depository on one spoke. The
// custodian does nothing on the hub. On the spoke, the IDRP arrives in its depository as a mint,
// as it does today. Run with:
//   forge test --match-test test_mintroute -vv

import {Vm} from "forge-std/Vm.sol";
import {console2} from "forge-std/console2.sol";
import {IRateLimiter} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/IRateLimiter.sol";
import {IDRP} from "idrp/IDRP.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {BridgeForwarder} from "../src/BridgeForwarder.sol";
import {CutoverMesh} from "./CutoverMesh.sol";

contract MintRoutes is CutoverMesh {
    IDRP internal hubToken;
    IDRPController internal hubCtl;
    BridgeForwarder internal routeS1;
    BridgeForwarder internal routeS2;
    uint256 private _count;

    function setUp() public override {
        super.setUp();
        // Same implementation as every chain; mint routes are a hub setting.
        hubToken = chains[HUB].token;
        hubCtl = chains[HUB].controller;

        // One route per spoke, each fixed to that spoke's depository.
        routeS1 = _forwarder(HUB, S1, chains[S1].token.depositoryWallet());
        routeS2 = _forwarder(HUB, S2, chains[S2].token.depositoryWallet());
        vm.startPrank(safe);
        hubToken.setMintRoute(address(routeS1), true);
        hubToken.setMintRoute(address(routeS2), true);
        vm.stopPrank();
    }

    function _signMintTo(address route, uint256 amount)
        internal
        returns (string memory id, uint256 deadline, bytes[] memory sigs)
    {
        return _signMintToOn(hubCtl, route, amount);
    }

    function _signMintToOn(IDRPController ctl, address route, uint256 amount)
        internal
        returns (string memory id, uint256 deadline, bytes[] memory sigs)
    {
        id = string.concat("mintto-", vm.toString(++_count));
        deadline = block.timestamp + 1 hours;
        bytes32 h = ctl.getOperationHash(route, uint8(IDRPController.OperationType.Mint), amount, id, deadline);
        sigs = new bytes[](2);
        sigs[0] = _sig(officerPk, h);
        sigs[1] = _sig(managerPk, h);
    }

    function _mintTo(address route, uint256 amount) internal {
        (string memory id, uint256 deadline, bytes[] memory sigs) = _signMintTo(route, amount);
        vm.prank(officer);
        hubCtl.executeMintTo(route, amount, id, deadline, sigs);
    }

    function _sawMint(Vm.Log[] memory logs, uint32 eid, address to, uint256 amount) internal view returns (bool) {
        bytes32 transferSig = keccak256("Transfer(address,address,uint256)");
        for (uint256 i; i < logs.length; i++) {
            Vm.Log memory l = logs[i];
            if (
                l.emitter == address(chains[eid].token) && l.topics.length == 3 && l.topics[0] == transferSig
                    && l.topics[1] == bytes32(0) && l.topics[2] == addressToBytes32(to)
                    && abi.decode(l.data, (uint256)) == amount
            ) return true;
        }
        return false;
    }

    /// A purchase for a buyer on spoke 1. One quorum approval on the hub names the route for spoke 1.
    /// Anyone (here: the platform) triggers the route. IDRP is created on the hub, locked, and
    /// arrives in the custodian's depository on spoke 1 as a mint. The custodian then pays the buyer
    /// with a plain transfer, as today. The custodian's hub wallet is not involved at all.
    function test_mintroute_purchaseForSpokeLandsInSpokeDepository() public {
        address spokeDepo = chains[S1].token.depositoryWallet();
        uint256 hubDepo0 = _bal(HUB, depository);
        uint256 spokeDepo0 = _bal(S1, spokeDepo);
        uint256 hubSupply0 = chains[HUB].token.totalSupply();

        _mintTo(address(routeS1), 2_000e6); // quorum: "Mint 2,000 for spoke 1"
        assertEq(_bal(HUB, depository), hubDepo0, "the custodian's hub wallet is untouched");
        assertEq(_bal(HUB, address(routeS1)), 2_000e6, "created in the route for spoke 1");

        vm.recordLogs();
        _forward(routeS1, anyone);
        _deliver(S1);
        assertTrue(_sawMint(vm.getRecordedLogs(), S1, spokeDepo, 2_000e6), "a mint to the depository on spoke 1");
        assertEq(_bal(S1, spokeDepo) - spokeDepo0, 2_000e6, "arrived at the custodian's spoke wallet");
        assertEq(_bal(HUB, address(routeS1)), 0);
        assertEq(chains[HUB].token.totalSupply() - hubSupply0, 2_000e6, "issued once, on the hub");
        _assertBacked();

        vm.prank(spokeDepo);
        chains[S1].token.transfer(bob, 2_000e6); // the custodian pays the buyer, as today
        assertEq(_bal(S1, bob), 2_000e6);
        console2.log("quorum approvals: 1 (hub). custodian actions: 1 plain transfer on spoke 1, as today");
    }

    /// New IDRP can only go to the depository or to a registered route, and the signers approve
    /// which route. The existing Mint still goes to the depository only.
    function test_mintroute_onlyRegisteredRoutes_signedDestination() public {
        // A destination that is not a registered route: the token refuses.
        (string memory id, uint256 deadline, bytes[] memory sigs) = _signMintTo(attacker, 1_000e6);
        vm.expectRevert(abi.encodeWithSelector(IDRP.NotMintRoute.selector, attacker));
        vm.prank(officer);
        hubCtl.executeMintTo(attacker, 1_000e6, id, deadline, sigs);

        // Signatures for spoke 1's route do not work for spoke 2's: the signed destination differs.
        (id, deadline, sigs) = _signMintTo(address(routeS1), 1_000e6);
        vm.expectRevert(); // "Missing signature for role"
        vm.prank(officer);
        hubCtl.executeMintTo(address(routeS2), 1_000e6, id, deadline, sigs);

        // The existing entry point refuses any destination, and still mints to the depository.
        vm.expectRevert(bytes("Invalid 'to' for this operation"));
        vm.prank(officer);
        hubCtl.executeOperation(IDRPController.OperationType.Mint, address(routeS1), 1_000e6, id, deadline, sigs);
        uint256 depo0 = _bal(HUB, depository);
        _tap(HUB, IDRPController.OperationType.Mint, address(0), 500e6);
        assertEq(_bal(HUB, depository) - depo0, 500e6, "a normal Mint still lands in the depository");

        // A removed route is refused.
        vm.prank(safe);
        hubToken.setMintRoute(address(routeS2), false);
        (id, deadline, sigs) = _signMintTo(address(routeS2), 1_000e6);
        vm.expectRevert(abi.encodeWithSelector(IDRP.NotMintRoute.selector, address(routeS2)));
        vm.prank(officer);
        hubCtl.executeMintTo(address(routeS2), 1_000e6, id, deadline, sigs);

        // Only the token's admin registers routes.
        vm.expectRevert(IDRP.NotAdmin.selector);
        vm.prank(officer);
        hubToken.setMintRoute(attacker, true);

        // A route's destination is fixed at deployment: spoke 1's depository, nothing else.
        assertEq(routeS1.dstEid(), S1);
        assertEq(routeS1.recipient(), addressToBytes32(chains[S1].token.depositoryWallet()));
    }

    /// When the bridge step cannot go through, the IDRP waits; nothing is lost.
    ///   1. The hub's outbound limit is below the purchase: forwarding fails and the IDRP waits in
    ///      the route on the hub until the limit allows it.
    ///   2. Spoke 1's quorum has frozen the depository there: the delivery waits, then lands after
    ///      the unfreeze.
    function test_mintroute_problemsWait_nothingIsLost() public {
        address spokeDepo = chains[S1].token.depositoryWallet();
        uint256 spokeDepo0 = _bal(S1, spokeDepo);

        _limit(HUB, S1, 1_000e6, DEFAULT_LIMIT);
        _mintTo(address(routeS1), 2_000e6);
        vm.expectRevert(abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 1_000e6, 2_000e6));
        this.forwardExternal(routeS1);
        assertEq(_bal(HUB, address(routeS1)), 2_000e6, "waits in the route");
        _limit(HUB, S1, DEFAULT_LIMIT, DEFAULT_LIMIT);
        _forward(routeS1, anyone);

        _tap(S1, IDRPController.OperationType.Freeze, spokeDepo, 0);
        bytes memory packet = _verifyOnly(S1);
        _executeReverts(packet, abi.encodeWithSelector(IDRP.FrozenAccount.selector));
        assertGt(_lockbox(), _spokeSupply(), "in flight: the lockbox is ahead, never behind");
        _tap(S1, IDRPController.OperationType.Unfreeze, spokeDepo, 0);
        _execute(packet);
        assertEq(_bal(S1, spokeDepo) - spokeDepo0, 2_000e6, "landed after the unfreeze");
        _assertBacked();
    }

    /// The "bundle": one quorum approval, one transaction. The Controller mints into the route and
    /// the route locks and sends in the same transaction (LayerZero's OFT send can be called by
    /// another contract). Nothing waits on the hub, and the submitter gets any excess fee back.
    function test_mintroute_bundle_mintAndBridgeInOneTransaction() public {
        address spokeDepo = chains[S1].token.depositoryWallet();
        uint256 spokeDepo0 = _bal(S1, spokeDepo);
        uint256 lock0 = _lockbox();
        uint256 fee = routeS1.quote().nativeFee;
        (string memory id, uint256 deadline, bytes[] memory sigs) = _signMintTo(address(routeS1), 2_000e6);

        vm.deal(officer, 1 ether);
        uint256 eth0 = officer.balance;
        vm.prank(officer);
        hubCtl.executeMintAndBridge{value: fee + 0.01 ether}(address(routeS1), 2_000e6, id, deadline, sigs);
        assertEq(eth0 - officer.balance, fee, "paid exactly the fee; the excess came back");
        assertEq(_bal(HUB, address(routeS1)), 0, "nothing waits in the route");
        assertEq(_lockbox() - lock0, 2_000e6, "locked in the same transaction");

        _deliver(S1);
        assertEq(_bal(S1, spokeDepo) - spokeDepo0, 2_000e6, "arrived at the custodian's spoke wallet");
        _assertBacked();
    }

    /// All or nothing: when the bridge send cannot go through, the mint does not happen either.
    /// The same signatures can be submitted again once the send can go through.
    function test_mintroute_bundle_allOrNothing() public {
        uint256 hubSupply0 = chains[HUB].token.totalSupply();
        uint256 fee = routeS1.quote().nativeFee;
        (string memory id, uint256 deadline, bytes[] memory sigs) = _signMintTo(address(routeS1), 2_000e6);
        vm.deal(officer, 1 ether);

        _limit(HUB, S1, 1_000e6, DEFAULT_LIMIT); // the bridge limit is below the purchase
        vm.expectRevert(abi.encodeWithSelector(IRateLimiter.RateLimitExceeded.selector, 1_000e6, 2_000e6));
        vm.prank(officer);
        hubCtl.executeMintAndBridge{value: fee}(address(routeS1), 2_000e6, id, deadline, sigs);
        assertEq(chains[HUB].token.totalSupply(), hubSupply0, "nothing minted");

        _limit(HUB, S1, DEFAULT_LIMIT, DEFAULT_LIMIT);
        vm.expectRevert(abi.encodeWithSelector(IDRPController.FeeTooLow.selector, fee, fee - 1));
        vm.prank(officer);
        hubCtl.executeMintAndBridge{value: fee - 1}(address(routeS1), 2_000e6, id, deadline, sigs);
        assertEq(chains[HUB].token.totalSupply(), hubSupply0, "nothing minted");

        vm.prank(officer);
        hubCtl.executeMintAndBridge{value: fee}(address(routeS1), 2_000e6, id, deadline, sigs);
        _deliver(S1);
        assertEq(chains[HUB].token.totalSupply() - hubSupply0, 2_000e6, "the same approval, once");
        _assertBacked();
    }

    /// For comparison: with no code change at all, the token admin could point the hub depository
    /// at the route for one Mint and back again. It works, but the admin key (the Safe) must act in
    /// every purchase, and the depository changes twice each time.
    function test_mintroute_withoutCodeChange_adminSwapsTheDepository() public {
        vm.recordLogs();
        vm.prank(safe);
        chains[HUB].token.setDepositoryWallet(address(routeS1));
        _tap(HUB, IDRPController.OperationType.Mint, address(0), 1_000e6); // the existing Mint
        vm.prank(safe);
        chains[HUB].token.setDepositoryWallet(depository);
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 changes;
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] == IDRP.DepositoryWalletUpdated.selector) changes++;
        }
        assertEq(changes, 2, "two depository changes per purchase");
        assertEq(_bal(HUB, address(routeS1)), 1_000e6);
        _forward(routeS1, anyone);
        _deliver(S1);
        _assertBacked();
    }

    /// The quorum path of executeMintTo is executeOperation's: same caller gate, same deadline
    /// limits, and an approval cannot be used twice, on either mint-route entry point.
    function test_mintroute_sameQuorumChecksAsExecuteOperation() public {
        (string memory id, uint256 deadline, bytes[] memory sigs) = _signMintTo(address(routeS1), 1_000e6);
        vm.expectRevert(bytes("Caller does not have the required role"));
        vm.prank(attacker);
        hubCtl.executeMintTo(address(routeS1), 1_000e6, id, deadline, sigs);

        vm.prank(officer);
        hubCtl.executeMintTo(address(routeS1), 1_000e6, id, deadline, sigs);
        vm.expectRevert(bytes("Operation hash already used"));
        vm.prank(officer);
        hubCtl.executeMintTo(address(routeS1), 1_000e6, id, deadline, sigs);
        vm.deal(officer, 1 ether);
        vm.expectRevert(bytes("Operation hash already used"));
        vm.prank(officer);
        hubCtl.executeMintAndBridge{value: 1 ether}(address(routeS1), 1_000e6, id, deadline, sigs);

        vm.expectRevert(bytes("Invalid target address"));
        vm.prank(officer);
        hubCtl.executeMintTo(address(0), 1_000e6, id, deadline, sigs);

        (id, deadline, sigs) = _signMintTo(address(routeS1), 1_000e6);
        vm.warp(deadline + 1);
        vm.expectRevert(bytes("Operation expired"));
        vm.prank(officer);
        hubCtl.executeMintTo(address(routeS1), 1_000e6, id, deadline, sigs);
    }

    /// A spoke cannot mint into a route either: issuance is off there, whatever the settings.
    function test_mintroute_spokeRefusesEvenWithARegisteredRoute() public {
        vm.prank(safe);
        chains[S1].token.setMintRoute(address(routeS1), true);
        (string memory id, uint256 deadline, bytes[] memory sigs) =
            _signMintToOn(chains[S1].controller, address(routeS1), 1_000e6);
        vm.expectRevert(IDRP.IssuanceDisabled.selector);
        vm.prank(officer);
        chains[S1].controller.executeMintTo(address(routeS1), 1_000e6, id, deadline, sigs);
    }
}
