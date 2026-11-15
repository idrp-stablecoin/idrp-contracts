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

    function mintTo(address route, uint256 amount) external;
}

// Minimal LayerZero OFT types, ABI-identical to IOFT in @layerzerolabs/oft-evm.
struct SendParam {
    uint32 dstEid;
    bytes32 to;
    uint256 amountLD;
    uint256 minAmountLD;
    bytes extraOptions;
    bytes composeMsg;
    bytes oftCmd;
}

struct MessagingFee {
    uint256 nativeFee;
    uint256 lzTokenFee;
}

struct MessagingReceipt {
    bytes32 guid;
    uint64 nonce;
    MessagingFee fee;
}

struct OFTReceipt {
    uint256 amountSentLD;
    uint256 amountReceivedLD;
}

interface IOFT {
    function quoteSend(
        SendParam calldata sendParam,
        bool payInLzToken
    ) external view returns (MessagingFee memory);

    function send(
        SendParam calldata sendParam,
        MessagingFee calldata fee,
        address refundAddress
    ) external payable returns (MessagingReceipt memory, OFTReceipt memory);
}

/// @dev A mint route: forwards its whole balance over the bridge to a fixed
///      recipient on a fixed chain.
interface IBridgeForwarder {
    function quote() external view returns (MessagingFee memory);

    function forward() external payable returns (MessagingReceipt memory);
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
    // ADMIN_ROLE and DEFAULT_ADMIN_ROLE were removed in v3 (no-access-control
    // refactor); they collapsed to the single `admin` slot below. The four
    // quorum-signer roles remain in AccessControlUpgradeable because they have
    // many holders each (staff/executors); admin manages them via the overridden
    // grantRole/revokeRole entry points.
    bytes32 public constant OFFICER_ROLE = keccak256("OFFICER_ROLE");
    bytes32 public constant MANAGER_ROLE = keccak256("MANAGER_ROLE");
    bytes32 public constant DIRECTOR_ROLE = keccak256("DIRECTOR_ROLE");
    bytes32 public constant COMMISSIONER_ROLE = keccak256("COMMISSIONER_ROLE");

    address public idrpToken;
    // @dev Deprecated: nonce is no longer used. Replay protection is via usedSignatures[operationHash].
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

    // Mapping to track used signatures
    mapping(bytes32 => bool) public usedSignatures;

    // Domain separator for EIP-712
    bytes32 private DOMAIN_SEPARATOR;

    // Typehash for operation approvals - updated to use operationIdentifier instead of nonce
    bytes32 private constant OPERATION_TYPEHASH =
        keccak256(
            "Operation(address to,uint8 operationType,uint256 amount,string operationIdentifier,uint256 deadline)"
        );

    // Max deadline duration for operations
    uint256 public constant MAX_DEADLINE_DURATION = 7 days;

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

    // Cross-chain (LayerZero OFT, hub and spoke). All state lives in one
    // ERC-7201 namespace; no sequential slot is added.
    //   remoteReceiver — contract allowed to apply freeze and pause decided on
    //                    the hub (brakes only; releases need this chain's quorum).
    //   hub route      — where a spoke sends redemptions collected here: the
    //                    spoke's bridge adapter, the hub endpoint id, the hub
    //                    Controller and pre-built LayerZero executor options.
    /// @custom:storage-location erc7201:idrp.storage.ControllerBridge
    struct ControllerBridgeStorage {
        address remoteReceiver;
        address hubAdapter;
        uint32 hubEid;
        bytes32 hubController;
        bytes hubOptions;
    }

    // keccak256(abi.encode(uint256(keccak256("idrp.storage.ControllerBridge")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant CONTROLLER_BRIDGE_STORAGE_LOCATION =
        0xf88a922f9c9991fc0b4d4a08b9f46e46193b9f8b9e1d41fa96bf65b999838700;

