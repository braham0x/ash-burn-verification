// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title AshToken
/// @notice ASH (回流销烬) ERC-20. Wallet-to-wallet transfers stay locked until
///         the mint desk configures an official pool and unlocks them. Minting
///         and moves by the minter or the configured pool stay allowed so the
///         team can hand inventory to a pool they fund themselves.
///         Mint proceeds are not required to create that pool. There is no
///         privileged burnFrom — holders' balances cannot be burned by minter.
contract AshToken is ERC20, Ownable {
    /// @notice Hard cap. 800M is the public mint, 200M is the pool inventory.
    uint256 public constant MAX_SUPPLY = 1_000_000_000 ether;

    address public minter;
    address public pool;
    bool public poolUnlocked;
    /// @notice Cumulative minted amount. Burns do not reopen the cap.
    uint256 public totalMinted;

    event MinterSet(address indexed minter);
    event PoolConfigured(address indexed pool, bool unlocked);

    error NotMinter();
    error TransfersLocked();
    error MinterAlreadySet();
    error MaxSupplyExceeded();

    constructor(address initialOwner) ERC20("ASH", "ASH") Ownable(initialOwner) {}

    function setMinter(address minter_) external onlyOwner {
        if (minter != address(0)) revert MinterAlreadySet();
        if (minter_ == address(0)) revert NotMinter();
        minter = minter_;
        emit MinterSet(minter_);
    }

    modifier onlyMinter() {
        if (msg.sender != minter) revert NotMinter();
        _;
    }

    function mint(address to, uint256 amount) external onlyMinter {
        if (totalMinted + amount > MAX_SUPPLY) revert MaxSupplyExceeded();
        totalMinted += amount;
        _mint(to, amount);
    }

    /// @notice Called by the mint desk. The pool address can be set once.
    ///         `unlock` is one-way. This does not move BNB or mint ASH.
    function configurePool(address pool_, bool unlock) external onlyMinter {
        require(pool_ != address(0), "pool");
        if (pool == address(0)) pool = pool_;
        else require(pool_ == pool, "pool locked");
        if (unlock) poolUnlocked = true;
        emit PoolConfigured(pool, poolUnlocked);
    }

    function _update(address from, address to, uint256 value) internal virtual override {
        if (!poolUnlocked && from != address(0) && to != address(0)) {
            if (from != minter && to != minter && from != pool && to != pool) {
                revert TransfersLocked();
            }
        }
        super._update(from, to, value);
    }
}
