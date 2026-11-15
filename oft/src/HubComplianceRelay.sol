// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {OApp, Origin, MessagingFee, MessagingReceipt} from "@layerzerolabs/oapp-evm/contracts/oapp/OApp.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

interface IComplianceState {
    function frozen(address account) external view returns (bool);
    function paused() external view returns (bool);
}

/// @title HubComplianceRelay
/// @notice Hub side of the compliance path. Sends the hub token's current freeze of an account,
///         or its pause, to spoke receivers. Brakes only: there is no message that unfreezes or
///         unpauses; each spoke's own quorum releases.
///         Anyone may relay. The relay checks that the hub token is in the state the message
///         reports (frozen, or paused), so only a decision already taken by the hub quorum can be
///         sent. Each message carries a sequence number per subject (an account, or address(0)
///         for pause) for monitoring.
contract HubComplianceRelay is OApp {
    // Same numbering as IDRPController.OperationType.
    uint8 public constant FREEZE = 2;
    uint8 public constant PAUSE = 4;

    IComplianceState public immutable hubToken;
    /// @notice LayerZero executor options for the delivery on each spoke.
    bytes public options;
    mapping(address => uint64) public sequence;

    event Relayed(uint32 indexed dstEid, uint8 operation, address indexed subject, uint64 sequence, bytes32 guid);

    error OperationNotRelayed(uint8 operation);
    error StateNotMatching();
    error NotEnoughFee(uint256 required, uint256 sent);
    error RefundFailed();
    error SendOnly();

    constructor(address endpoint_, address owner_, address hubToken_, bytes memory options_)
        OApp(endpoint_, owner_)
        Ownable(owner_)
    {
        hubToken = IComplianceState(hubToken_);
        options = options_;
    }

    /// @notice Total LayerZero fee to relay `operation` for `subject` to every chain in `dstEids`.
    function quote(uint8 operation, address subject, uint32[] calldata dstEids) external view returns (uint256 total) {
        _checkOperation(operation);
        bytes memory message = abi.encode(operation, subject, sequence[subject] + 1);
        for (uint256 i; i < dstEids.length; i++) {
            total += _quote(dstEids[i], message, options, false).nativeFee;
        }
    }

    /// @notice Relay the hub token's freeze of `subject` (FREEZE) or its pause (PAUSE, subject =
    ///         address(0)) to every chain in `dstEids`. msg.value pays the fees; any excess is
    ///         refunded.
    function relay(uint8 operation, address subject, uint32[] calldata dstEids)
        external
        payable
        returns (bytes32[] memory guids)
    {
        _checkOperation(operation);
        bool ok = operation == FREEZE ? hubToken.frozen(subject) : (subject == address(0) && hubToken.paused());
        if (!ok) revert StateNotMatching();

        uint64 seq = ++sequence[subject];
        bytes memory message = abi.encode(operation, subject, seq);

        MessagingFee[] memory fees = new MessagingFee[](dstEids.length);
        uint256 total;
        for (uint256 i; i < dstEids.length; i++) {
            fees[i] = _quote(dstEids[i], message, options, false);
            total += fees[i].nativeFee;
        }
        if (msg.value < total) revert NotEnoughFee(total, msg.value);

        guids = new bytes32[](dstEids.length);
        for (uint256 i; i < dstEids.length; i++) {
            MessagingReceipt memory receipt = _lzSend(dstEids[i], message, options, fees[i], payable(msg.sender));
            guids[i] = receipt.guid;
            emit Relayed(dstEids[i], operation, subject, seq, receipt.guid);
        }
        if (msg.value > total) {
            (bool sent,) = payable(msg.sender).call{value: msg.value - total}("");
            if (!sent) revert RefundFailed();
        }
    }

    function _checkOperation(uint8 operation) internal pure {
        if (operation != FREEZE && operation != PAUSE) revert OperationNotRelayed(operation);
    }

    /// @dev Several sends in one call: each pays its own fee out of msg.value.
    function _payNative(uint256 nativeFee) internal pure override returns (uint256) {
        return nativeFee;
    }

    function _lzReceive(Origin calldata, bytes32, bytes calldata, address, bytes calldata) internal pure override {
        revert SendOnly();
    }
}
