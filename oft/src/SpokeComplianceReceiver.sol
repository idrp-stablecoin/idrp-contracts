// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import {OApp, Origin} from "@layerzerolabs/oapp-evm/contracts/oapp/OApp.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IDRPController} from "idrp/IDRPController.sol";

interface IRemoteOperations {
    function executeRemoteOperation(IDRPController.OperationType operationType, address to) external;
}

/// @title SpokeComplianceReceiver
/// @notice Spoke side of the compliance path. Applies a freeze or a pause sent by the hub relay
///         through the spoke Controller's executeRemoteOperation, without the spoke's quorum.
///         Brakes only: any other message (an unfreeze, an unpause, anything else) is ignored
///         with an event, and the Controller refuses releases on this path as well. A release
///         always needs the spoke's own quorum, so the worst a forged or reordered message can do
///         is stop something that the spoke quorum can then restart.
contract SpokeComplianceReceiver is OApp {
    // Same numbering as IDRPController.OperationType.
    uint8 public constant FREEZE = 2;
    uint8 public constant PAUSE = 4;

    IRemoteOperations public immutable controller;

    event Applied(uint8 operation, address indexed subject, uint64 sequence);
    event Ignored(uint8 operation, address indexed subject, uint64 sequence);

    constructor(address endpoint_, address owner_, address controller_) OApp(endpoint_, owner_) Ownable(owner_) {
        controller = IRemoteOperations(controller_);
    }

    function _lzReceive(Origin calldata, bytes32, bytes calldata message, address, bytes calldata)
        internal
        override
    {
        (uint8 operation, address subject, uint64 seq) = abi.decode(message, (uint8, address, uint64));
        if (operation == FREEZE) {
            controller.executeRemoteOperation(IDRPController.OperationType.Freeze, subject);
        } else if (operation == PAUSE) {
            controller.executeRemoteOperation(IDRPController.OperationType.Pause, subject);
        } else {
            emit Ignored(operation, subject, seq);
            return;
        }
        emit Applied(operation, subject, seq);
    }
}
