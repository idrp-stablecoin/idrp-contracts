// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

// Test fixture, not deployed. An allowlist for the Stablecoin OFT's credit-redirect feature that
// mirrors the token's own rules: a recipient is allowed when the token would let it receive (not
// frozen, not sanctioned). With it, a delivery to a blocked recipient lands in an escrow instead
// of reverting and waiting.

import {IDRP, ISanctionsList} from "idrp/IDRP.sol";

contract ComplianceAllowlist {
    IDRP public immutable token;

    constructor(address token_) {
        token = IDRP(token_);
    }

    function isAllowlisted(address user) external view returns (bool) {
        if (token.frozen(user)) return false;
        address list = token.sanctionsList();
        return list == address(0) || !ISanctionsList(list).isSanctioned(user);
    }
}
