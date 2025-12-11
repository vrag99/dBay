# dBay 🔒🦄

### **A Privacy-Preserving Dutch Auction System Built on Uniswap v4 Hooks with Fully Homomorphic Encryption**

> Enabling sealed-bid Dutch auctions where bid amounts remain encrypted until settlement, powered by Fhenix FHE and Uniswap v4's custom accounting.

---

## Overview

Dutch Auction Hook is a Uniswap v4 hook that lets you run sealed-bid Dutch auctions directly on-chain, without turning every bid into free alpha for MEV bots. In a normal on-chain auction, every bid is public the moment it’s submitted; here, the numbers stay encrypted from the first bid to the final settlement. Bidders can show up with serious size and not leak their max price, their size, or their strategy to the rest of the mempool.

Under the hood, the hook leans on Uniswap v4’s `beforeSwapReturnDelta` feature to hijack the swap flow in a clean way. From a bidder’s point of view it still looks and feels like a regular swap through a router, but the actual AMM trade never happens. Instead, the hook escrows tokens, records an encrypted bid, and waits for an off-chain FHE coprocessor to tell it how the auction should clear. Settlement is delayed, but privacy and fairness go way up.

---

## Architecture

![Dutch Auction Hook Architecture](images/architecture.png)

The high‑level picture is pretty simple: Uniswap v4 provides the rails, and the hook plus FHE layer bolt on the auction logic. When a bidder wants in, they send a swap through a standard router, but they tuck their encrypted bid parameters into the hook data. The router passes everything to the Pool Manager, which does what it always does: build the swap and call into the hook.

From there, the hook takes over. In `beforeSwap`, it decodes the *shape* of the bid (who is bidding and what auction they’re targeting) while keeping the actual numbers encrypted, and then escrows the bidder’s payment tokens using `poolManager.take()`. At the same time it returns a `BeforeSwapDelta` that effectively says “thanks, we’ll handle it from here,” cancelling the AMM leg so no liquidity is touched. The encrypted bid is written into the hook’s on-chain state, and a settlement request event goes out to whoever is running the FHE coprocessor.

That coprocessor (the settlement oracle) lives off-chain and does the heavy lifting: it watches for settlement requests, decrypts the relevant ciphertexts, computes the clearing price for the Dutch auction, and decides how many tokens each bidder should actually get. Once it has those numbers, it calls `finalizeSettlement()` back on the hook. At that point the hook pays out auction tokens to the bidder, routes the payment to the creator, and sends any leftover escrow back to the bidder.

Because escrow happens up front and settlement happens later, you get a clean two‑phase flow: the bid is committed at swap time, and the outcome is revealed only when the oracle says so. The auction creator can still ask for a full reveal when the auction is over, and any bids that never get finalized can be swept so bidders aren’t stuck with funds trapped forever.

---

## FHE Integration

Fully Homomorphic Encryption is the reason this whole thing can exist without a trusted middleman. Instead of trusting some off-chain server to “promise” it won’t leak bids, we just never put the plaintext bids on-chain in the first place. The hook talks to Fhenix’s CoFHE system, which lets it do math directly on encrypted values and only ever see the final decrypted result when it’s time to settle.

### Where FHE is Used

**Encrypted Bid Submission**: When a bidder places a bid, they don’t send raw numbers to the chain. Instead, they submit their maximum price and quantity as encrypted values (`InEuint128`), which the hook immediately turns into ciphertexts (`euint128`) and stores. The contract never sees the cleartext, so there’s nothing for an observer to scrape or simulate against.

**Encrypted Auction State**: The auction doesn’t keep a big public table of who bid what. It keeps encrypted running totals and per‑bidder state instead. As bids arrive, the hook uses FHE operations like `FHE.add` to update these values. You can still answer questions like “how much demand is left?” without learning who contributed what.

**Encrypted Bid Validation**: Even basic safety checks stay private. The hook uses encrypted comparisons such as `FHE.gte` to make sure a bid respects the auction’s minimum price and that there are still enough tokens left to allocate. All of that logic runs in the encrypted domain, so invalid bids are rejected without leaking why a particular bid failed.

**Encrypted Pending Bid Storage**: While an auction is live, each bid sits in a `PendingBid` struct that stores encrypted versions of the bid amount, max price, and max payment. Only the FHE coprocessor can turn those back into numbers later, which means the chain just sees “there is a bid here,” not “this is a whale at 10x size.”

