-- gcjit-min.lua — minimized reproducer of the JIT + GC fault (see
-- docs/gcjit-fault.md for the counts, the knob matrix and the backtrace).
--
-- Shape: eight 64-bit values kept in a table (s[1..8]) and four words read from
-- a string with string.byte, combined in a 64-step loop. Every intermediate is an
-- integer outside the inline range, so the VM hands out boxed int64 objects
-- (ADR-001b) while the trace runs and the collector steps inside it.
--
-- Reproduction rate (main @ 44458812, ./src/luajit -E -jon tests/repro/gcjit-min.lua
-- 4000, 200 fresh processes per row): x86_64 40 and 37 of 200 runs SIGSEGV (35 of
-- 200 with 2000 repetitions); arm64 76 of 200. The same file under -joff: 0 of 200
-- on both. Full counts, the knob matrix, the backtrace and the trace excerpt:
-- docs/gcjit-fault.md.
--   make -j4 && ./src/luajit -E -jon tests/repro/gcjit-min.lua
--
-- Derived from the reviewer's jv.lua (sha256 of random data) by inlining the
-- module, then deleting: the message schedule, the padding block, the hex output,
-- the 256 KiB input (a 64-byte read is enough) and 12 of the 16 loaded words.
local reps = tonumber((...)) or 4000
local HI = 0xFFFFFFFF << 32
local K = {}
for i = 1, 64 do K[i] = (0x428a2f98 + i * 0x9E3779B1) << 32 end
local s = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
for i = 1, 8 do s[i] = s[i] << 32 end
local w = {}
for i = 17, 64 do w[i] = ((i * 0x6C078965) & 0xFFFFFFFF) << 32 end
local ur = io.open("/dev/urandom", "rb")
local data = ur:read(16)
ur:close()
local byte = string.byte
for r = 1, reps do
  local p = 1
  for i = 1, 4 do
    local b1, b2, b3, b4 = byte(data, p, p + 3)
    w[i] = (b1 << 56) | (b2 << 48) | (b3 << 40) | (b4 << 32)
    p = p + 4
  end
  local a, b, c, d, e, f, g, h = s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8]
  for t = 1, 64 do
    local s1 = (((e >> 6) | (e << 26)) ~ ((e >> 11) | (e << 21)) ~ ((e >> 25) | (e << 7))) & HI
    local t1 = h + s1 + ((e & f) ~ ((~e) & g)) + w[(t & 3) + 1] + K[t]
    local s0 = (((a >> 2) | (a << 30)) ~ ((a >> 13) | (a << 19)) ~ ((a >> 22) | (a << 10))) & HI
    local t2 = s0 + ((a & b) ~ (a & c) ~ (b & c))
    a, b, c, d, e, f, g, h = t1 + t2, a, b, c, d + t1, e, f, g
  end
  s[1], s[2], s[3], s[4], s[5], s[6], s[7], s[8] =
    s[1] + a, s[2] + b, s[3] + c, s[4] + d, s[5] + e, s[6] + f, s[7] + g, s[8] + h
end
