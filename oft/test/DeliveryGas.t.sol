// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// The gas a delivery needs on the destination chain, with and without the Stablecoin
// OFT's credit redirect (allowlist = the token's own freeze and sanctions rules, escrow = that chain's
// Controller). LayerZero's executor calls EndpointV2.lzReceive with exactly the enforced gas, so this
// number sets the enforced delivery option. Each attempt runs as its own transaction from cold storage
// (--isolate) and is rolled back; a binary search finds the smallest gas that delivers. Recipients
// start with no balance (the costlier first write). Run with:
//   forge test --isolate --match-contract DeliveryGas -vv

import {console2} from "forge-std/Test.sol";
import {ICreditRedirect} from "@layerzerolabs/utils-evm-contracts/contracts/interfaces/ICreditRedirect.sol";
import {Origin, ILayerZeroEndpointV2} from
    "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IDRPController} from "idrp/IDRPController.sol";
import {ComplianceAllowlist} from "./helpers/ComplianceAllowlist.sol";
import {CutoverMesh} from "./CutoverMesh.sol";

interface ICreditRedirectAdmin {
    function setCreditRedirectConfig(ICreditRedirect.CreditRedirectConfig calldata config) external;
}

contract DeliveryGas is CutoverMesh {
    error Attempt(bool delivered);

    uint256 internal constant AMOUNT = 100e6;

    /// One delivery with a fixed gas limit, always rolled back so every attempt starts from the same state.
    function attempt(bytes calldata packet, uint256 gasLimit) external {
        (Origin memory origin, address receiver, bytes32 guid, bytes memory message, uint32 dstEid) =
            this.decodePacket(packet);
        (bool ok,) = endpoints[dstEid].call{gas: gasLimit}(
            abi.encodeCall(ILayerZeroEndpointV2.lzReceive, (origin, receiver, guid, message, ""))
        );
        revert Attempt(ok);
    }

    function _delivers(bytes memory packet, uint256 gasLimit) internal returns (bool delivered) {
        try this.attempt(packet, gasLimit) {
            revert("attempt must revert");
        } catch (bytes memory r) {
            require(bytes4(r) == Attempt.selector, "unexpected revert");
            assembly {
                delivered := mload(add(r, 36))
            }
        }
    }

    function _minGas(string memory what, bytes memory packet) internal returns (uint256 hi) {
        uint256 lo = 30_000;
        hi = 400_000;
        require(_delivers(packet, hi), "does not deliver even with 400k gas");
        while (hi - lo > 100) {
            uint256 mid = (lo + hi) / 2;
            if (_delivers(packet, mid)) hi = mid;
            else lo = mid;
        }
        console2.log(string.concat("delivery gas needed, ", what, ":"), hi);
    }

    function _redirect(uint32 eid) internal returns (address escrow) {
        escrow = address(chains[eid].controller);
        address allowlist = address(new ComplianceAllowlist(address(chains[eid].token))); // before the prank
        vm.prank(safe);
        ICreditRedirectAdmin(chains[eid].oft).setCreditRedirectConfig(
            ICreditRedirect.CreditRedirectConfig(allowlist, escrow)
        );
    }

    // ── hub: unlock from the lockbox (OFTLockUnlock) ─────────────────────────────

    function test_deliveryGas_hubUnlock_plain() public {
        address to = makeAddr("hubPlain");
        _send(S1, carol, HUB, to, AMOUNT);
        bytes memory packet = _verifyOnly(HUB);
        _minGas("hub unlock, no redirect", packet);
        _execute(packet);
        assertEq(_bal(HUB, to), AMOUNT);
    }

    function test_deliveryGas_hubUnlock_redirect_cleanRecipient() public {
        _redirect(HUB);
        address to = makeAddr("hubClean");
        _send(S1, carol, HUB, to, AMOUNT);
        bytes memory packet = _verifyOnly(HUB);
        _minGas("hub unlock, redirect on, clean recipient", packet);
        _execute(packet);
        assertEq(_bal(HUB, to), AMOUNT);
    }

    function test_deliveryGas_hubUnlock_redirect_blockedRecipient() public {
        address escrow = _redirect(HUB);
        address to = makeAddr("hubBlocked");
        _addSanction(HUB, to);
        uint256 escrowBefore = _bal(HUB, escrow);
        _send(S1, carol, HUB, to, AMOUNT);
        bytes memory packet = _verifyOnly(HUB);
        _minGas("hub unlock, redirect on, sanctioned recipient -> escrow", packet);
        _execute(packet);
        assertEq(_bal(HUB, to), 0);
        assertEq(_bal(HUB, escrow) - escrowBefore, AMOUNT);
    }

    // ── spoke: bridgeMint through OFTBurnSelfMint ────────────────────────────────

    function test_deliveryGas_spokeMint_plain() public {
        address to = makeAddr("spokePlain");
        _send(HUB, alice, S1, to, AMOUNT);
        bytes memory packet = _verifyOnly(S1);
        _minGas("spoke mint, no redirect", packet);
        _execute(packet);
        assertEq(_bal(S1, to), AMOUNT);
    }

    function test_deliveryGas_spokeMint_redirect_cleanRecipient() public {
        _redirect(S1);
        address to = makeAddr("spokeClean");
        _send(HUB, alice, S1, to, AMOUNT);
        bytes memory packet = _verifyOnly(S1);
        _minGas("spoke mint, redirect on, clean recipient", packet);
        _execute(packet);
        assertEq(_bal(S1, to), AMOUNT);
    }

    function test_deliveryGas_spokeMint_redirect_blockedRecipient() public {
        address escrow = _redirect(S1);
        address to = makeAddr("spokeBlocked");
        _tap(S1, IDRPController.OperationType.Freeze, to, 0);
        uint256 escrowBefore = _bal(S1, escrow);
        _send(HUB, alice, S1, to, AMOUNT);
        bytes memory packet = _verifyOnly(S1);
        _minGas("spoke mint, redirect on, frozen recipient -> escrow", packet);
        _execute(packet);
        assertEq(_bal(S1, to), 0);
        assertEq(_bal(S1, escrow) - escrowBefore, AMOUNT);
    }
}
