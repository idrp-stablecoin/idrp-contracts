// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Entry point for the `lz` build profile: LayerZero's two adapters, unchanged.
//   OFTLockUnlock   — hub lockbox; holds the IDRP that backs every spoke.
//   OFTBurnSelfMint — spoke adapter; calls IDRP.bridgeBurn(uint256) and
//                     IDRP.bridgeMint(address,uint256).
import {OFTLockUnlock} from "@layerzerolabs/console-oft-evm-contracts/contracts/OFTLockUnlock.sol";
import {OFTBurnSelfMint} from "@layerzerolabs/console-oft-evm-contracts/contracts/OFTBurnSelfMint.sol";
