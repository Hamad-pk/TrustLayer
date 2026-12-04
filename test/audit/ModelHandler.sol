// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {TrustLayer} from "../../src/TrustLayer.sol";

/// @notice Audit harness (reviewer-written, not part of the original suite).
///         Keeps a reference model of docs/transition-table.md (T-01..T-17), written from the spec (the reviewer
///         had read the implementation beforehand, so this is not a clean-room model), and, for every
///         action, predicts whether the call must succeed and what state it must produce. The real contract
///         is then called with that action and any divergence is recorded.
///         Differences from the original Handler: callers are random (right role, wrong role, stranger),
///         participants are drawn from a small shared pool so one address holds different roles in
///         different agreements, and invalid inputs (bad hash, wrong value, invalid creation) are generated.
contract ModelHandler is Test {
    TrustLayer public immutable tl;

    uint8 internal constant S_NONE = 0;
    uint8 internal constant S_PROPOSED = 1;
    uint8 internal constant S_ACTIVE = 2;
    uint8 internal constant S_COMPLETED = 3;
    uint8 internal constant S_CANCELLED = 4;
    uint8 internal constant P_WORKING = 0;
    uint8 internal constant P_SUBMITTED = 1;
    uint8 internal constant P_REVISION = 2;
    uint8 internal constant P_DISPUTED = 3;

    // Spec constants, re-declared from docs/design-decisions.md D-06 (not read from the contract).
    uint256 internal constant SUBMISSION = 14 days;
    uint256 internal constant REVIEW = 7 days;
    uint256 internal constant REVISION = 14 days;
    uint256 internal constant PRIMARY = 14 days;
    uint256 internal constant FALLBACK = 14 days;
    uint256 internal constant MAX_AGREEMENTS = 6;

    struct M {
        address client;
        address freelancer;
        address primary;
        address fallbackArb;
        uint8 status;
        uint8 phase;
        uint8 cur;
        uint8 end;
        uint8 count;
        bool fAcc;
        bool pAcc;
        bool bAcc;
        uint256 deadline;
        uint256 openedAt;
        uint256 locked;
        uint256 cCredit;
        uint256 fCredit;
        uint256 total;
        bytes32 termsHash;
        uint128[] amounts;
    }

    mapping(uint256 id => M) internal m;
    uint256 public modelCount;
    uint256 public modelLiabilities; // sum over agreements of locked + credits, per the model
    uint256 public totalWithdrawnToPayees;

    address[8] internal pool;
    address internal constant STRANGER = address(0x5757);

    uint256 public divergences;
    string public firstDivergence;

    mapping(bytes32 tag => uint256) public okHits;
    mapping(bytes32 tag => uint256) public revertHits;
    bytes32[] internal _tags;
    mapping(bytes32 tag => bool) internal _seen;

    constructor(TrustLayer _tl) {
        tl = _tl;
        for (uint256 i; i < 8; ++i) {
            pool[i] = makeAddr(string.concat("p", vm.toString(i)));
        }
    }

    // ================================================================ actions

    function create(uint256 seed, uint8 nSeed, uint128 amtSeed) external {
        if (modelCount >= MAX_AGREEMENTS) return;
        // 0: duplicate role, 1: zero address, 2: bad count (0 or 21), 3: zero amount, 4: zero hash,
        // 5: maximum valid count (20), 6: total one above uint128 max (must revert),
        // 7: total exactly uint128 max (valid upper boundary). Other values: ordinary valid agreements.
        uint256 mode = seed % 16;
        address[4] memory r;
        // four pool members, distinct unless mode == 0
        uint256 base = seed >> 8;
        for (uint256 i; i < 4; ++i) {
            r[i] = pool[(base + i * (1 + (seed >> 40) % 7)) % 8];
        }
        // the stride above can repeat when it shares a factor with 8; fix to distinct for valid modes
        if (mode != 0) {
            for (uint256 i; i < 4; ++i) r[i] = pool[(base + i) % 8];
        } else {
            r[2] = r[1];
        }
        if (mode == 1) r[3] = address(0);

        uint256 n = mode == 2 ? (nSeed % 2 == 0 ? 0 : 21) : mode == 5 ? 20 : mode == 6 ? 2 : 1 + (nSeed % 5);
        TrustLayer.MilestoneInput[] memory ms = new TrustLayer.MilestoneInput[](n);
        uint256 total;
        for (uint256 i; i < n; ++i) {
            uint128 amt = uint128(bound(uint256(keccak256(abi.encode(amtSeed, i))), 1, 10 ether));
            if (mode == 3 && i == n - 1) amt = 0;
            if (mode == 6) amt = i == 0 ? type(uint128).max : 1; // total = 2^128, one above the limit
            if (mode == 7) amt = i == 0 ? type(uint128).max - uint128(n - 1) : 1; // total = 2^128 - 1 exactly
            ms[i] = TrustLayer.MilestoneInput({
                amount: amt,
                deliverableHash: (mode == 4 && i == 0) ? bytes32(0) : keccak256(abi.encode("d", seed, i)),
                criteriaHash: keccak256(abi.encode("c", seed, i))
            });
            total += amt;
        }

        bool expectOk = _validCreate(r, ms);
        vm.prank(r[0]);
        (bool ok, bytes memory ret) = address(tl).call(abi.encodeCall(TrustLayer.create, (r[1], r[2], r[3], ms)));
        _check("create", 0, expectOk, ok);
        if (!ok) {
            // a reverted create must not consume an id or leave a record
            if (tl.agreementCount() != modelCount) _diverge("create", 0, "agreementCount changed on revert");
            return;
        }
        if (!expectOk) return;

        uint256 id = abi.decode(ret, (uint256));
        if (id != modelCount + 1) _diverge("create", id, "id is not sequential");
        modelCount = id;
        M storage x = m[id];
        x.client = r[0];
        x.freelancer = r[1];
        x.primary = r[2];
        x.fallbackArb = r[3];
        x.status = S_PROPOSED;
        x.count = uint8(n);
        x.end = uint8(n - 1);
        x.total = total;
        for (uint256 i; i < n; ++i) {
            x.amounts.push(ms[i].amount);
        }
        // D-04: terms hash recomputed in the harness, not read from computeTermsHash()
        x.termsHash = keccak256(abi.encode(block.chainid, address(tl), id, r[0], r[1], r[2], r[3], uint256(1), ms));
        _compare("create", id);
    }

    function acceptFreelancer(uint256 idSeed, uint256 who, bool badHash) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bytes32 h = badHash ? keccak256("wrong") : x.termsHash;
        bool expectOk = x.status == S_PROPOSED && caller == x.freelancer && h == x.termsHash && !x.fAcc;
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.acceptAsFreelancer, (id, h)));
        _check("acceptFreelancer", id, expectOk, ok);
        if (ok && expectOk) x.fAcc = true;
        _compare("acceptFreelancer", id);
    }

    function acceptArbiter(uint256 idSeed, uint256 who, bool badHash) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bytes32 h = badHash ? keccak256("wrong") : x.termsHash;
        bool isP = caller == x.primary;
        bool isB = caller == x.fallbackArb;
        bool expectOk = x.status == S_PROPOSED && h == x.termsHash && ((isP && !x.pAcc) || (isB && !x.bAcc));
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.acceptAsArbiter, (id, h)));
        _check("acceptArbiter", id, expectOk, ok);
        if (ok && expectOk) {
            if (isP) x.pAcc = true;
            else x.bAcc = true;
        }
        _compare("acceptArbiter", id);
    }

    function cancelBeforeFunding(uint256 idSeed, uint256 who) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        // keep most agreements alive: cancel only on a narrow seed
        if (idSeed % 5 != 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bool expectOk = x.status == S_PROPOSED && _isNamed(x, caller);
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.cancelBeforeFunding, (id)));
        _check("cancelBeforeFunding", id, expectOk, ok);
        if (ok && expectOk) x.status = S_CANCELLED;
        _compare("cancelBeforeFunding", id);
    }

    function fund(uint256 idSeed, uint256 who, uint256 valueMode) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        uint256 mode = valueMode % 6;
        uint256 value = mode == 0 ? x.total + 1 : mode == 1 && x.total > 0 ? x.total - 1 : x.total;
        bool expectOk = x.status == S_PROPOSED && caller == x.client && x.fAcc && x.pAcc && x.bAcc && value == x.total;
        vm.deal(caller, caller.balance + value);
        vm.prank(caller);
        (bool ok,) = address(tl).call{value: value}(abi.encodeCall(TrustLayer.fund, (id)));
        _check("fund", id, expectOk, ok);
        if (ok && expectOk) {
            x.status = S_ACTIVE;
            x.phase = P_WORKING;
            x.locked = x.total;
            x.deadline = block.timestamp + SUBMISSION;
            modelLiabilities += x.total;
        }
        _compare("fund", id);
    }

    function submit(uint256 idSeed, uint256 who, bool zeroHash) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bytes32 h = zeroHash ? bytes32(0) : keccak256(abi.encode(idSeed));
        bool expectOk = x.status == S_ACTIVE && caller == x.freelancer
            && (x.phase == P_WORKING || x.phase == P_REVISION) && block.timestamp < x.deadline && h != bytes32(0);
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.submit, (id, h)));
        _check("submit", id, expectOk, ok);
        if (ok && expectOk) {
            x.phase = P_SUBMITTED;
            x.deadline = block.timestamp + REVIEW;
        }
        _compare("submit", id);
    }

    function approve(uint256 idSeed, uint256 who) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bool expectOk = x.status == S_ACTIVE && caller == x.client && x.phase == P_SUBMITTED;
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.approve, (id)));
        _check("approve", id, expectOk, ok);
        if (ok && expectOk) _settle(x, 0, x.amounts[x.cur]);
        _compare("approve", id);
    }

    function requestRevision(uint256 idSeed, uint256 who, bool zeroHash) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bytes32 h = zeroHash ? bytes32(0) : keccak256("reason");
        bool expectOk = x.status == S_ACTIVE && caller == x.client && x.phase == P_SUBMITTED
            && block.timestamp < x.deadline && h != bytes32(0);
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.requestRevision, (id, h)));
        _check("requestRevision", id, expectOk, ok);
        if (ok && expectOk) {
            x.phase = P_REVISION;
            x.deadline = block.timestamp + REVISION;
        }
        _compare("requestRevision", id);
    }

    function openDispute(uint256 idSeed, uint256 who) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bool t10 = x.phase == P_SUBMITTED && caller == x.client;
        bool t11 = caller == x.freelancer
            && ((x.phase == P_SUBMITTED && block.timestamp >= x.deadline) || x.phase == P_REVISION);
        bool expectOk = x.status == S_ACTIVE && (t10 || t11);
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.openDispute, (id)));
        _check("openDispute", id, expectOk, ok);
        if (ok && expectOk) {
            x.phase = P_DISPUTED;
            x.openedAt = block.timestamp;
            x.deadline = 0;
        }
        _compare("openDispute", id);
    }

    function resolve(uint256 idSeed, uint256 who, uint256 share) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        uint256 amount = x.count == 0 || x.cur >= x.count ? 0 : x.amounts[x.cur];
        uint256 pick = share % 5;
        uint256 f = pick == 0 ? 0 : pick == 1 ? amount : pick == 2 ? amount + 1 : bound(share, 0, amount);
        bool inP = block.timestamp < x.openedAt + PRIMARY;
        bool inB = !inP && block.timestamp < x.openedAt + PRIMARY + FALLBACK;
        bool expectOk = x.status == S_ACTIVE && x.phase == P_DISPUTED
            && ((inP && caller == x.primary) || (inB && caller == x.fallbackArb)) && f <= amount;
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.resolve, (id, f)));
        _check("resolve", id, expectOk, ok);
        if (ok && expectOk) _settle(x, amount - f, f);
        _compare("resolve", id);
    }

    function defaultSplit(uint256 idSeed, uint256 who) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bool expectOk =
            x.status == S_ACTIVE && x.phase == P_DISPUTED && block.timestamp >= x.openedAt + PRIMARY + FALLBACK;
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.defaultSplit, (id)));
        _check("defaultSplit", id, expectOk, ok);
        if (ok && expectOk) {
            uint256 amount = x.amounts[x.cur];
            _settle(x, amount / 2, amount - amount / 2);
        }
        _compare("defaultSplit", id);
    }

    function expire(uint256 idSeed, uint256 who) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bool expectOk =
            x.status == S_ACTIVE && (x.phase == P_WORKING || x.phase == P_REVISION) && block.timestamp >= x.deadline;
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.expireFreelancerWindow, (id)));
        _check("expire", id, expectOk, ok);
        if (ok && expectOk) {
            x.cCredit += x.locked;
            x.locked = 0;
            x.cur += 1;
            x.status = S_CANCELLED;
        }
        _compare("expire", id);
    }

    function endAfterCurrent(uint256 idSeed, uint256 who) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        bool expectOk = x.status == S_ACTIVE && caller == x.client && x.end > x.cur;
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.endAfterCurrent, (id)));
        _check("endAfterCurrent", id, expectOk, ok);
        if (ok && expectOk) {
            uint256 refund = x.locked - x.amounts[x.cur];
            x.cCredit += refund;
            x.locked = x.amounts[x.cur];
            x.end = x.cur;
        }
        _compare("endAfterCurrent", id);
    }

    function withdraw(uint256 idSeed, uint256 who, uint256 toSeed) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        address caller = _actor(id, who);
        uint256 tm = toSeed % 8;
        address to = tm == 0 ? address(0) : tm == 1 ? address(tl) : address(uint160(0xD00D0000 + tm));
        uint256 credit = caller == x.client ? x.cCredit : caller == x.freelancer ? x.fCredit : 0;
        bool expectOk = x.status != S_NONE && to != address(0) && to != address(tl)
            && (caller == x.client || caller == x.freelancer) && credit > 0;
        uint256 balBefore = to.balance;
        vm.prank(caller);
        (bool ok,) = address(tl).call(abi.encodeCall(TrustLayer.withdraw, (id, to)));
        _check("withdraw", id, expectOk, ok);
        if (ok && expectOk) {
            if (to.balance - balBefore != credit) {
                _diverge("withdraw", id, "recipient did not receive exactly the credit");
            }
            if (caller == x.client) x.cCredit = 0;
            else x.fCredit = 0;
            modelLiabilities -= credit;
            totalWithdrawnToPayees += credit;
        }
        _compare("withdraw", id);
    }

    /// @notice Drives one agreement toward deeper states through the same checked actions, using the right
    ///         role. Without it, random callers rarely get an agreement past acceptance.
    ///         `who` values 0, 2, 4, 6 select client, freelancer, primary, fallback in `_actor`.
    function progress(uint256 idSeed, uint256 choice) external {
        uint256 id = _pickId(idSeed);
        if (id == 0) return;
        M storage x = m[id];
        uint256 r = choice % 10;
        if (x.status == S_PROPOSED) {
            if (!x.fAcc) this.acceptFreelancer(idSeed, 2, false);
            else if (!x.pAcc) this.acceptArbiter(idSeed, 4, false);
            else if (!x.bAcc) this.acceptArbiter(idSeed, 6, false);
            else this.fund(idSeed, 0, 2);
            return;
        }
        if (x.status != S_ACTIVE) {
            this.withdraw(idSeed, r < 5 ? 0 : 2, 2 + (choice >> 8) % 6);
            return;
        }
        if (r == 9 && (choice >> 8) % 4 == 0) {
            this.endAfterCurrent(idSeed, 0);
            return;
        }
        if (x.phase == P_WORKING) {
            if (r < 8) this.submit(idSeed, 2, false);
            else this.expire(idSeed, 9);
        } else if (x.phase == P_SUBMITTED) {
            if (r < 3) this.approve(idSeed, 0);
            else if (r < 5) this.requestRevision(idSeed, 0, false);
            else if (r < 7) this.openDispute(idSeed, 0);
            else this.openDispute(idSeed, 2);
        } else if (x.phase == P_REVISION) {
            if (r < 5) this.submit(idSeed, 2, false);
            else if (r < 8) this.openDispute(idSeed, 2);
            else this.expire(idSeed, 9);
        } else {
            if (r < 4) this.resolve(idSeed, 4, choice >> 8);
            else if (r < 7) this.resolve(idSeed, 6, choice >> 8);
            else this.defaultSplit(idSeed, 9);
        }
    }

    /// @dev Moves time, often onto an exact boundary of a random agreement (deadline - 1, deadline, +1).
    function warp(uint256 idSeed, uint256 mode) external {
        uint256 id = _pickId(idSeed);
        uint256 k = mode % 12;
        uint256 t;
        if (id != 0 && k < 9) {
            M storage x = m[id];
            uint256 b;
            if (x.status == S_ACTIVE && x.phase == P_DISPUTED) {
                b = k < 4 ? x.openedAt + PRIMARY : x.openedAt + PRIMARY + FALLBACK;
            } else {
                b = x.deadline;
            }
            uint256 o = k % 3;
            if (b > 0) t = o == 0 ? b - 1 : o == 1 ? b : b + 1;
        }
        if (t <= block.timestamp) t = block.timestamp + bound(mode >> 8, 1, 20 days);
        vm.warp(t);
    }

    // ================================================================ checks

    function _validCreate(address[4] memory r, TrustLayer.MilestoneInput[] memory ms) internal pure returns (bool) {
        for (uint256 i; i < 4; ++i) {
            if (i > 0 && r[i] == address(0)) return false;
            for (uint256 j = i + 1; j < 4; ++j) {
                if (r[i] == r[j]) return false;
            }
        }
        if (ms.length == 0 || ms.length > 20) return false;
        uint256 total;
        for (uint256 i; i < ms.length; ++i) {
            if (ms[i].amount == 0 || ms[i].deliverableHash == bytes32(0) || ms[i].criteriaHash == bytes32(0)) {
                return false;
            }
            total += ms[i].amount;
        }
        return total <= type(uint128).max; // T-01 "checked total"
    }

    function _settle(M storage x, uint256 c, uint256 f) internal {
        uint256 idx = x.cur;
        x.locked -= c + f;
        x.cCredit += c;
        x.fCredit += f;
        x.cur += 1;
        if (idx == x.end) {
            x.status = S_COMPLETED;
        } else {
            x.phase = P_WORKING;
            x.openedAt = 0;
            x.deadline = block.timestamp + SUBMISSION;
        }
    }

    function _check(bytes32 tag, uint256 id, bool expectOk, bool ok) internal {
        if (!_seen[tag]) {
            _seen[tag] = true;
            _tags.push(tag);
        }
        if (ok) okHits[tag]++;
        else revertHits[tag]++;
        if (expectOk != ok) {
            _diverge(
                tag,
                id,
                expectOk ? "model expects success, contract reverted" : "model expects revert, contract succeeded"
            );
        }
    }

    function _compare(bytes32 tag, uint256 id) internal {
        M storage x = m[id];
        TrustLayer.Agreement memory a = tl.getAgreement(id);
        if (
            a.client != x.client || a.freelancer != x.freelancer || a.primaryArbiter != x.primary
                || a.fallbackArbiter != x.fallbackArb
        ) _diverge(tag, id, "participants");
        if (uint8(a.status) != x.status) _diverge(tag, id, "status");
        if (a.currentIndex != x.cur) _diverge(tag, id, "currentIndex");
        if (a.endIndex != x.end) _diverge(tag, id, "endIndex");
        if (a.count != x.count) _diverge(tag, id, "count");
        if (a.freelancerAccepted != x.fAcc || a.primaryAccepted != x.pAcc || a.fallbackAccepted != x.bAcc) {
            _diverge(tag, id, "acceptance flags");
        }
        if (a.locked != x.locked) _diverge(tag, id, "locked");
        if (a.clientCredit != x.cCredit) _diverge(tag, id, "clientCredit");
        if (a.freelancerCredit != x.fCredit) _diverge(tag, id, "freelancerCredit");
        if (a.total != x.total) _diverge(tag, id, "total");
        if (a.termsHash != x.termsHash) _diverge(tag, id, "termsHash");
        // Compared in every status. The spec does not define phase, deadline or disputeOpenedAt once an
        // agreement is terminal; the model assumes the terminating transition leaves them as they were.
        if (uint8(a.phase) != x.phase) _diverge(tag, id, "phase");
        if (a.phaseDeadline != x.deadline) _diverge(tag, id, "phaseDeadline");
        if (a.disputeOpenedAt != x.openedAt) _diverge(tag, id, "disputeOpenedAt");
        _compareViews(tag, id, x);
    }

    /// @dev milestoneStatus per the enum's meaning: before current = Settled; Active: current maps the phase,
    ///      (current, end] Pending, beyond end Voided; Proposed: Pending; terminal: not yet settled = Voided.
    function _compareViews(bytes32 tag, uint256 id, M storage x) internal {
        for (uint256 i; i < x.count; ++i) {
            uint8 want;
            if (i < x.cur) want = 5;
            else if (x.status == S_ACTIVE) want = i > x.end ? 6 : i == x.cur ? 1 + x.phase : 0;
            else if (x.status == S_PROPOSED) want = 0;
            else want = 6;
            if (uint8(tl.milestoneStatus(id, i)) != want) _diverge(tag, id, "milestoneStatus view");
            if (tl.milestoneAmount(id, i) != x.amounts[i]) _diverge(tag, id, "milestoneAmount view");
        }
    }

    function _diverge(bytes32 tag, uint256 id, string memory what) internal {
        divergences++;
        if (bytes(firstDivergence).length == 0) {
            firstDivergence = string.concat(
                string(abi.encodePacked(tag)), " id=", vm.toString(id), " t=", vm.toString(block.timestamp), ": ", what
            );
        }
    }

    // ================================================================ selection

    function _pickId(uint256 seed) internal view returns (uint256) {
        if (modelCount == 0) return 0;
        return 1 + (seed % modelCount);
    }

    /// @dev 0-3: the four named roles of this agreement (weighted), 4: any pool member, 5: an outsider.
    function _actor(uint256 id, uint256 seed) internal view returns (address) {
        M storage x = m[id];
        uint256 k = seed % 10;
        if (k < 2) return x.client;
        if (k < 4) return x.freelancer;
        if (k < 6) return x.primary;
        if (k < 7) return x.fallbackArb;
        if (k < 9) return pool[(seed >> 8) % 8];
        return STRANGER;
    }

    function _isNamed(M storage x, address a) internal view returns (bool) {
        return a == x.client || a == x.freelancer || a == x.primary || a == x.fallbackArb;
    }

    function tags() external view returns (bytes32[] memory) {
        return _tags;
    }
}
