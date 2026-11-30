---! Regression (1.0.1): a side trace that starts at an integer FORL exit computed the
---! FORL decrement before its initial snapshot, and the implicit GC check at the trace
---! head exited with that snapshot, restoring the loop index from a spill slot that had
---! not been written yet. The interpreter then ran on with a garbage index (SIGSEGV on a
---! hoisted array load, or a nil read under -O2). The int64 stores below make the trace
---! count as allocating, which puts a GC check at its head. Mode B compares the JIT with
---! the interpreter; the assert build fails deterministically without the fix.
local reps = 2000
local HI = 0xFFFFFFFF << 32
local K = {}
for i = 1, 64 do K[i] = (0x428a2f98 + i * 0x9E3779B1) << 32 end
local s = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 }
for i = 1, 8 do s[i] = s[i] << 32 end
local w = {}
for i = 17, 64 do w[i] = ((i * 0x6C078965) & 0xFFFFFFFF) << 32 end
local data = "\x01\x23\x45\x67\x89\xab\xcd\xef\xfe\xdc\xba\x98\x76\x54\x32\x10"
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
for i = 1, 8 do print(i, string.format("%016x", s[i])) end
