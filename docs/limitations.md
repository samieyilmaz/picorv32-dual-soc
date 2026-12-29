# Limitations

- **It is not one instruction per cycle.** picorv32 is a multi-cycle core at
  roughly 4 CPI, and no configuration of it changes that.
- **There is no AXI or Wishbone interconnect.** The design uses picorv32's
  native `mem_valid`/`mem_ready` bus with a combinational address decoder.
  It is far smaller and easier to close timing on. `picorv32_axi` exists upstream if a standard bus is ever a
  hard requirement.

Executing in place through a cache also has costs that running from RAM does not:

- **Cold-miss latency.** A line fill costs roughly 4 x 125 system clocks on
  single-lane SPI (four words, each paying the controller's per-word cost) --
  every first touch of a line pays that, not just the boot copy.
- **No critical-word-first.** The whole 4-word line fills before the CPU's
  request is answered, even though the word it actually asked for might be
  the first one fetched; `hold` captures it, but `ready` doesn't assert until
  `S_FILL_DONE`.
- **A wait state even on a hit.** The hit path reacts off `mem_valid`, not
  picorv32's `mem_la_read`/`mem_la_addr` look-ahead signals, so it costs at
  least one extra cycle per access versus a design that used look-ahead to
  start the tag compare a cycle early.
- **Residual conflict misses.** Four ways cuts thrashing on the common cases
  but doesn't eliminate it -- a working set with more than four simultaneously
  hot lines aliased to the same set will still evict and refill.
- **Single-lane flash reads.** Quad reads would cut the miss latency roughly four
  times. `spimemio` supports them (`0x40023C00`), but the flash chip's own
  Quad-Enable bit has to be set first, and nothing here does that.
