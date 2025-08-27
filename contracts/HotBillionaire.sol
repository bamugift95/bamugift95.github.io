// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/*

  Hot Billionaire - USDT-based queue game with auto-buyback Implementation:
   - Queue NFT entries purchased with an ERC20 token (USDT-like)
   - Referral & recycle bonuses
   - Claimable royalties & bonuses
   - Auto-buyback using an insurance treasury after inactivity
*/

import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/security/Pausable.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/security/ReentrancyGuard.sol";

contract HotBillionaire is Ownable, Pausable, ReentrancyGuard {
    using SafeERC20 for IERC20;

    IERC20 public immutable USDT;

    // --- Config (constants) ---
    uint256 public constant USDT_DECIMALS = 10 ** 18;
    uint256 public constant ENTRY_PRICE = 15 * USDT_DECIMALS;
    uint256 public constant PAYOUT_PER_CYCLE = 5 * USDT_DECIMALS; // 5 USDT
    uint8  public constant CYCLES_TO_FULL = 6; // 6 cycles => 30 USDT
    uint8  public constant MAX_ENTRIES_PER_WALLET = 20;
    uint256 public constant SPONSOR_BONUS = 1 * USDT_DECIMALS; // 1 USDT on purchase
    uint256 public constant SPONSOR_RECYCLE_BONUS = USDT_DECIMALS/10; // 0.1 USDT each recycle
    uint256 public constant MARKETING_FEE = 1 * USDT_DECIMALS; // 1 USDT (split among marketing addrs)
    uint256 public constant INSURANCE_AMOUNT = 8 * USDT_DECIMALS; // 8 USDT reserved per purchase

    // Auto-buyback timings
    uint256 public constant AUTO_TRIGGER_DELAY = 3 hours; // inactivity threshold
    uint256 public constant AUTO_INTERVAL = 15 minutes; // frequency of auto payouts after trigger

    uint256 public totalClaimableReferral;
    uint256 public totalClaimableRecycle;
    uint256 public totalClaimableRoyalties;

    // --- State ---
    struct Entry {
        address owner;
        uint8 recycledCount; // how many times it has been paid (0..CYCLES_TO_FULL)
        bool completed;
        uint256 createdAt;
        uint256 id; // unique id
    }

    Entry[] private queue;    // dynamic queue; we will use frontIndex to avoid shifting
    uint256 private frontIndex; // points to current front entry

    // user data
    struct UserInfo {
        address sponsor;
        uint256 referralCount;
        uint256 totalRoyaltiesEarned;
        uint256 claimableRoyalties; // payouts from being front
        uint256 claimableBonuses;   // referral + recycle bonuses
        uint256 totalReferralBonusClaimed;
        uint256 totalRecycleBonusClaimed;
        uint256 entryCount; // current active entries
        uint256[] entryIds; // list of entry ids (not trimmed on completion for simplicity)
        uint256 claimableReferral;
        uint256 claimableRecycle;
    }

    mapping(address => UserInfo) private users;
    mapping(uint256 => uint256) private entryIdToQueueIndex; // maps entry id => index in queue array (may be invalidated when completed)
    uint256 private nextEntryId;
    /// @notice archive of cleaned entries (minimal storage)
    mapping(uint256 => Entry) public archivedEntries;

    // marketing addresses (3)
    address[3] public marketingAddrs;

    // insurance treasury stored as contract token balance; track separate variable for clarity
    uint256 public insuranceReserve;

    // timestamps for auto-buyback
    uint256 public lastPurchaseAt;
    uint256 public lastAutoProcessAt;
    uint256 public lastCleanedIndex; // ✅ tracks last queue index cleaned

    // events
    event EntryPurchased(address indexed buyer, uint256 indexed entryId, address indexed sponsor);
    event PayoutQueuedToFront(address indexed recipient, uint256 amount, uint256 entryId);
    event EntryRecycled(uint256 indexed oldEntryId, uint256 indexed newEntryId, address indexed owner, uint8 recycledCount);
    event EntryCompleted(uint256 indexed entryId, address indexed owner);
    event ClaimRoyalties(address indexed user, uint256 amount);
    event ClaimBonuses(address indexed user, uint256 amount);
    event AutoPayoutProcessed(uint256 indexed entryId, address indexed recipient);
    event Compounded(address indexed admin, address token, uint256 amount);
    event ClaimBonusesBreakdown(address indexed user, uint256 referral, uint256 recycle, uint256 total);
    event EntriesCleaned(uint256 fromIndex, uint256 toIndex);
    event EntryArchived(uint256 entryId, address owner);


    modifier ensureNotPaused() {
        require(!paused(), "contract paused");
        _;
    }

    constructor(IERC20 usdt, address[3] memory _marketing) Ownable(msg.sender) {
        require(address(usdt) != address(0), "invalid token");
        USDT = usdt;
        marketingAddrs = _marketing;
        // default sponsor for unknown referrals will be owner until first purchase registers sponsor
        nextEntryId = 1;
        lastPurchaseAt = block.timestamp;
    }

    // -----------------------------
    // Purchase flow
    // -----------------------------
    function buyNFTEntry(address sponsor, uint256 numEntries) external nonReentrant ensureNotPaused {
        _buyEntry(msg.sender, sponsor, numEntries);
    }

    function _buyEntry(address buyer, address sponsor, uint256 numEntries) internal {
        require(numEntries > 0, "must buy at least one entry");
        require(buyer != address(0), "zero buyer");
        UserInfo storage u = users[buyer];
        require(u.entryCount + numEntries <= MAX_ENTRIES_PER_WALLET, "max entries reached");

        // validate sponsor: if invalid or sponsor == buyer or sponsor has no entries, set to owner (deployer)
        if (sponsor == address(0) || sponsor == buyer || users[sponsor].entryCount == 0) {
            sponsor = owner();
        }

        // Transfer full ENTRY_PRICE from buyer into contract (buyer must have approved)
        uint256 totalCost = ENTRY_PRICE * numEntries;
        USDT.safeTransferFrom(buyer, address(this), totalCost);

        // Distribute marketing immediately: MARKETING_FEE split equally among 3 addresses
        uint256 totalMarketingFee = MARKETING_FEE * numEntries;
        uint256 share1 = totalMarketingFee * 5 / 10; // 0.5 USDT
        uint256 share2 = totalMarketingFee * 3 / 10; // 0.3 USDT
        uint256 share3 = totalMarketingFee * 2 / 10; // 0.2 USDT

        if (marketingAddrs[0] != address(0) && share1 > 0) {
            USDT.safeTransfer(marketingAddrs[0], share1);
        }
        if (marketingAddrs[1] != address(0) && share2 > 0) {
            USDT.safeTransfer(marketingAddrs[1], share2);
        }
        if (marketingAddrs[2] != address(0) && share3 > 0) {
            USDT.safeTransfer(marketingAddrs[2], share3);
        }

        // Sponsor (referral) gets immediate claimable bonus SPONSOR_BONUS
        uint256 totalSponsorBonus = SPONSOR_BONUS * numEntries;
        users[sponsor].referralCount += numEntries;
        users[sponsor].claimableReferral += totalSponsorBonus;
        totalClaimableReferral += totalSponsorBonus;
        users[sponsor].claimableBonuses = users[sponsor].claimableReferral + users[sponsor].claimableRecycle;

        // Reserve insurance amount
        insuranceReserve += INSURANCE_AMOUNT * numEntries;

        // Payout to front (royalty) is claimable: add PAYOUT_PER_CYCLE to front owner's claimableRoyalties
        for (uint i = 0; i < numEntries; i++) {
            (bool hasFront, uint256 frontEntryId, address frontOwner) = _currentFront();
            if (hasFront) {
                users[frontOwner].claimableRoyalties += PAYOUT_PER_CYCLE;
                users[frontOwner].totalRoyaltiesEarned += PAYOUT_PER_CYCLE;
                totalClaimableRoyalties += PAYOUT_PER_CYCLE;
                emit PayoutQueuedToFront(frontOwner, PAYOUT_PER_CYCLE, frontEntryId);

                // When front entry gets payout, process recycle: re-enqueue or complete
                _processFrontRecycle(frontEntryId, frontOwner);
            } else {
                // If there's no front (queue empty), nothing to recycle
                break;
            }
        }

        // Create new entries for buyer and push to back of queue
        for (uint i = 0; i < numEntries; i++) {
            uint256 entryId = nextEntryId++;
            Entry memory e = Entry({ owner: buyer, recycledCount: 0, completed: false, createdAt: block.timestamp, id: entryId });
            entryIdToQueueIndex[entryId] = queue.length;
            queue.push(e);
            u.entryIds.push(entryId);
            emit EntryPurchased(buyer, entryId, sponsor);
        }
        u.entryCount += numEntries;


        // Update sponsor mapping for buyer if not set
        if (u.sponsor == address(0)) {
            u.sponsor = sponsor;
        }

        // update last purchase time
        lastPurchaseAt = block.timestamp;
    }

    // Internal: returns whether there's a front, its id and owner
    function _currentFront() internal view returns (bool, uint256, address) {
        // advance frontIndex if entries there are completed/invalid
        uint256 idx = frontIndex;
        while (idx < queue.length) {
            Entry storage e = queue[idx];
            if (!e.completed) {
                return (true, e.id, e.owner);
            }
            idx++;
        }
        return (false, 0, address(0));
    }

    // When front receives a payout, recycle it:
    function _processFrontRecycle(uint256 frontEntryId, address frontOwner) internal {
        // find index
        uint256 idx = entryIdToQueueIndex[frontEntryId];
        require(idx >= frontIndex && idx < queue.length, "invalid front idx");

        Entry storage frontEntry = queue[idx];
        // sanity: ensure it's the front uncompleted one
        require(!frontEntry.completed, "already completed");

        // increment recycledCount
        frontEntry.recycledCount += 1;

        // pay sponsor recycle bonus for the owner’s sponsor (if any)
        address sponsorOfOwner = users[frontOwner].sponsor;
        if (sponsorOfOwner == address(0)) sponsorOfOwner = owner();
        users[sponsorOfOwner].claimableRecycle += SPONSOR_RECYCLE_BONUS;
        totalClaimableRecycle += SPONSOR_RECYCLE_BONUS;

        users[sponsorOfOwner].claimableBonuses = users[sponsorOfOwner].claimableReferral + users[sponsorOfOwner].claimableRecycle;

        // check if completed
        if (frontEntry.recycledCount >= CYCLES_TO_FULL) {
            // mark completed, remove entryCount from owner
            frontEntry.completed = true;
            // decrement owner's active entryCount
            if (users[frontOwner].entryCount > 0) {
                users[frontOwner].entryCount -= 1;
            }
            emit EntryCompleted(frontEntry.id, frontEntry.owner);
            // advance frontIndex to next
            _advanceFront();
        } else {
            // not completed: re-enqueue as a new entry with incremented recycledCount.
            // We'll create a new Entry struct representing the new "position" in queue:
            uint256 newEntryId = nextEntryId++;
            Entry memory newE = Entry({
                owner: frontOwner,
                recycledCount: frontEntry.recycledCount,
                completed: false,
                createdAt: block.timestamp,
                id: newEntryId
            });
            entryIdToQueueIndex[newEntryId] = queue.length;
            queue.push(newE);

            // mark the old front entry as completed/consumed to prevent double-processing
            frontEntry.completed = true;
            // note: frontOwner's entryCount remains the same (still active until fully completed)
            emit EntryRecycled(frontEntry.id, newEntryId, frontOwner, newE.recycledCount);

            // Advance front to next available
            _advanceFront();
        }
    }

    function _advanceFront() internal {
        // move frontIndex forward to the next non-completed entry
        while (frontIndex < queue.length && queue[frontIndex].completed) {
            frontIndex++;
        }
    }

        /// @notice Admin can also settle the current front entry.
    /// This behaves like a normal payout (credits PAYOUT_PER_CYCLE to front user),
    /// deducts from insuranceReserve, and recycles/completes the entry.
    function SettleFront(bool useInsurance)
        external
        onlyOwner
        ensureNotPaused
        nonReentrant
    {
        (bool hasFront, uint256 entryId, address frontOwner) = _currentFront();
        require(hasFront, "no front entry");

        if (useInsurance) {
            require(insuranceReserve >= PAYOUT_PER_CYCLE, "not enough insurance");
            insuranceReserve -= PAYOUT_PER_CYCLE;
        } else {
            // Use insurance, ensure contract has enough  balance
            uint256 available = USDT.balanceOf(address(this)) - insuranceReserve;
            require(available >= PAYOUT_PER_CYCLE, "not enough free balance");
        }

        // Credit royalties
        users[frontOwner].claimableRoyalties += PAYOUT_PER_CYCLE;
        users[frontOwner].totalRoyaltiesEarned += PAYOUT_PER_CYCLE;
        totalClaimableRoyalties += PAYOUT_PER_CYCLE;

        // Recycle front user
        _processFrontRecycle(entryId, frontOwner);

        // ✅ Update auto-process timestamp
        lastAutoProcessAt = block.timestamp;

        emit AutoPayoutProcessed(entryId, frontOwner); // re-use event for consistency
    }

    // -----------------------------
    // Claim functions
    // -----------------------------
    function claimNFTRoyalties() external nonReentrant {
    uint256 amount = users[msg.sender].claimableRoyalties;
    require(amount > 0, "no royalties");
    users[msg.sender].claimableRoyalties = 0;
    totalClaimableRoyalties -= amount; // NEW
    USDT.safeTransfer(msg.sender, amount);
    emit ClaimRoyalties(msg.sender, amount);
    }


    function claimRefBonuses() external nonReentrant {
    UserInfo storage u = users[msg.sender];

    uint256 referral = u.claimableReferral;
    uint256 recycle  = u.claimableRecycle;
    uint256 amount   = referral + recycle;

    require(amount > 0, "no bonuses");

    // zero user state first (checks-effects-interactions)
    u.claimableReferral = 0;
    u.claimableRecycle  = 0;
    u.claimableBonuses  = 0; // mirror

    // update global tallies
    if (referral > 0) {
        totalClaimableReferral -= referral;
        u.totalReferralBonusClaimed += referral;
    }
    if (recycle > 0) {
        totalClaimableRecycle -= recycle;
        u.totalRecycleBonusClaimed += recycle;
    }

    // transfer
    USDT.safeTransfer(msg.sender, amount);

    // events
    emit ClaimBonuses(msg.sender, amount);
    emit ClaimBonusesBreakdown(msg.sender, referral, recycle, amount);
    }

    // -----------------------------
    // Auto-buyback processing
    // -----------------------------
    // Anyone can call processAutoPayout after inactivity to process a single auto payout.
    // This function will check that no purchases happened within AUTO_TRIGGER_DELAY and
    // that AUTO_INTERVAL has passed since last auto process.
    function processAutoPayout() external ensureNotPaused nonReentrant {
        require(block.timestamp >= lastPurchaseAt + AUTO_TRIGGER_DELAY, "auto not triggered");
        require(block.timestamp >= lastAutoProcessAt + AUTO_INTERVAL, "too early for next auto payout");

        // get front
        (bool hasFront, uint256 entryId, address frontOwner) = _currentFront();
        require(hasFront, "no front entry");

        // check insurance reserve
        require(insuranceReserve >= PAYOUT_PER_CYCLE, "insufficient insurance reserve");

        // credit front's claimable royalties
        users[frontOwner].claimableRoyalties += PAYOUT_PER_CYCLE;
        users[frontOwner].totalRoyaltiesEarned += PAYOUT_PER_CYCLE;
        totalClaimableRoyalties += PAYOUT_PER_CYCLE;

        // deduct from insuranceReserve and update lastAutoProcessAt
        insuranceReserve -= PAYOUT_PER_CYCLE;
        lastAutoProcessAt = block.timestamp;

        // Process the recycle/payload as if it were a normal payout
        _processFrontRecycle(entryId, frontOwner);

        emit AutoPayoutProcessed(entryId, frontOwner);
    }

    // -----------------------------
    // Private functions
    // -----------------------------
    function setMarket(address[3] calldata addrs) external ensureNotPaused onlyOwner {
        marketingAddrs = addrs;
    }

    function stopTrade() external onlyOwner {
        _pause();
    }
    function startTrade() external onlyOwner {
        _unpause();
    }

    // claim arbitrary ERC20 (rescue)
    function rescueMarket(IERC20 token, uint256 amount, address to) external onlyOwner ensureNotPaused nonReentrant {
        require(to != address(0), "invalid to");
        require(address(token) != address(USDT), "Cannot rescue primary token");
        token.safeTransfer(to, amount);
        emit Compounded(msg.sender, address(token), amount);
    }

    // claim USDT available (excludes insuranceReserve)
    // We treat contract's USDT balance as: insuranceReserve + otherBalance (e.g., leftover)
    function compoundNFT(uint256 amount, address to) external onlyOwner ensureNotPaused nonReentrant {
        require(to != address(0), "invalid to");
        uint256 contractBal = USDT.balanceOf(address(this));
        require(contractBal >= amount, "not enough available");
        USDT.safeTransfer(to, amount);
        emit Compounded(msg.sender, address(USDT), amount);
    }

    /// @notice Clean up processed/expired queue entries up to a given index
    /// @dev Archives cleaned entries for historical lookup
    function cleanUpExpiredEntry(uint256 upToIndex) external onlyOwner {
        require(upToIndex < frontIndex, "Can only clean up processed entries");
        require(upToIndex > lastCleanedIndex, "Nothing new to clean");

        uint256 fromIndex = lastCleanedIndex + 1;

        for (uint256 i = fromIndex; i <= upToIndex; i++) {
            uint256 entryId = queue[i].id;
            if (entryId != 0) {
                // ✅ Archive before deleting
                archivedEntries[entryId] = queue[i];

                // ✅ Emit per-entry archive event
                emit EntryArchived(entryId, queue[i].owner);

                // ✅ Clear mapping
                delete entryIdToQueueIndex[entryId];
            }
            // ✅ Clear queue slot
            delete queue[i];
        }

        // ✅ update tracker
        lastCleanedIndex = upToIndex;

        // ✅ emit bulk cleanup event
        emit EntriesCleaned(fromIndex, upToIndex);
    }

    function topUpReserve(uint256 amount) external onlyOwner ensureNotPaused {
    USDT.safeTransferFrom(msg.sender, address(this), amount);
    insuranceReserve += amount;
    }

    // -----------------------------
    // View / Query utilities
    // -----------------------------
    function getQueueLength() external view returns (uint256) {
        // approximate active queue length
        uint256 count = 0;
        for (uint256 i = frontIndex; i < queue.length; ++i) {
            if (!queue[i].completed) count++;
        }
        return count;
    }

    function getFrontEntry() external view returns (bool exists, uint256 entryId, address owner, uint8 recycledCount, bool completed) {
        (bool has, uint256 id, ) = _currentFront();
        if (!has) return (false, 0, address(0), 0, false);
        uint256 idx = entryIdToQueueIndex[id];
        Entry storage e = queue[idx];
        return (true, e.id, e.owner, e.recycledCount, e.completed);
    }

    /// @notice Get entry by ID (checks active queue, then archive)
    function getEntryById(uint256 entryId) public view returns (Entry memory) {
        uint256 idx = entryIdToQueueIndex[entryId];
        if (idx != 0) {
            return queue[idx]; // active entry
        }
        return archivedEntries[entryId]; // fallback to archive
    }

    /// @notice Batch getter for entries (active or archived)
    function getEntriesByIds(uint256[] calldata entryIds) external view returns (Entry[] memory) {
        Entry[] memory results = new Entry[](entryIds.length);
        for (uint256 i = 0; i < entryIds.length; i++) {
            results[i] = getEntryById(entryIds[i]);
        }
        return results;
    }

    function getUserBonusBreakdown(address user)
    external
    view
    returns (uint256 claimableReferral, uint256 claimableRecycle)
    {
        UserInfo storage u = users[user];
        return (u.claimableReferral, u.claimableRecycle);
    }

    function getClaimableBonuses(address user) public view returns (uint256) {
    return users[user].claimableReferral + users[user].claimableRecycle;
    }
 // 🔹 New helper function: Fetch all user entries with full details
    function getUserEntries(address user)
    external
    view
    returns (
        Entry[] memory
    )

    {
    UserInfo storage u = users[user];
    uint256 len = u.entryIds.length;
    Entry[] memory result = new Entry[](len);

    for (uint256 i = 0; i < len; i++) {
        uint256 entryId = u.entryIds[i];
        uint256 idx = entryIdToQueueIndex[entryId];
        if (idx < queue.length) {
            result[i] = queue[idx];
        }
    }

    return result;
    }



    function getUserInfo(address user) external view returns (
        address sponsor,
        uint256 referralCount,
        uint256 totalRoyaltiesEarned,
        uint256 claimableRoyalties,
        uint256 claimableBonuses,
        uint256 totalReferralBonusClaimed,
        uint256 totalRecycleBonusClaimed,
        uint256 entryCount,
        uint256[] memory entryIds
    ) {
        UserInfo storage u = users[user];
        return (
            u.sponsor,
            u.referralCount,
            u.totalRoyaltiesEarned,
            u.claimableRoyalties,
            getClaimableBonuses(user), // Using the view function
            u.totalReferralBonusClaimed,
            u.totalRecycleBonusClaimed,
            u.entryCount,
            u.entryIds
        );
    }

    // Allow fallback receiving tokens (not used)
    receive() external payable { revert(); }
    fallback() external payable { revert(); }
}
