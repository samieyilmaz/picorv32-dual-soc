# The flash cache

`rtl/flash/flash_cache.v` is what makes execute-in-place viable instead of
ruinously slow. It is 8 KB of data: 128 sets, 4 ways, 16-byte (4-word)
lines, addressed out of the 21-bit flash-window offset as a 10-bit tag /
7-bit set index / 2-bit word-in-line / 2-bit byte-in-word split.

There are **two instances, one per tile** (each `rtl/soc/tile.v` has its own
cache behind its own flash-window decode), and their miss ports meet in
`rtl/bus/arb_flash.v`, a round-robin arbiter that serialises the two caches'
line fills into the single `spimemio` driving the flash. The cores share
one flash chip, not one cache: a line one core filled is not visible to the
other — each cache fills its own copy of any line its core misses on, so
the two caches' contents overlap but never need to agree.

**Read-only, so no dirty bits, no write-back, no coherency logic.** The CPU
never writes the flash window (writes are dropped-but-acked upstream in
the tile before they reach the cache), so a line is always either absent or an
exact clean copy of what is in flash. There is nothing to flush and nothing
that can go stale.

**Why 4-way rather than direct-mapped.** The motivating case is ordinary, not
exotic: a loop reading sequential `.text` while also walking a sequential
`.rodata` lookup table (a jump table, a string, a const array) has two
simultaneously-hot lines from unrelated sections. If those two lines alias to
the same set, a direct-mapped cache thrashes — evicting one to fill the
other, on every single access, forever. Two or more ways keeps both lines
resident at once. Four ways (rather than the minimum two) buys headroom for a
third or fourth hot line — extra tag comparators and a wider way-select mux,
but zero extra block RAM, because associativity is a logic cost here, not a
capacity cost: the data array's total size doesn't change, only how it's
partitioned.

**Fill path.** `spimemio` already skips the command+address phase and just
keeps clocking out data for sequential word addresses, so a 4-word line fill
gets words 2-4 on that fast path for free — no changes to the vendor file
were needed to make line fills cheap.
