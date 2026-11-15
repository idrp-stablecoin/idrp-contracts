// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Test fixture, not deployed. LayerZero "compose" on the hub, for redemptions. A user bridges
// IDRP from a spoke to this contract with a short note (here: an order ID). After the bridge
// credits it, LayerZero calls this contract with the original sender on the source chain, the
// amount and the note. It passes the IDRP to the hub Controller and records who redeemed. Only
// the endpoint may call it, and only for messages from the hub's own bridge adapter.

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ILayerZeroComposer} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroComposer.sol";
import {OFTComposeMsgCodec} from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";

contract RedemptionComposer is ILayerZeroComposer {
    using SafeERC20 for IERC20;

    IERC20 public immutable token;
    address public immutable endpoint;
    address public immutable hubAdapter;
    address public immutable controller;

    event RedemptionReceived(
        bytes32 indexed guid, uint32 indexed srcEid, address indexed user, uint256 amount, bytes32 orderId
    );

    constructor(address token_, address endpoint_, address hubAdapter_, address controller_) {
        token = IERC20(token_);
        endpoint = endpoint_;
        hubAdapter = hubAdapter_;
        controller = controller_;
    }

    function lzCompose(address from, bytes32 guid, bytes calldata message, address, bytes calldata)
        external
        payable
    {
        require(msg.sender == endpoint, "Only the endpoint");
        require(from == hubAdapter, "Only the hub adapter");

        uint32 srcEid = OFTComposeMsgCodec.srcEid(message);
        uint256 amount = OFTComposeMsgCodec.amountLD(message);
        address user = OFTComposeMsgCodec.bytes32ToAddress(OFTComposeMsgCodec.composeFrom(message));
        bytes32 orderId = abi.decode(OFTComposeMsgCodec.composeMsg(message), (bytes32));

        token.safeTransfer(controller, amount);
        emit RedemptionReceived(guid, srcEid, user, amount, orderId);
    }
}
