# Pascal shader core: measurements

GP108, SM 6.1, measured with the tests named below. "Lane cycles" are per thread: 1.0 is full rate, 128 lanes per SM and clock.

| What | Result | Test |
|---|---|---|
| FADD, FMUL, shift-and-add, FFMA with few registers | 1.1 | `oprate.m` |
| I2F, F2I, RCP | 4, on a unit beside the ALU: they are free while the ALU is busy | `oprate.m` |
| FFMA with 32 to 64 accumulators | 1.4 to 1.6 | `ffmarate.m` |
| Two different source registers with the same number modulo 4 | one cycle more (1.1 becomes 1.8) | `ffmarate.m` |
| Shared memory load, 32/64/128 bits per lane | 1.3/2.1/4.2 clocks per warp; 1.4 if all lanes read one address | `sharedrate.m` |
| Shared memory per SM | 96 KB | |
| Scoreboards | counters: a wait ends when every instruction that signals the bar is done, also across units | `shared_scoreboards.m`, `shared_scoreboards_units.m` |
| F2I | saturates to the destination's range, NaN becomes 0 | `conversions.m` |

## The yield bit

Bit 4 of an instruction's control code is inverted compared to Volta: 0 lets another warp issue next, 1 stays with this
warp ([maxas](https://github.com/NervanaSystems/maxas) prints it that way). Upstream NAK writes 0 everywhere and 1 on
`BAR`. Patch 0017 writes 0 on `BAR` too.

- Staying is safe on every class of instruction. The `NOP`s that pad the end of a shader are the exception: they have a
  stall count of 0, and with the bit set the warp runs past the end and the GPU faults.
- Staying everywhere is 0 to 6% slower in our tests (blur, convolutions), so yielding everywhere remains.
- The operand reuse flags (bits 17 to 20) work only when the warp stays. FFMA with 32 to 64 accumulators then goes from
  1.4-1.6 to 1.2-1.3, but no real kernel got faster.

## Also tried, not in the patches

| What | Result |
|---|---|
| Register allocation that avoids bank conflicts | far fewer conflicts, no gain, `blur8` 10% slower |
| Dual issue (stall count 0) of an ALU and a memory or conversion instruction | correct; the same speed or slower, up to 50% |
| 1 cycle instead of 4 between a read and a later write of a register | correct in the quick tests, no gain |
| Integer to float by adding 2^23 | exact, but takes ALU time where I2F takes none |

## Open question

The inner loop of `nvconv_small.metal` stops at 52% of the multiply-add peak with two or more groups per SM, whatever the
instruction order, the registers, or whether it reads shared memory at all.