**Decryption for Settlement**: The only time plaintext shows up is at the very end of the pipeline. When the oracle settles a bid, it asks CoFHE to decrypt the relevant ciphertexts, computes the final payment and fill amount, and then forwards those plain values into `finalizeSettlement()`. The hook immediately uses them to move tokens and doesn’t store them anywhere long‑term.

### The Privacy Guarantee

From the outside looking in—whether you’re a curious LP, a rival bidder, or a very motivated MEV searcher—all you ever see is that “someone bid” and “some amount of tokens got escrowed.” The actual numbers are opaque until the auction is over and the creator chooses to reveal, or the oracle publishes whatever summary you agree on. In practice, this gives you something very close to a traditional sealed‑bid auction, but running entirely on a public chain and wired straight into Uniswap liquidity.

---

## Key Features

- **Sealed-Bid Privacy**: Bid amounts and prices remain encrypted until settlement
- **MEV Resistance**: Front-runners cannot see bid details to exploit them  
- **Custom Swap Accounting**: Uses `beforeSwapReturnDelta` to bypass AMM while using familiar swap interface
- **Async Settlement**: Off-chain FHE coprocessor handles decryption and computation
- **Trustless Escrow**: Payment tokens held by hook until oracle confirms settlement
- **Refund Mechanism**: Automatic refund of excess escrow after settlement
- **Stale Bid Recovery**: Sweep functionality to recover funds from abandoned bids

---

## How It Works

### For Auction Creators

1. Call `createAuction()` with your token, minimum price, and auction window
2. Deposit auction tokens into the hook
3. Wait for bidders to participate
4. Oracle finalizes settlements as bids come in
5. Receive payments as settlements complete

### For Bidders

1. Approve the router to spend your payment tokens
2. Call `swap()` with encoded hook data containing your encrypted bid
3. Your payment is escrowed; bid details remain private
4. Oracle decrypts and computes your allocation
5. Receive auction tokens and any refund automatically

---

## Set Up

*Requires [Foundry](https://book.getfoundry.sh)*

```bash
# Install dependencies
npm install

# Run tests
forge test --via-ir
```

### Running Tests

The test suite includes 22 focused tests that exercise the full auction lifecycle end‑to‑end. They don’t just poke individual functions—they spin up a real PoolManager, route swaps through the actual hook, and assert on final balances and events so the behavior matches what you’d expect in production.

Broadly, the tests cover:

- Creating auctions, enforcing time windows, and blocking late bids
- Placing bids with different prices and sizes, including concurrent bidders
- Making sure escrow happens through the PoolManager and not with rogue transfers
- Finalizing settlements (happy path, partial fills, zero settlement, full refund)
- Preventing overspend by the oracle (can’t settle more than escrowed or more than bid)
- Guarding permissions so only the designated oracle can finalize
- Sweeping stale bids and cleaning up state once auctions are over

```bash
# Run all Dutch Auction Hook tests
forge test --match-contract DutchAuctionHookTest --via-ir -vvv
```

### Local Development (Anvil)

```bash
# Start anvil with increased code size limit
anvil --code-size-limit 40000

# In a new terminal, deploy
forge script script/Anvil.s.sol \
    --rpc-url http://localhost:8545 \
    --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80 \
    --broadcast
```

---

## Project Structure

```
src/
├── DutchAuctionHook.sol    # Main hook with auction logic
├── HybridFHERC20.sol       # FHE-enabled ERC20 token
└── interface/
    ├── IDutchAuctionHook.sol
    └── IFHERC20.sol

test/
├── DutchAuctionHook.t.sol  # Comprehensive test suite
└── utils/
    ├── Fixtures.sol        # Test setup utilities
    └── EasyPosm.sol        # Position manager helpers
```

---

<details>
<summary><h2>Troubleshooting</h2></summary>

### *Permission Denied*

When installing dependencies with `forge install`, Github may throw a `Permission Denied` error. This is typically caused by missing Github SSH keys and can be resolved by following the steps [here](https://docs.github.com/en/github/authenticating-to-github/connecting-to-github-with-ssh).

### Anvil fork test failures

Some versions of Foundry may limit contract code size to ~25kb, which could cause local tests to fail. Resolve this by setting the `code-size-limit` flag:

```bash
anvil --code-size-limit 40000
```

### Hook deployment failures

Hook deployment failures are usually caused by incorrect flags or salt mining issues:

1. Verify `getHookPermissions()` returns the correct flags
2. Ensure the deployer address matches between `HookMiner.find()` and actual deployment
3. In scripts, use the CREATE2 Proxy: `0x4e59b44847b379578588920cA78FbF26c0B4956C`

</details>
