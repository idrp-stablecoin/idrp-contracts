// SPDX-License-Identifier: MIT
pragma solidity ^0.8.22;

import "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";

import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";

import "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlDefaultAdminRulesUpgradeable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/Initializable.sol";
import "@openzeppelin/contracts-upgradeable/proxy/utils/UUPSUpgradeable.sol";

// Interface for IDRP-specific functions
interface IIDRP {
    function mint(uint256 amount) external;

    function burn(address from, uint256 amount) external;

    function freeze(address account) external;

    function unfreeze(address account) external;

    function pause() external;

    function unpause() external;
}

contract IDRPController is
    Initializable,
    AccessControlDefaultAdminRulesUpgradeable,
    UUPSUpgradeable
{
    using SafeERC20 for IERC20;

    /// @dev Preserved storage namespace of the removed OwnableUpgradeable parent
    ///      (042026 audit finding MINOR-2). OZ Upgrades requires the namespace to
    ///      remain declared so v1→v2 layout comparison passes; the slot still
    ///      holds its legacy `_owner` value but is no longer read by any path.
    /// @custom:storage-location erc7201:openzeppelin.storage.Ownable
    struct OwnableStorageDeprecated {
        address _owner;
    }

    // Role definitions.
    // The four quorum-signer roles. DEFAULT_ADMIN_ROLE is a single holder managed
    // by AccessControlDefaultAdminRules, and is the role admin of all four.
    // keccak256("ADMIN_ROLE") was retired in v3 and grants nothing, but proxies
    // migrated from v2 can still hold members of it in storage. Never reuse that
    // identifier: those members would be accepted again. Remove a leftover member
    // with revokeRole, called by the default admin.
    bytes32 public constant OFFICER_ROLE = keccak256("OFFICER_ROLE");
    bytes32 public constant MANAGER_ROLE = keccak256("MANAGER_ROLE");
    bytes32 public constant DIRECTOR_ROLE = keccak256("DIRECTOR_ROLE");
    bytes32 public constant COMMISSIONER_ROLE = keccak256("COMMISSIONER_ROLE");

    address public idrpToken;
    // @dev Deprecated: nonce is no longer used. Replay protection is by operation identifier.
    uint256 public nonce;

    // Operation types
    enum OperationType {
        Mint,
        Burn,
        Freeze,
        Unfreeze,
        Pause,
        Unpause
    }

    // Quorum rule structure
    struct QuorumRule {
        uint256 minAmount;
        uint256 maxAmount;
        bytes32[] requiredRoles;
    }

    // Mapping of operation types to their quorum rules
    mapping(OperationType => QuorumRule[]) public quorumRules;

    // Executed-once records, keyed by keccak256(bytes(operationIdentifier)).
    //
    // Proxies that predate this version also hold EIP-712 digests here, written
    // by the previous scheme, and those entries are kept: they are the only
    // on-chain proof that an earlier operation ran. Nothing adds a digest any
    // more. A digest covers the deadline, so re-signing one identifier under a
    // later deadline produced a key that had never been seen — which is the
    // hole the identifier key closes.
    mapping(bytes32 => bool) public usedSignatures;

    // @dev Deprecated: no longer read. The EIP-712 domain is derived from the
    //      active chain ID in _domainSeparator(). Declared to keep the storage layout.
    bytes32 private DOMAIN_SEPARATOR;

    // Typehash for operation approvals - updated to use operationIdentifier instead of nonce
    bytes32 private constant OPERATION_TYPEHASH =
        keccak256(
            "Operation(address to,uint8 operationType,uint256 amount,string operationIdentifier,uint256 deadline)"
        );

    // Max deadline duration for operations
    uint256 public constant MAX_DEADLINE_DURATION = 7 days;

    // Bounds on signature verification work. A tier names at most 8 roles
    // (each quorum role twice); a call carries at most 32 signatures.
    uint256 public constant MAX_REQUIRED_ROLES = 8;
    uint256 public constant MAX_SIGNATURES = 32;

    // Role-mask bits for all four quorum roles (see _roleIndex).
    uint256 private constant ALL_ROLE_BITS = 15;

    // Upgrade timelock
    uint256 public constant UPGRADE_DELAY = 48 hours;
    uint256 public upgradeScheduledAt;
    address public scheduledImplementation;

    // Single-address upgrader (042026 audit finding MINOR-2: removed OwnableUpgradeable
    // in favour of an explicit, rotatable upgrader — same shape as IDRP.sol).
    // Appended at the end of storage so existing v1 proxies preserve their layout
    // on upgrade (slot is zero-initialized → migration runs via initializeV2).
    address public upgrader;

    // Pending state for the quorum-rule timelock. Changes to existing rules go
    // through schedule → wait UPGRADE_DELAY → apply. Appended at the end of
    // storage (UUPS-safe): existing proxies zero-initialize these.
    struct PendingQuorum {
        bool exists;
        uint256 scheduledAt;
        QuorumRule[] rules;
    }
    mapping(OperationType => PendingQuorum) private pendingQuorumRules;

    // v3 admin lives in ACDAR's ERC-7201 namespace (no sequential slot).
    // Initialised by `initializeV3` with revoke-then-init ordering — see
    // docs/design/no-defaultadmin-leftbehind.md §3.
    // Initial admin transfer delay (passed to ACDAR's __init):
    uint48 public constant DEFAULT_ADMIN_DELAY = 48 hours;

    // Events
    event OperationExecuted(
        OperationType indexed operationType,
        address indexed to,
        uint256 amount,
        string indexed operationIdentifier
    );
    // OperationExecuted only logs the keccak256 hash of its indexed string. This
    // event carries the readable identifier, indexed by that same hash.
    event OperationIdentifierRecorded(
        bytes32 indexed operationIdentifierHash,
        string operationIdentifier
    );
    event QuorumRulesUpdated(
        OperationType indexed operationType,
        uint256 rulesCount,
        address indexed updatedBy
    );
    // Lifecycle events for the quorum-rule timelock.
    event QuorumRulesScheduled(
        OperationType indexed operationType,
        uint256 rulesCount,
        uint256 executableAfter,
        address indexed scheduledBy
    );
    event QuorumRulesCancelled(
        OperationType indexed operationType,
        address indexed cancelledBy
    );
    event TokensWithdrawn(
        address indexed token,
        address indexed to,
        uint256 amount
    );
    event UpgradeScheduled(
        address indexed newImplementation,
        uint256 executableAfter
    );
    event UpgradeCancelled(
        address indexed newImplementation,
        address indexed cancelledBy
    );
    event UpgraderUpdated(
        address indexed oldUpgrader,
        address indexed newUpgrader
    );

    // Errors
    error NotUpgrader();

    // Modifiers
    modifier onlyUpgrader() {
        if (msg.sender != upgrader) revert NotUpgrader();
        _;
    }

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(
        address _idrpToken,
        address _safeAddress
    ) public initializer {
        __AccessControlDefaultAdminRules_init(DEFAULT_ADMIN_DELAY, _safeAddress);
        __UUPSUpgradeable_init();

        idrpToken = _idrpToken;

        upgrader = _safeAddress;
        emit UpgraderUpdated(address(0), _safeAddress);
    }

    /// @notice One-time migration for proxies originally deployed with OwnableUpgradeable.
    /// @dev Sets `upgrader` for existing v1 proxies whose slot is still zero.
    ///      Gated by DEFAULT_ADMIN_ROLE so an attacker cannot frontrun the
    ///      post-upgrade migration tx (042026 audit finding MINOR-1, mirrored on
    ///      controller for MINOR-2). The orphaned `_owner` slot in the OZ Ownable
    ///      ERC-7201 namespace is harmless — it is no longer read by any path.
    function initializeV2(
        address _upgrader
    ) external reinitializer(2) onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_upgrader != address(0), "Invalid upgrader");
        address oldUpgrader = upgrader;
        upgrader = _upgrader;
        emit UpgraderUpdated(oldUpgrader, _upgrader);
    }

    /// @notice One-time migration to the v3 (ACDAR) authority model.
    /// @dev Order is critical and pins the safety property documented in
    ///      docs/design/no-defaultadmin-leftbehind.md §3:
    ///        1. Revoke EVERY legacy DEFAULT_ADMIN_ROLE holder via the
    ///           inherited AccessControl machinery, BEFORE ACDAR is initialised.
    ///           At this point ACDAR's `defaultAdmin()` slot is still zero, so
    ///           the override's "clear current admin" branch is inert. Inherited
    ///           AccessControl._revokeRole clears each legacy holder cleanly.
    ///        2. Initialise ACDAR with the intended single admin. ACDAR's
    ///           `_grantRole` re-adds `_admin` to legacy storage AND sets
    ///           `_currentDefaultAdmin = _admin`. If `_admin` was in the
    ///           legacy list (the normal case), this re-grants it — net
    ///           result is exactly one DEFAULT_ADMIN_ROLE holder.
    ///        3. Rotate the upgrader slot if requested.
    ///
    ///      Gated by `onlyUpgrader`: production proxies have `upgrader =
    ///      0xb2480DF5...c1779` (v2 is deployed on all four mainnets per the
    ///      verified source in deployment/logs/contracts/). reinitializer(3)
    ///      itself blocks replay.
    /// @param _admin                       Intended single admin (ACDAR).
    /// @param _upgrader                    Updated upgrader address (may equal current).
    /// @param _legacyDefaultAdminHolders   Addresses currently holding DEFAULT_ADMIN_ROLE in legacy storage. Enumerate off-chain via event replay (scripts/list-default-admin-holders.ts).
    function initializeV3(
        address _admin,
        address _upgrader,
        address[] calldata _legacyDefaultAdminHolders
    ) external reinitializer(3) onlyUpgrader {
        require(_admin != address(0), "Invalid admin");
        require(_upgrader != address(0), "Invalid upgrader");

        // Step 1: revoke every legacy DEFAULT_ADMIN_ROLE holder.
        for (uint256 i = 0; i < _legacyDefaultAdminHolders.length; i++) {
            _revokeRole(DEFAULT_ADMIN_ROLE, _legacyDefaultAdminHolders[i]);
        }

        // Step 2: initialise ACDAR with the intended single admin.
        __AccessControlDefaultAdminRules_init(DEFAULT_ADMIN_DELAY, _admin);

        // Step 3: rotate upgrader if requested.
        if (_upgrader != upgrader) {
            address oldUpgrader = upgrader;
            upgrader = _upgrader;
            emit UpgraderUpdated(oldUpgrader, _upgrader);
        }
    }

    /// @notice Rotate the single upgrader address. Gated by ACDAR DEFAULT_ADMIN_ROLE.
    function setUpgrader(address _upgrader) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(_upgrader != address(0), "Invalid upgrader");
        address oldUpgrader = upgrader;
        upgrader = _upgrader;
        emit UpgraderUpdated(oldUpgrader, _upgrader);
    }


    // Quorum-rule management. First-time setup (no rules yet for an op type)
    // applies instantly via setQuorumRules. Any CHANGE to an op type that already
    // has rules must go through scheduleQuorumRules → wait UPGRADE_DELAY →
    // applyQuorumRules; cancelQuorumRules aborts a pending change.

    // Validates ranges are contiguous: start at 0, no gaps, end at type(uint256).max.
    // Every tier must require at least one signature, and only the four quorum
    // roles can be required: any other role could never be signed for.
    function _validateQuorumRules(QuorumRule[] memory rules) internal pure {
        require(rules.length > 0, "Rules cannot be empty");

        for (uint256 i = 0; i < rules.length; i++) {
            require(
                rules[i].minAmount < rules[i].maxAmount,
                "Invalid range"
            );
            bytes32[] memory roles = rules[i].requiredRoles;
            require(roles.length > 0, "Rule has no required roles");
            require(roles.length <= MAX_REQUIRED_ROLES, "Too many required roles");
            for (uint256 j = 0; j < roles.length; j++) {
                require(_roleIndex(roles[j]) < 4, "Unknown quorum role");
            }
            if (i == 0) {
                require(rules[i].minAmount == 0, "First rule must start at 0");
            } else {
                require(
                    rules[i].minAmount == rules[i - 1].maxAmount,
                    "Gap between rules"
                );
            }
        }
        require(
            rules[rules.length - 1].maxAmount == type(uint256).max,
            "Last rule must cover max amount"
        );
    }

    function _writeQuorumRules(
        OperationType operationType,
        QuorumRule[] calldata rules
    ) internal {
        delete quorumRules[operationType];
        for (uint256 i = 0; i < rules.length; i++) {
            quorumRules[operationType].push(rules[i]);
        }
        emit QuorumRulesUpdated(operationType, rules.length, msg.sender);
    }

    /// @notice Set quorum rules. First-time setup applies instantly; changing an
    ///         op type that already has rules is rejected and must use the
    ///         timelocked scheduleQuorumRules/applyQuorumRules path.
    function setQuorumRules(
        OperationType operationType,
        QuorumRule[] calldata rules
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(
            quorumRules[operationType].length == 0,
            "Rules exist: use schedule"
        );
        _validateQuorumRules(rules);
        _writeQuorumRules(operationType, rules);
    }

    /// @notice Schedule a CHANGE to existing quorum rules. Validates eagerly
    ///         (fail fast), then queues behind the UPGRADE_DELAY timelock.
    ///         An op type with no rules yet must use setQuorumRules, so a queued
    ///         change can never replace a first policy that was set after it.
    function scheduleQuorumRules(
        OperationType operationType,
        QuorumRule[] calldata rules
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        // Unpause uses the fixed combinations in verifyUnpauseSignatures, so a
        // new rule would be stored and never enforced.
        require(
            operationType != OperationType.Unpause,
            "Unpause quorum is fixed"
        );
        require(
            quorumRules[operationType].length > 0,
            "No active rules: use set"
        );
        _validateQuorumRules(rules);

        PendingQuorum storage pending = pendingQuorumRules[operationType];
        delete pending.rules;
        for (uint256 i = 0; i < rules.length; i++) {
            pending.rules.push(rules[i]);
        }
        pending.exists = true;
        pending.scheduledAt = block.timestamp;

        emit QuorumRulesScheduled(
            operationType,
            rules.length,
            block.timestamp + UPGRADE_DELAY,
            msg.sender
        );
    }

    /// @notice Apply a previously scheduled quorum-rule change once the timelock
    ///         has elapsed. Only `admin` (Safe) can finalise.
    function applyQuorumRules(
        OperationType operationType
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        PendingQuorum storage pending = pendingQuorumRules[operationType];
        require(pending.exists, "No pending quorum rules");
        require(
            block.timestamp >= pending.scheduledAt + UPGRADE_DELAY,
            "Timelock not expired"
        );
        // Re-check at apply time: a change queued by an earlier implementation
        // was validated by that implementation's rules, not these.
        _validateQuorumRules(pending.rules);

        delete quorumRules[operationType];
        uint256 len = pending.rules.length;
        for (uint256 i = 0; i < len; i++) {
            quorumRules[operationType].push(pending.rules[i]);
        }

        delete pendingQuorumRules[operationType];

        emit QuorumRulesUpdated(operationType, len, msg.sender);
    }

    /// @notice Cancel a pending (not-yet-applied) quorum-rule change.
    function cancelQuorumRules(
        OperationType operationType
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(pendingQuorumRules[operationType].exists, "No pending quorum rules");
        delete pendingQuorumRules[operationType];
        emit QuorumRulesCancelled(operationType, msg.sender);
    }

    /// @notice View a pending quorum-rule change (rules + when it becomes executable).
    function getPendingQuorumRules(
        OperationType operationType
    ) external view returns (bool exists, uint256 executableAfter, QuorumRule[] memory rules) {
        PendingQuorum storage pending = pendingQuorumRules[operationType];
        uint256 execAfter = pending.exists
            ? pending.scheduledAt + UPGRADE_DELAY
            : 0;
        return (pending.exists, execAfter, pending.rules);
    }

    // Main execution function - updated to use operationIdentifier instead of nonce
    function executeOperation(
        OperationType operationType,
        address to,
        uint256 amount,
        string calldata operationIdentifier,
        uint256 deadline,
        bytes[] calldata signatures
    ) external {
        // Ensure only admin, Officer, Manager, Director, or Commissioner can call this.
        // Behaviour-preserving across the v3 refactor: pre-v3 the Safe held both
        // DEFAULT_ADMIN_ROLE and ADMIN_ROLE and could submit; under ACDAR the
        // single DEFAULT_ADMIN_ROLE holder keeps that capability. Authorization
        // is still the quorum signatures verified below — submission cannot
        // bypass the quorum.
        require(
            hasRole(DEFAULT_ADMIN_ROLE, msg.sender) ||
                hasRole(OFFICER_ROLE, msg.sender) ||
                hasRole(MANAGER_ROLE, msg.sender) ||
                hasRole(DIRECTOR_ROLE, msg.sender) ||
                hasRole(COMMISSIONER_ROLE, msg.sender),
            "Caller does not have the required role"
        );

        require(signatures.length <= MAX_SIGNATURES, "Too many signatures");

        // Ensure the operation is not expired
        require(block.timestamp <= deadline, "Operation expired");
        require(
            deadline <= block.timestamp + MAX_DEADLINE_DURATION,
            "Deadline too far"
        );

        // Validate 'to' parameter based on operation type
        if (
            operationType == OperationType.Mint ||
            operationType == OperationType.Pause ||
            operationType == OperationType.Unpause
        ) {
            require(to == address(0), "Invalid 'to' for this operation");
        } else {
            require(to != address(0), "Invalid target address");
        }

        // An empty identifier identifies nothing, and consuming it would burn
        // the key for every later caller.
        require(
            bytes(operationIdentifier).length > 0,
            "Operation identifier required"
        );

        // One execution per identifier, whatever the deadline or the parameters
        // signed alongside it. A reset re-opens the same identifier with a new
        // deadline, which is legitimate until the operation has actually run.
        bytes32 operationIdKey = keccak256(bytes(operationIdentifier));
        require(
            !usedSignatures[operationIdKey],
            "Operation identifier already used"
        );

        // Tier is chosen from the larger of the declared amount and the target's
        // balance: callers may escalate, never de-escalate.
        uint256 basis = amount;
        if (
            operationType == OperationType.Freeze ||
            operationType == OperationType.Unfreeze
        ) {
            uint256 bal = IERC20(idrpToken).balanceOf(to);
            if (bal > basis) basis = bal;
        }

        // Get the appropriate quorum rule for this operation and basis
        QuorumRule memory rule = getQuorumRule(operationType, basis);

        // Hash the operation data - using operationIdentifier instead of nonce
        bytes32 operationHash = getOperationHash(
            to,
            uint8(operationType),
            amount,
            operationIdentifier,
            deadline
        );

        // Operations executed under the previous scheme are recorded by digest
        // and carry no identifier key, so the check above cannot see them. Their
        // signatures stay submittable until their deadline passes, which is why
        // this stays: it closes that window without recording anything new.
        require(!usedSignatures[operationHash], "Operation already executed");

        // Verify signatures based on operation type
        if (operationType == OperationType.Unpause) {
            verifyUnpauseSignatures(operationHash, signatures);
        } else {
            verifySignatures(operationHash, rule.requiredRoles, signatures);
        }

        // Mark the operation as executed. Only the identifier is recorded: a
        // repeated digest implies a repeated identifier, so writing both would
        // pay twice for one fact.
        usedSignatures[operationIdKey] = true;

        // Execute the operation
        if (operationType == OperationType.Mint) {
            IIDRP(idrpToken).mint(amount);
        } else if (operationType == OperationType.Burn) {
            IIDRP(idrpToken).burn(to, amount);
        } else if (operationType == OperationType.Freeze) {
            IIDRP(idrpToken).freeze(to);
        } else if (operationType == OperationType.Unfreeze) {
            IIDRP(idrpToken).unfreeze(to);
        } else if (operationType == OperationType.Pause) {
            IIDRP(idrpToken).pause();
        } else if (operationType == OperationType.Unpause) {
            IIDRP(idrpToken).unpause();
        }

        emit OperationExecuted(operationType, to, amount, operationIdentifier);
        emit OperationIdentifierRecorded(
            keccak256(bytes(operationIdentifier)),
            operationIdentifier
        );
    }

    // Unpause accepts either of two fixed sets of three roles:
    //   1. officer + manager + director
    //   2. manager + director + commissioner
    // Each distinct signer fills at most one role.
    //
    // Verifies approval only. Replay is refused by the identifier check in
    // executeOperation, which is the sole caller — any new entry point that
    // verifies signatures must make that check itself.
    function verifyUnpauseSignatures(
        bytes32 operationHash,
        bytes[] calldata signatures
    ) internal view {
        (uint256[] memory masks, uint256 count) = _signerRoleMasks(
            operationHash,
            signatures,
            ALL_ROLE_BITS
        );
        bool validCombination =
            _canAssign(masks, count, [uint256(1), 1, 1, 0]) ||
            _canAssign(masks, count, [uint256(0), 1, 1, 1]);

        require(validCombination, "Invalid signature combination for unpause");
    }

    // Function to withdraw tokens that might be sent to this contract
    function withdrawToken(
        address token,
        address to,
        uint256 amount
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        require(to != address(0), "Invalid recipient address");
        IERC20(token).safeTransfer(to, amount);
        emit TokensWithdrawn(token, to, amount);
    }

    // Helper function to get the appropriate quorum rule
    function getQuorumRule(
        OperationType operationType,
        uint256 amount
    ) public view returns (QuorumRule memory) {
        QuorumRule[] storage rules = quorumRules[operationType];

        for (uint256 i = 0; i < rules.length; i++) {
            if (amount >= rules[i].minAmount && amount < rules[i].maxAmount) {
                return rules[i];
            }
        }

        revert("No matching quorum rule found");
    }

    // Whether this identifier has executed. Operations executed under the
    // previous scheme are recorded by digest only, so this returns false for
    // them; isOperationExecuted answers for both records.
    function isOperationIdentifierUsed(
        string calldata operationIdentifier
    ) external view returns (bool) {
        return usedSignatures[keccak256(bytes(operationIdentifier))];
    }

    /// @notice Whether this operation has executed, under either replay key.
    /// @dev    Two keys exist: the identifier, used from this version on, and
    ///         the EIP-712 digest, used by everything that ran before it. A
    ///         caller holding the executeOperation arguments can ask once
    ///         rather than rebuild the digest itself.
    function isOperationExecuted(
        address to,
        uint8 operationType,
        uint256 amount,
        string calldata operationIdentifier,
        uint256 deadline
    ) external view returns (bool) {
        if (usedSignatures[keccak256(bytes(operationIdentifier))]) return true;
        
        return
            usedSignatures[
                getOperationHash(
                    to,
                    operationType,
                    amount,
                    operationIdentifier,
                    deadline
                )
            ];
    }

    // Helper to get the EIP-712 hash for an operation - updated to use operationIdentifier
    function getOperationHash(
        address to,
        uint8 operationType,
        uint256 amount,
        string calldata operationIdentifier,
        uint256 deadline
    ) public view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(
                OPERATION_TYPEHASH,
                to,
                operationType,
                amount,
                keccak256(bytes(operationIdentifier)),
                deadline
            )
        );

        return
            keccak256(
                abi.encodePacked("\x19\x01", _domainSeparator(), structHash)
            );
    }

    // EIP-712 domain for the active chain ID and this proxy's address.
    function _domainSeparator() internal view returns (bytes32) {
        return
            keccak256(
                abi.encode(
                    keccak256(
                        "EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"
                    ),
                    keccak256(bytes("IDRPController")),
                    keccak256(bytes("1")),
                    block.chainid,
                    address(this)
                )
            );
    }

    // Verify that distinct signers can fill every required role, one role each.
    // A role listed twice needs two distinct signers holding it. The result does
    // not depend on the order of the signatures.
    //
    // Verifies approval only. Replay is refused by the identifier check in
    // executeOperation, which is the sole caller — any new entry point that
    // verifies signatures must make that check itself.
    function verifySignatures(
        bytes32 operationHash,
        bytes32[] memory requiredRoles,
        bytes[] calldata signatures
    ) internal view {
        uint256[4] memory need;
        uint256 roleBits = 0;
        for (uint256 i = 0; i < requiredRoles.length; i++) {
            uint256 index = _roleIndex(requiredRoles[i]);
            // Validation keeps other roles out of stored rules; never count one as met.
            require(
                index < 4,
                string(abi.encodePacked("Missing signature for role: ", requiredRoles[i]))
            );
            need[index]++;
            roleBits |= 1 << index;
        }

        (uint256[] memory masks, uint256 count) = _signerRoleMasks(
            operationHash,
            signatures,
            roleBits
        );

        // Name the first required role that has too few holders on its own.
        for (uint256 i = 0; i < requiredRoles.length; i++) {
            uint256 index = _roleIndex(requiredRoles[i]);
            require(
                _holders(masks, count, 1 << index) >= need[index],
                string(abi.encodePacked("Missing signature for role: ", requiredRoles[i]))
            );
        }
        // Roles that are each covered can still compete for the same signers.
        require(
            _canAssign(masks, count, need),
            "Signers cannot cover required roles"
        );
    }

    // Position of a quorum role in a role mask: officer 0, manager 1,
    // director 2, commissioner 3. Any other role returns 4.
    function _roleIndex(bytes32 role) internal pure returns (uint256) {
        if (role == OFFICER_ROLE) return 0;
        if (role == MANAGER_ROLE) return 1;
        if (role == DIRECTOR_ROLE) return 2;
        if (role == COMMISSIONER_ROLE) return 3;
        return 4;
    }

    // Recovers each signature once. For every distinct signer, returns a mask
    // of the quorum roles in `roleBits` that it holds. A repeated signer is
    // counted once.
    function _signerRoleMasks(
        bytes32 operationHash,
        bytes[] calldata signatures,
        uint256 roleBits
    ) internal view returns (uint256[] memory masks, uint256 count) {
        address[] memory signers = new address[](signatures.length);
        masks = new uint256[](signatures.length);

        for (uint256 i = 0; i < signatures.length; i++) {
            address signer = recoverSigner(operationHash, signatures[i]);

            bool repeated = false;
            for (uint256 j = 0; j < count; j++) {
                if (signers[j] == signer) {
                    repeated = true;
                    break;
                }
            }
            if (repeated) continue;

            uint256 mask = 0;
            if (roleBits & 1 != 0 && hasRole(OFFICER_ROLE, signer)) mask |= 1;
            if (roleBits & 2 != 0 && hasRole(MANAGER_ROLE, signer)) mask |= 2;
            if (roleBits & 4 != 0 && hasRole(DIRECTOR_ROLE, signer)) mask |= 4;
            if (roleBits & 8 != 0 && hasRole(COMMISSIONER_ROLE, signer)) mask |= 8;

            signers[count] = signer;
            masks[count] = mask;
            count++;
        }
    }

    // Number of signers holding at least one role in `roleSet`.
    function _holders(
        uint256[] memory masks,
        uint256 count,
        uint256 roleSet
    ) internal pure returns (uint256 holders) {
        for (uint256 i = 0; i < count; i++) {
            if (masks[i] & roleSet != 0) holders++;
        }
    }

    // True when distinct signers can be assigned one-to-one to the required
    // slots, where need[k] is the number of slots for role k. By Hall's
    // theorem this holds exactly when, for every set S of needed roles, the
    // signers holding at least one role in S are at least as many as the
    // slots of S. With four roles there are at most 15 sets to check.
    function _canAssign(
        uint256[] memory masks,
        uint256 count,
        uint256[4] memory need
    ) internal pure returns (bool) {
        uint256 neededBits = 0;
        for (uint256 k = 0; k < 4; k++) {
            if (need[k] > 0) neededBits |= 1 << k;
        }
        for (uint256 roleSet = 1; roleSet <= ALL_ROLE_BITS; roleSet++) {
            if (roleSet & ~neededBits != 0) continue;
            uint256 slots = 0;
            for (uint256 k = 0; k < 4; k++) {
                if (roleSet & (1 << k) != 0) slots += need[k];
            }
            if (_holders(masks, count, roleSet) < slots) return false;
        }
        return true;
    }

    // Helper to recover the signer of a signature
    function recoverSigner(
        bytes32 hash,
        bytes calldata signature
    ) internal pure returns (address) {
        require(signature.length == 65, "Invalid signature length");

        bytes32 r;
        bytes32 s;
        uint8 v;

        assembly {
            r := calldataload(signature.offset)
            s := calldataload(add(signature.offset, 32))
            v := byte(0, calldataload(add(signature.offset, 64)))
        }

        if (v < 27) {
            v += 27;
        }

        require(v == 27 || v == 28, "Invalid signature 'v' value");

        // ecrecover returns address(0) when the values recover no signer.
        address signer = ecrecover(hash, v, r, s);
        require(signer != address(0), "Invalid signature");
        return signer;
    }

    // Quorum roles are held by accounts that sign, so address(0) can never hold one.
    function _grantRole(
        bytes32 role,
        address account
    ) internal override returns (bool) {
        require(
            account != address(0) || _roleIndex(role) == 4,
            "Invalid signer address"
        );
        return super._grantRole(role, account);
    }

    // Schedule an upgrade with 48h timelock
    function scheduleUpgrade(
        address newImplementation
    ) external onlyUpgrader {
        require(
            newImplementation != address(0),
            "Invalid implementation address"
        );
        scheduledImplementation = newImplementation;
        upgradeScheduledAt = block.timestamp;
        emit UpgradeScheduled(
            newImplementation,
            block.timestamp + UPGRADE_DELAY
        );
    }

    // Cancel a scheduled upgrade
    function cancelUpgrade() external onlyUpgrader {
        address cancelled = scheduledImplementation;
        require(cancelled != address(0), "No pending upgrade");
        scheduledImplementation = address(0);
        upgradeScheduledAt = 0;
        emit UpgradeCancelled(cancelled, msg.sender);
    }

    // Override required by UUPSUpgradeable — enforces timelock
    function _authorizeUpgrade(
        address newImplementation
    ) internal override onlyUpgrader {
        require(
            newImplementation == scheduledImplementation,
            "Upgrade not scheduled"
        );
        require(
            block.timestamp >= upgradeScheduledAt + UPGRADE_DELAY,
            "Timelock not expired"
        );
        scheduledImplementation = address(0);
        upgradeScheduledAt = 0;
    }
}
