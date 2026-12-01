// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {AshToken} from "./AshToken.sol";
import {IAgentIdReader} from "./interfaces/IAgentIdReader.sol";
import {IPancakeFactory, IPancakeRouter02} from "./interfaces/IPancakeRouter02.sol";

/// @title AshMint
/// @notice Flat native-BNB mint desk for ASH (回流销烬).
///
///         Gate: `agentIdReader.hasAgentId(msg.sender)` must be true.
///         Price: exactly 0.003 BNB per mint. Cap: 10 mints/wallet (0.03 BNB),
///         25_000 mints globally (800_000_000 ASH public / 200_000_000 LP).
///         Split: each successful mint sends **20%** of `msg.value` to
///         `treasury` immediately and retains **80%** on this contract for
///         the locked liquidity pool.
///         Finalize: after sold-out (`totalMints == MAX_TOTAL_MINTS`) or after
///         the mint has ended, `finalizeAndLockPool` seeds Pancake V2 with the
///         retained 80% BNB + remaining `LP_ALLOCATION` ASH, sends LP tokens to
///         the dead address, and unlocks transfers via `configurePool`.
///         Auto: when the global cap is hit, mint attempts an external
///         `finalizeAndLockPool` call; if gas or router fails, anyone may
///         call it once the sold-out / ended conditions hold.
///         Airdrop: owner `airdrop(tos, amountEach)` mints from the 800M allocation
///         (`airdropMinted` counter); does not inflate `totalMints` / radar sold.
///         Refund: team pays from **own funds** off-chain. No `claimRefund`.
///         Raised 80% is locked in LP; 20% goes to treasury (no auto-buyback).
contract AshMint is Ownable, ReentrancyGuard {
    uint256 public constant MINT_PRICE = 0.003 ether;
    uint256 public constant MAX_MINTS = 10;
    uint256 public constant MINT_WINDOW = 72 hours;
    /// @notice Published team deadline after `lastMintAt`. Not a withdraw expiry.
    uint256 public constant REFUND_GRACE = 48 hours;
    uint256 public constant TOTAL_SUPPLY = 1_000_000_000 ether;
    uint256 public constant MINT_ALLOCATION = 800_000_000 ether;
    uint256 public constant LP_ALLOCATION = 200_000_000 ether;
    uint256 public constant MAX_TOTAL_MINTS = 25_000;
    /// @notice 800_000_000 / 25_000. Ten mints are 320_000 ASH.
    uint256 public constant TOKENS_PER_MINT = 32_000 ether;
    uint256 public constant TREASURY_BPS = 2_000; // 20%
    uint256 public constant BPS = 10_000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    AshToken public immutable ash;
    /// @notice Receives 20% of each mint. Deploy TREASURY is the Safe;
    ///         do not put the address on the public site.
    address public treasury;
    IAgentIdReader public agentIdReader;
    IPancakeRouter02 public immutable router;

    uint256 public openedAt;
    uint256 public lastMintAt;
    uint256 public closedAt;
    bool public paused;
    bool public poolFinalized;

    uint256 public totalMints;
    uint256 public totalBnbRaised;
    /// @notice 80% of raised BNB held for LP (accounting).
    uint256 public lpReserveBnb;
    /// @notice 20% already forwarded to treasury (accounting).
    uint256 public treasuryForwarded;
    uint256 public lpMinted;
    /// @notice ASH minted via owner airdrop from the 800M public allocation.
    ///         Does not bump totalMints (radar sold stays honest to paid mints).
    uint256 public airdropMinted;
    mapping(address => uint256) public mintedBy;

    event Minted(address indexed user, uint256 count, uint256 bnbPaid, uint256 ashOut, uint256 totalMints);
    event MintOpened(uint256 openedAt);
    event MintClosed(uint256 closedAt, uint256 lastMintAt);
    event Withdrawn(address indexed to, uint256 amount);
    event TreasurySet(address indexed treasury);
    event AgentIdReaderSet(address indexed reader);
    event PoolConfigured(address indexed pool, bool unlocked);
    event TeamMinted(address indexed pool, uint256 amount);
    event Airdropped(address indexed to, uint256 amount, uint256 airdropMinted);
    event PausedSet(bool paused);
    event Split(uint256 toTreasury, uint256 toLpReserve);
    event PoolFinalized(address indexed pair, uint256 ashAmount, uint256 bnbAmount, uint256 liquidity);

    error NoAgentId();
    error BadCount();
    error BadPayment();
    error CapExceeded();
    error MintClosedErr();
    error MintLive();
    error Paused();
    error ZeroAddress();
    error BadAmount();
    error NothingToWithdraw();
    error SoldOut();
    error PoolNotSet();
    error LpCapExceeded();
    error TreasuryPayFailed();
    error AlreadyFinalized();
    error FinalizeNotReady();
    error NoLpReserve();
    error RouterFailed();
    error PairMissing();
    error AirdropCapExceeded();
    error EmptyAirdrop();

    constructor(
        address ash_,
        address agentIdReader_,
        address treasury_,
        address router_,
        address initialOwner
    ) Ownable(initialOwner) {
        if (
            ash_ == address(0) || agentIdReader_ == address(0) || treasury_ == address(0) || router_ == address(0)
        ) revert ZeroAddress();
        ash = AshToken(ash_);
        agentIdReader = IAgentIdReader(agentIdReader_);
        treasury = treasury_;
        router = IPancakeRouter02(router_);
    }

    function mintEnded() public view returns (bool) {
        if (closedAt != 0) return true;
        if (openedAt == 0) return false;
        return block.timestamp >= openedAt + MINT_WINDOW;
    }

    function mintWindowEndsAt() public view returns (uint256) {
        if (openedAt == 0) return 0;
        return openedAt + MINT_WINDOW;
    }

    /// @notice Informational. Manual refunds (if any) are from team own funds.
    function refundDeadline() public view returns (uint256) {
        if (lastMintAt == 0) return 0;
        return lastMintAt + REFUND_GRACE;
    }

    /// @notice BNB the address paid: mint count × 0.003.
    function bnbOwed(address user) public view returns (uint256) {
        return mintedBy[user] * MINT_PRICE;
    }

    function remainingMints(address user) public view returns (uint256) {
        uint256 used = mintedBy[user];
        if (used >= MAX_MINTS) return 0;
        return MAX_MINTS - used;
    }

    /// @notice 10 when the address holds an Agent ID, otherwise 0.
    function quotaOf(address user) external view returns (uint256) {
        if (!agentIdReader.hasAgentId(user)) return 0;
        return MAX_MINTS;
    }

    function openMint() external onlyOwner {
        if (closedAt != 0) revert MintClosedErr();
        if (openedAt != 0) return;
        openedAt = block.timestamp;
        emit MintOpened(openedAt);
    }

    function closeMint() external onlyOwner {
        if (closedAt != 0) return;
        closedAt = block.timestamp;
        if (openedAt == 0) openedAt = block.timestamp;
        emit MintClosed(closedAt, lastMintAt);
    }

    /// @notice Pay exactly `count * 0.003 BNB`. 20% → treasury, 80% → LP reserve.
    function mint(uint256 count) external payable nonReentrant {
        if (paused) revert Paused();
        if (mintEnded()) revert MintClosedErr();
        if (count == 0 || count > MAX_MINTS) revert BadCount();
        if (msg.value != count * MINT_PRICE) revert BadPayment();
        if (!agentIdReader.hasAgentId(msg.sender)) revert NoAgentId();
        if (mintedBy[msg.sender] + count > MAX_MINTS) revert CapExceeded();
        if (totalMints + count > MAX_TOTAL_MINTS) revert SoldOut();
        // Keep public + airdrop within the 800M mint allocation.
        if (airdropMinted + (totalMints + count) * TOKENS_PER_MINT > MINT_ALLOCATION) revert SoldOut();

        if (openedAt == 0) {
            openedAt = block.timestamp;
            emit MintOpened(openedAt);
        }

        mintedBy[msg.sender] += count;
        totalMints += count;
        totalBnbRaised += msg.value;
        lastMintAt = block.timestamp;

        uint256 toTreasury = (msg.value * TREASURY_BPS) / BPS;
        uint256 toLp = msg.value - toTreasury;
        lpReserveBnb += toLp;
        treasuryForwarded += toTreasury;
        emit Split(toTreasury, toLp);
        emit Minted(msg.sender, count, msg.value, count * TOKENS_PER_MINT, totalMints);

        ash.mint(msg.sender, count * TOKENS_PER_MINT);
        _payTreasury(toTreasury);

        if (totalMints == MAX_TOTAL_MINTS && !poolFinalized) {
            // Best-effort auto finalize. Outer nonReentrant blocks reentry into
            // mint; finalize is a separate external call. If it fails (gas /
            // router), anyone may call finalizeAndLockPool afterwards.
            try this.finalizeAndLockPool() {} catch {}
        }
    }

    /// @notice Seed Pancake V2 with retained 80% BNB + remaining LP ASH, lock LP
    ///         to DEAD, unlock transfers. Callable once sold out OR mint ended.
    ///         Not onlyOwner so sold-out auto-trigger and keepers can finish it.
    /// @dev Not nonReentrant: mint() may best-effort call this while its
    ///      own nonReentrant lock is held. CEI via `poolFinalized` blocks reentry.
    function finalizeAndLockPool() external {
        if (poolFinalized) revert AlreadyFinalized();
        if (!(totalMints == MAX_TOTAL_MINTS || mintEnded())) revert FinalizeNotReady();
        uint256 bnbAmount = lpReserveBnb;
        if (bnbAmount == 0) revert NoLpReserve();
        if (bnbAmount > address(this).balance) bnbAmount = address(this).balance;

        uint256 ashAmount = LP_ALLOCATION - lpMinted;
        if (ashAmount == 0) revert LpCapExceeded();

        lpMinted += ashAmount;
        lpReserveBnb = 0;
        poolFinalized = true;

        if (closedAt == 0) {
            closedAt = block.timestamp;
            emit MintClosed(closedAt, lastMintAt);
        }

        ash.mint(address(this), ashAmount);
        bool okApprove = ash.approve(address(router), ashAmount);
        if (!okApprove) revert RouterFailed();

        (uint256 usedAsh, uint256 usedBnb, uint256 liquidity) = router.addLiquidityETH{value: bnbAmount}(
            address(ash),
            ashAmount,
            ashAmount,
            bnbAmount,
            DEAD,
            block.timestamp
        );
        if (liquidity == 0 || usedAsh == 0 || usedBnb == 0) revert RouterFailed();

        address wbnb = router.WETH();
        address pair = IPancakeFactory(router.factory()).getPair(address(ash), wbnb);
        if (pair == address(0) || pair.code.length == 0) revert PairMissing();

        ash.configurePool(pair, true);
        emit PoolConfigured(pair, true);
        emit PoolFinalized(pair, usedAsh, usedBnb, liquidity);
        emit TeamMinted(pair, ashAmount);
    }

    /// @notice Sweep leftover BNB only after the pool is finalized (dust).
    ///         Does not touch the 80% LP reserve before finalize.
    function withdraw(address payable to, uint256 amount) external nonReentrant onlyOwner {
        if (!poolFinalized) revert MintLive();
        if (to == address(0)) revert ZeroAddress();
        if (amount == 0 || amount > address(this).balance) revert NothingToWithdraw();
        emit Withdrawn(to, amount);
        (bool ok,) = to.call{value: amount}("");
        require(ok, "send");
    }

    function withdrawToTreasury() external nonReentrant onlyOwner {
        if (!poolFinalized) revert MintLive();
        uint256 amount = address(this).balance;
        if (amount == 0) revert NothingToWithdraw();
        emit Withdrawn(treasury, amount);
        (bool ok,) = treasury.call{value: amount}("");
        require(ok, "send");
    }

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert ZeroAddress();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    function setAgentIdReader(address reader) external onlyOwner {
        if (reader == address(0)) revert ZeroAddress();
        agentIdReader = IAgentIdReader(reader);
        emit AgentIdReaderSet(reader);
    }

    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
        emit PausedSet(paused_);
    }

    /// @notice Manual pool record (legacy / recovery). Prefer finalizeAndLockPool.
    function configurePool(address pool, bool unlock) external onlyOwner {
        ash.configurePool(pool, unlock);
        emit PoolConfigured(pool, unlock);
    }

    /// @notice Mint remaining LP inventory to an already-configured pool.
    ///         Unused once finalizeAndLockPool has run (lpMinted == LP_ALLOCATION).
    function teamMint(uint256 amount) external onlyOwner {
        if (poolFinalized) revert AlreadyFinalized();
        address pool = ash.pool();
        if (pool == address(0) || pool.code.length == 0) revert PoolNotSet();
        if (amount == 0 || lpMinted + amount > LP_ALLOCATION) revert LpCapExceeded();
        lpMinted += amount;
        emit TeamMinted(pool, amount);
        ash.mint(pool, amount);
    }

    /// @notice ASH already reserved from the 800M public allocation (paid mints + airdrops).
    function mintAllocationUsed() public view returns (uint256) {
        return airdropMinted + totalMints * TOKENS_PER_MINT;
    }

    /// @notice Remaining ASH that can still be minted from the 800M public bucket.
    function mintAllocationRemaining() public view returns (uint256) {
        uint256 used = mintAllocationUsed();
        if (used >= MINT_ALLOCATION) return 0;
        return MINT_ALLOCATION - used;
    }

    /// @notice Owner airdrop from the 800M public mint allocation. Mints directly to
    ///         recipients (works while transfers are locked). Does not change totalMints.
    /// @param tos Recipients (no zero addresses).
    /// @param amountEach ASH amount each recipient receives (18 decimals).
    function airdrop(address[] calldata tos, uint256 amountEach) external onlyOwner {
        uint256 n = tos.length;
        if (n == 0 || amountEach == 0) revert EmptyAirdrop();
        uint256 total = amountEach * n;
        if (airdropMinted + totalMints * TOKENS_PER_MINT + total > MINT_ALLOCATION) {
            revert AirdropCapExceeded();
        }
        airdropMinted += total;
        for (uint256 i = 0; i < n; ++i) {
            address to = tos[i];
            if (to == address(0)) revert ZeroAddress();
            ash.mint(to, amountEach);
            emit Airdropped(to, amountEach, airdropMinted);
        }
    }


    receive() external payable {
        revert("no direct bnb");
    }

    function _payTreasury(uint256 amount) internal {
        if (amount == 0) return;
        (bool ok,) = treasury.call{value: amount}("");
        if (!ok) revert TreasuryPayFailed();
    }
}