    // Events
    event OperationExecuted(
        OperationType indexed operationType,
        address indexed to,
        uint256 amount,
        string indexed operationIdentifier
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
    event RemoteReceiverUpdated(
        address indexed oldReceiver,
        address indexed newReceiver
    );
    event RemoteOperationExecuted(
        OperationType indexed operationType,
        address indexed to
    );
    event HubRouteSet(
        address indexed adapter,
        uint32 hubEid,
        address indexed hubController,
        bytes options
    );
    event RedemptionsForwarded(bytes32 indexed guid, uint256 amount);

    // Errors
    error NotUpgrader();
    error NotRemoteReceiver();
    error RemoteOperationNotAllowed(OperationType operationType);
    error InvalidHubRoute();
    error HubRouteNotSet();
    error FeeTooLow(uint256 required, uint256 sent);
    error RefundFailed();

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

        DOMAIN_SEPARATOR = keccak256(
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

    // Validates ranges are contiguous: start at 0, no gaps, end at type(uint256).max
    function _validateQuorumRules(QuorumRule[] calldata rules) internal pure {
        require(rules.length > 0, "Rules cannot be empty");

        for (uint256 i = 0; i < rules.length; i++) {
            require(
                rules[i].minAmount < rules[i].maxAmount,
                "Invalid range"
            );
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
    function scheduleQuorumRules(
        OperationType operationType,
        QuorumRule[] calldata rules
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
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
        _checkSubmitter();

        // Ensure the operation is not expired
        _checkDeadline(deadline);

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

        // Quorum rule, operation hash, signatures, replay marking
        _verifyQuorum(
            operationType,
            to,
            amount,
            operationIdentifier,
            deadline,
            signatures
        );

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
    }

    // Caller gate shared by every quorum submission path.
    function _checkSubmitter() internal view {
        require(
            hasRole(DEFAULT_ADMIN_ROLE, msg.sender) ||
                hasRole(OFFICER_ROLE, msg.sender) ||
                hasRole(MANAGER_ROLE, msg.sender) ||
                hasRole(DIRECTOR_ROLE, msg.sender) ||
                hasRole(COMMISSIONER_ROLE, msg.sender),
            "Caller does not have the required role"
        );
    }

    function _checkDeadline(uint256 deadline) internal view {
        require(block.timestamp <= deadline, "Operation expired");
        require(
            deadline <= block.timestamp + MAX_DEADLINE_DURATION,
            "Deadline too far"
        );
    }

    // Rule lookup, EIP-712 hash, signature check and replay marking, shared by
    // executeOperation and the mint-route entry points.
    function _verifyQuorum(
        OperationType operationType,
        address to,
        uint256 amount,
        string calldata operationIdentifier,
        uint256 deadline,
        bytes[] calldata signatures
    ) internal {
        // Get the appropriate quorum rule for this operation and amount
        QuorumRule memory rule = getQuorumRule(operationType, amount);

        // Hash the operation data - using operationIdentifier instead of nonce
        bytes32 operationHash = getOperationHash(
            to,
            uint8(operationType),
            amount,
            operationIdentifier,
            deadline
        );

        // Verify signatures based on operation type
        if (operationType == OperationType.Unpause) {
            verifyUnpauseSignatures(operationHash, signatures);
        } else {
            verifySignatures(operationHash, rule.requiredRoles, signatures);
        }

        // Mark operation hash as used to prevent replay
        usedSignatures[operationHash] = true;
    }

    // ─────────────────────────────────────────────────────────────────────────
    // Cross-chain: mint routes (hub), redemptions to the hub (spoke), and
    // brakes decided on the hub (spoke)
    // ─────────────────────────────────────────────────────────────────────────

    /// @notice Quorum Mint into a registered mint route instead of the
    ///         depository. Same caller gate, deadline limits, Mint quorum rules
    ///         and signed struct as executeOperation; `to` is the route, so the
    ///         signers approve the destination. Anyone may then call the route's
    ///         forward().
    function executeMintTo(
        address route,
        uint256 amount,
        string calldata operationIdentifier,
        uint256 deadline,
        bytes[] calldata signatures
    ) external {
        _executeMintTo(route, amount, operationIdentifier, deadline, signatures);
    }

    /// @notice executeMintTo plus the route's bridge send, in one transaction:
    ///         if the send cannot go through, nothing is minted. The caller pays
    ///         the LayerZero fee; any excess is refunded.
    function executeMintAndBridge(
        address route,
        uint256 amount,
        string calldata operationIdentifier,
        uint256 deadline,
        bytes[] calldata signatures
    ) external payable returns (bytes32 guid) {
        _executeMintTo(route, amount, operationIdentifier, deadline, signatures);
        uint256 fee = IBridgeForwarder(route).quote().nativeFee;
        if (msg.value < fee) revert FeeTooLow(fee, msg.value);
        guid = IBridgeForwarder(route).forward{value: fee}().guid;
        _refund(msg.value - fee);
    }

    function _executeMintTo(
        address route,
        uint256 amount,
        string calldata operationIdentifier,
        uint256 deadline,
        bytes[] calldata signatures
    ) internal {
        _checkSubmitter();
        _checkDeadline(deadline);
        require(route != address(0), "Invalid target address");
        _verifyQuorum(
            OperationType.Mint,
            route,
            amount,
            operationIdentifier,
            deadline,
            signatures
        );
        IIDRP(idrpToken).mintTo(route, amount);
        emit OperationExecuted(
            OperationType.Mint,
            route,
            amount,
            operationIdentifier
        );
    }

    function _controllerBridgeStorage()
        private
        pure
        returns (ControllerBridgeStorage storage $)
    {
        assembly {
            $.slot := CONTROLLER_BRIDGE_STORAGE_LOCATION
        }
    }

    function remoteReceiver() external view returns (address) {
        return _controllerBridgeStorage().remoteReceiver;
    }

    /// @notice Set the contract that applies brakes decided on the hub.
    ///         address(0) switches the path off.
    function setRemoteReceiver(
        address receiver
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        ControllerBridgeStorage storage $ = _controllerBridgeStorage();
        emit RemoteReceiverUpdated($.remoteReceiver, receiver);
        $.remoteReceiver = receiver;
    }

    /// @notice Freeze or Pause on behalf of the hub, without this chain's
    ///         quorum. Brakes only: Unfreeze, Unpause and every other operation
    ///         are refused, so a release always needs this chain's own quorum.
    function executeRemoteOperation(
        OperationType operationType,
        address to
    ) external {
        address receiver = _controllerBridgeStorage().remoteReceiver;
        if (receiver == address(0) || msg.sender != receiver) {
            revert NotRemoteReceiver();
        }
        if (operationType == OperationType.Freeze) {
            IIDRP(idrpToken).freeze(to);
        } else if (operationType == OperationType.Pause) {
            IIDRP(idrpToken).pause();
        } else {
            revert RemoteOperationNotAllowed(operationType);
        }
        emit RemoteOperationExecuted(operationType, to);
    }

    /// @notice Fix where forwardRedemptionsToHub sends: this chain's bridge
    ///         adapter, the hub endpoint id, the hub Controller, and pre-built
    ///         LayerZero executor options for the delivery on the hub.
    function setHubRoute(
        address adapter,
        uint32 hubEid,
        address hubController,
        bytes calldata options
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (adapter == address(0) || hubController == address(0)) {
            revert InvalidHubRoute();
        }
        ControllerBridgeStorage storage $ = _controllerBridgeStorage();
        $.hubAdapter = adapter;
        $.hubEid = hubEid;
        $.hubController = bytes32(uint256(uint160(hubController)));
        $.hubOptions = options;
        emit HubRouteSet(adapter, hubEid, hubController, options);
    }

    function hubRoute()
        external
        view
        returns (
            address adapter,
            uint32 hubEid,
            address hubController,
            bytes memory options
        )
    {
        ControllerBridgeStorage storage $ = _controllerBridgeStorage();
        return (
            $.hubAdapter,
            $.hubEid,
            address(uint160(uint256($.hubController))),
            $.hubOptions
        );
    }

    function _hubSendParam(
        uint256 amount
    ) private view returns (SendParam memory) {
        ControllerBridgeStorage storage $ = _controllerBridgeStorage();
        return
            SendParam(
                $.hubEid,
                $.hubController,
                amount,
                amount,
                $.hubOptions,
                "",
                ""
            );
    }

    /// @notice LayerZero fee for forwarding `amount` to the hub Controller.
    function quoteForwardToHub(uint256 amount) external view returns (uint256) {
        return
            IOFT(_controllerBridgeStorage().hubAdapter)
                .quoteSend(_hubSendParam(amount), false)
                .nativeFee;
    }

    /// @notice Spoke redemptions: send IDRP that users transferred to this
    ///         Controller over the bridge to the hub Controller, where the hub
    ///         quorum burns it. The admin fixes the destination; the caller
    ///         chooses when and how much, and pays the LayerZero fee (any excess
    ///         is refunded).
    function forwardRedemptionsToHub(
        uint256 amount
    ) external payable returns (bytes32 guid) {
        _checkSubmitter();
        address adapter = _controllerBridgeStorage().hubAdapter;
        if (adapter == address(0)) revert HubRouteNotSet();

        SendParam memory p = _hubSendParam(amount);
        MessagingFee memory fee = IOFT(adapter).quoteSend(p, false);
        if (msg.value < fee.nativeFee) revert FeeTooLow(fee.nativeFee, msg.value);
        IERC20(idrpToken).forceApprove(adapter, amount);
        (MessagingReceipt memory receipt, ) = IOFT(adapter).send{
            value: fee.nativeFee
        }(p, fee, msg.sender);
        guid = receipt.guid;
        emit RedemptionsForwarded(guid, amount);
        _refund(msg.value - fee.nativeFee);
    }

    function _refund(uint256 excess) private {
        if (excess > 0) {
            (bool ok, ) = payable(msg.sender).call{value: excess}("");
            if (!ok) revert RefundFailed();
        }
    }

    // Specialized function to verify unpause signatures with OR logic
    // Each signer can only contribute to one role to prevent multi-role bypass
    function verifyUnpauseSignatures(
        bytes32 operationHash,
        bytes[] calldata signatures
    ) internal view {
        require(!usedSignatures[operationHash], "Operation hash already used");

        bool hasOfficer = false;
        bool hasManager = false;
        bool hasDirector = false;
        bool hasCommissioner = false;

        address[] memory seenSigners = new address[](signatures.length);
        uint256 seenCount = 0;

        for (uint256 i = 0; i < signatures.length; i++) {
            address signer = recoverSigner(operationHash, signatures[i]);

            // Check duplicate signer
            bool isDuplicate = false;
            for (uint256 j = 0; j < seenCount; j++) {
                if (seenSigners[j] == signer) {
                    isDuplicate = true;
                    break;
                }
            }
            if (isDuplicate) continue;

            seenSigners[seenCount] = signer;
            seenCount++;

            // Each signer only contributes to first matching role
            if (!hasOfficer && hasRole(OFFICER_ROLE, signer)) hasOfficer = true;
            else if (!hasManager && hasRole(MANAGER_ROLE, signer)) hasManager = true;
            else if (!hasDirector && hasRole(DIRECTOR_ROLE, signer)) hasDirector = true;
            else if (!hasCommissioner && hasRole(COMMISSIONER_ROLE, signer)) hasCommissioner = true;
        }

        // Check for valid combinations:
        // 1. officer + manager + director
        // 2. manager + director + commissioner
        bool validCombination =
            (hasOfficer && hasManager && hasDirector) ||
            (hasManager && hasDirector && hasCommissioner);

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
                abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, structHash)
            );
    }

    // Verify that all required signatures are present and valid
    // Each signer can only satisfy one role to prevent multi-role bypass
    function verifySignatures(
        bytes32 operationHash,
        bytes32[] memory requiredRoles,
        bytes[] calldata signatures
    ) internal view {
        require(!usedSignatures[operationHash], "Operation hash already used");

        address[] memory usedSigners = new address[](requiredRoles.length);
        uint256 usedCount = 0;

        // For each required role, verify at least one signature from that role is present
        for (uint256 i = 0; i < requiredRoles.length; i++) {
            bool roleSignatureFound = false;
            bytes32 role = requiredRoles[i];

            for (uint256 j = 0; j < signatures.length; j++) {
                address recoveredSigner = recoverSigner(
                    operationHash,
                    signatures[j]
                );

                // Check if this signer was already used for another role
                bool alreadyUsed = false;
                for (uint256 k = 0; k < usedCount; k++) {
                    if (usedSigners[k] == recoveredSigner) {
                        alreadyUsed = true;
                        break;
                    }
                }

                if (!alreadyUsed && hasRole(role, recoveredSigner)) {
                    usedSigners[usedCount] = recoveredSigner;
                    usedCount++;
                    roleSignatureFound = true;
                    break;
                }
            }

            require(
                roleSignatureFound,
                string(abi.encodePacked("Missing signature for role: ", role))
            );
        }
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

        return ecrecover(hash, v, r, s);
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
