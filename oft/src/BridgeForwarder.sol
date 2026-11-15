// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IOFT, SendParam} from "@layerzerolabs/oft-evm/contracts/interfaces/IOFT.sol";
import {MessagingFee, MessagingReceipt} from "@layerzerolabs/oft-evm/contracts/OFTCore.sol";

/// @title BridgeForwarder
/// @notice A keyless forwarding address with one fixed destination. IDRP sent to it can only
///         leave through the bridge, to the recipient and chain fixed at deployment; no key can
///         change the destination or take the balance out. Anyone may call forward() and pays
///         the LayerZero fee.
///         - On the hub, as a mint route: recipient = a spoke depository. The hub quorum mints
///           into it (IDRP.mintTo) and the IDRP arrives on the spoke as a bridge mint.
///         - On a spoke, as a redemption address: recipient = the hub Controller. Users make a
///           plain transfer; one bridge message carries the batch to the hub, where the quorum
///           burns it.
contract BridgeForwarder {
    using SafeERC20 for IERC20;

    IERC20 public immutable token;
    IOFT public immutable adapter;
    uint32 public immutable dstEid;
    bytes32 public immutable recipient;
    /// @notice LayerZero executor options for the delivery on the destination chain.
    bytes public options;

    event Forwarded(bytes32 indexed guid, uint256 amount);

    error NothingToForward();

    constructor(IERC20 token_, IOFT adapter_, uint32 dstEid_, address recipient_, bytes memory options_) {
        token = token_;
        adapter = adapter_;
        dstEid = dstEid_;
        recipient = bytes32(uint256(uint160(recipient_)));
        options = options_;
    }

    function _param(uint256 amount) private view returns (SendParam memory) {
        return SendParam(dstEid, recipient, amount, amount, options, "", "");
    }

    /// @notice The LayerZero fee for forwarding the current balance.
    function quote() external view returns (MessagingFee memory) {
        return adapter.quoteSend(_param(token.balanceOf(address(this))), false);
    }

    /// @notice Bridge the whole balance to the fixed recipient. msg.value pays the LayerZero fee;
    ///         LayerZero refunds any excess to the caller.
    function forward() external payable returns (MessagingReceipt memory receipt) {
        uint256 amount = token.balanceOf(address(this));
        if (amount == 0) revert NothingToForward();
        token.forceApprove(address(adapter), amount);
        (receipt,) = adapter.send{value: msg.value}(_param(amount), MessagingFee(msg.value, 0), payable(msg.sender));
        emit Forwarded(receipt.guid, amount);
    }
}
