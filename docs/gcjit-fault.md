# JIT + GC fault: reproduction, minimization, location

Status: **fixed in 1.0.1** (root cause and fix: section 8, which supersedes the
conclusions of sections 2, 5 and 7). Reproduced and minimized to
`tests/repro/gcjit-min.lua`; regression test `tests/d54/gcjit_01_forl_side_gcstep.lua`. Evidence class for every number: `measured-here` — this
tree at `main @ 44458812`, `make -j4`, one x86_64 box (Debian 13, kernel 6.12,
4 cores) and one arm64 box (Ubuntu 24.04, kernel 7.0, 20 cores), fresh process per
run, `timeout 60`.
The reviewer's fault was seen on the packaged `jitlua` 1.0.0; both binaries are
measured below.

## 1. Reproduction on the reviewer's driver

Driver `jv.lua`: sha256 of 256 KiB of `/dev/urandom` through the pure-Lua
sha256 module (every 32-bit word held in the upper half of an integer,
contract C4 of that module). Two binaries, 200 runs each.

| binary | mode | runs | SIGSEGV | wrong result | pass |
|---|---|---|---|---|---|
| repo build, x86_64 (md5 `c6b7d3dc…`) | `-jon` | 200 | **3** | 0 | 197 |
| repo build, x86_64 | `-joff` | 200 | 0 | 0 | 200 |
| packaged `jitlua` 1.0.0, x86_64 (md5 `ca381ed6…`) | `-jon` | 200 | **3** | 0 | 197 |
| packaged `jitlua` 1.0.0, x86_64 | `-joff` | 200 | 0 | 0 | 200 |
| repo build, arm64 (md5 `7838d1ce…`) | `-jon` | 200 + 400 | 0 | 0 | all |
| repo build, arm64 | `-joff` | 200 | 0 | 0 | 200 |

So the fault is not introduced by the packaging, and this particular driver is a
weak probe on arm64 (0 in 600 runs). The minimized file below fails on both
architectures, so the fault is shared by both backends:

```
arm64, tests/repro/gcjit-min.lua, 4000 repetitions
COUNT min r4000 -jon:                   fails=76/runs=200 (segv=76 luaerr=0 other=0) wall=84s
COUNT min r4000 -joff (ulimit -v 6G):   fails=0/runs=200 (segv=0 luaerr=0 other=0) wall=230s
```

Other reviewer drivers: `jv x` (the constant `"x"` input) 0 of 200 with the
packaged `jitlua` on x86_64 and 0 of 400 with the repository build on arm64. The
constant-input driver never faults — the fault needs values that leave the inline
integer range. `sha_s32.lua loop` (the sign-extended 32-bit variant, ~350 MiB of
garbage per 4 MiB hashed; it needs `PROBE_DIR` and compares against `sha256sum`)
was measured on arm64 only in this session: 0 faults in 100 runs.

## 2. Minimization

Deleted in halves, keeping the fault. Rates are SIGSEGV / runs, JIT on, x86_64
unless noted; each row is 300–400 runs.

| step | file (in `tmp/`, not committed) | shape | fails/runs |
|---|---|---|---|
| 0 | `jv.lua` | module + 256 KiB random | 3/200 |
| 1 | `cand1` | module inlined, `string.unpack` loads | 17/300 (64 KiB), 3/300 (256 KiB), 10/300 (1 MiB) |
| 2 | `cand2` | only `block()`: unpack loads + schedule + rounds | 6/300 |
| 3 | `cand7 sched` | unpack loads + schedule only | **0/300** |
| 3 | `cand7 load` | unpack loads only | **0/300** |
| 3 | `cand7 bytes-full` | loads via `string.byte` instead of `string.unpack` | **30/300** |
| 4 | `cand8 sched` | one 64-byte string, schedule only | **0/300** |
| 4 | `cand8 nosfeed` | full, but one feedback store instead of eight | **0/300** |
| 4 | `cand8 rounds` | byte loads + 64 rounds + 8 stores | 16/300 |
| 5 | `cand3/4/5` | schedule / rounds / both **in a table, no string input** | 0/300 (and 0/400) |
| 5 | `cand6` | seven lines of wide arithmetic, one store per iteration | 0/300 |
| 5 | `cand9 e` | wide constants only, no string | 0/300 |
| 6 | `cand10 one` | rounds, single feedback store | **0/400** |
| 6 | `cand10 onebyte` | one `string.byte` per pass instead of sixteen | **0/400** |
| 6 | `cand10 noHI` | rounds without the `& HI` masks | **0/400** |
| 6 | `cand10 four` | rounds reading `w[(t & 3) + 1]` (4 loads, not 16) | **197/400** |

`cand10 four` is the committed file (`tests/repro/gcjit-min.lua`): four words read
from a 16-byte string, the 64 rounds reading `w[(t & 3) + 1]`, then the eight
feedback stores:

```
COUNT min r4000 -jon:            fails=40/runs=200 (segv=40 luaerr=0 other=0)
COUNT min r4000 -jon:            fails=37/runs=200 (segv=37 luaerr=0 other=0)   (second box run)
COUNT min r2000 -jon:            fails=35/runs=200 (segv=35 luaerr=0 other=0)
COUNT min r4000 -joff (ulimit -v 6G):  fails=0/runs=200
COUNT min r2000 -joff:           fails=0/runs=200
COUNT min r500  -joff:           fails=0/runs=200
```

That is well over 1 in 50 with the JIT and 0 in 200 with `-joff`. The
`-joff` wall time of the 4000-repetition run is 841 s for 200 runs on x86_64 —
and its memory footprint is what killed two earlier box jobs: the interpreted
form grows past the job's memory cap (`MemoryMax`), which is why the `-joff`
arms are run under `ulimit -v` here. Under that cap all 200 runs returned 0.

The `& HI` mask, the sixteen loaded words, the string input itself and the
schedule are each individually deletable; the shape that survives is
**eight `int64` feedback stores into a table, in a compiled loop, fed by
`string.byte` results and a small table read**, with a running collector.

## 3. Knob matrix

200 runs per row, `tests/repro/gcjit-min.lua` with 4000 repetitions, x86_64.
`segv` = exit 139; `luaerr` = a Lua-level wrong result, all of them of the form
`attempt to perform arithmetic on a nil value (field '?')` — a table field written
earlier in the same compiled loop reads back nil (texts in §3a).

| knob | fails/200 | segv | luaerr |
|---|---|---|---|
| default `-jon` | 37 | 37 | 0 |
| `-O0` | **0** | 0 | 0 |
| `-O1` | **0** | 0 | 0 |
| `-O2` | 92 | 0 | 92 |
| `-O3` | 51 | 51 | 0 |
| `-O-fold` | **0** | 0 | 0 |
| `-O-cse` | **0** | 0 | 0 |
| `-O-dce` | 107 | 107 | 0 |
| `-O-narrow` | 32 | 32 | 0 |
| `-O-loop` | **0** | 0 | 0 |
| `-O-fwd` | 96 | 96 | 0 |
| `-O-dse` | 92 | 92 | 0 |
| `-O-abc` | 80 | 0 | 80 |
| `-O-sink` | 42 | 42 | 0 |
| `-O-fuse` | 38 | 38 | 0 |
| `-Ohotloop=1` | **0** | 0 | 0 |
| `-Ohotloop=1000` | **0** | 0 | 0 |
| `collectgarbage("generational")` | 49 | 49 | 0 |
| `collectgarbage("incremental")` | 40 | 40 | 0 |
| `collectgarbage("stop")` | **0** | 0 | 0 |

A second matrix run, 200 runs per row, on the predecessor file (`cand10`, mode
`four`): the same rounds body, but with the mode tests still inside the loops and a
64-byte input instead of 16 bytes, on a second x86_64 box. default 109, `-O0` 0,
`-O1` 7 (all wrong results), `-O2` 200 (all wrong results), `-O3` 93, `-O-fold` 0,
`-O-cse` 100, `-O-dce` 99, `-O-narrow` 109, `-O-loop` 6, `-O-fwd` 200 (all wrong
results), `-O-dse` 91, `-O-abc` 0, `-O-sink` 98, `-O-fuse` 92, `-Ohotloop=1` 0,
`-Ohotloop=1000` 94, `generational` 107, `incremental` 95, `collectgarbage("stop")`
0. The rates move between boxes and between the two files (the mode tests in that
file change how many traces form and where they exit); what is stable across both
runs is that `collectgarbage("stop")`, `-O0`, `-O-fold` and `-Ohotloop=1` are
clean, and that every row which keeps a loop trace with folding on still fails —
as SIGSEGV or as the nil-field wrong result. `-O-cse` and `-Ohotloop=1000` are not
stable between the two files and are recorded as measured, not as a finding.

`generational` and `incremental` behave alike (this tree has a single incremental
collector; see `docs/DIFFERENCES.md`, GC policy row), so the collector *policy* is
not the variable — only whether it runs at all.

### 3a. The wrong-result class, verbatim

60 runs per mode, the committed file, x86_64 (`uniq -c` over the collected texts):

```
== -jon -O2:      25 × rc=1 | ./src/luajit: tests/repro/gcjit-min.lua:42:
                     attempt to perform arithmetic on a nil value (field '?')
                     stack traceback: tests/repro/gcjit-min.lua:42: in main chunk, [C]: in ?
== -jon:          18 × rc=139 (no text)
== -jon -O-abc:   20 × rc=1 | … the same text as above …
```

Line 42 is `local t1 = h + s1 + ((e & f) ~ ((~e) & g)) + w[(t & 3) + 1] + K[t]`, so
the value that comes back nil is the `w[]` slot — a slot that was stored earlier in
the same trace. The assert build shows the same nil-field class under `-O2` (§4),
at the same statement: it printed line 39 there, three lines lower, because the
header comment of the file has since grown by three lines.

## 4. Assertion build and backtrace

Assert build: `make -jN CFLAGS="-O1 -g -DLUA_USE_ASSERT -DLUA_USE_APICHECK"` —
the repository's own macros (`src/lj_def.h` `lj_assert_check`, used by
`tests/lib/assertbuild-d54.sh`), which are the ones the brief names.

```
assert build: 100 runs -> SIGABRT=0 SIGSEGV=51 luaerr=0 ok=51 other=0
-- unique texts (counts, each cut to 160 chars):
-- first text verbatim:
```

No assertion fires: the assert build does not localize the fault. The same shape
without the asserts faulted in 109 of 200 runs on the box used for the second knob
matrix and 197 of 400 on the first one, so the 51 of 100 above is the same fault,
not a new one.

Symbols build `make -j4 CFLAGS="-O2 -g"` (md5 `bfcd20d8…`), 20 runs: 8 SIGSEGV.
`gdb -batch -ex run -ex "bt 30" -ex "info registers" -ex "x/8i $pc" --args
./src/luajit -E -jon tests/repro/gcjit-min.lua 4000`, first try:

```
Program received signal SIGSEGV, Segmentation fault.
0x000055551591fab4 in ?? ()
#0  0x000055551591fab4 in ?? ()
#1  0x89cbc7f300000000 in ?? ()
#2  0x0000004100000040 in ?? ()
#3  0xffffffff00000000 in ?? ()
#4  0x00007ffff7c8d940 in ?? ()
#5  0xe5997b9500000000 in ?? ()
#6  0x7500acae00000000 in ?? ()
#7  0x00007ffff7c923c0 in ?? ()
#8  0x0000000000000000 in ?? ()
rax            0xf7c8d941          4157135169
rbx            0xffffffff00000000  -4294967296
rcx            0x2c29594d00000000  3182172798961319936
rdx            0x51ef765000000000  5904067722475470848
rsi            0xe5997b9500000000  -1902353487706980352
rdi            0x7500acae00000000  8430928365761855488
rbp            0x7ffff7c8f2f8      0x7ffff7c8f2f8
rsp            0x7fffffffe6e0      0x7fffffffe6e0
r8             0x40                64
r9             0x7ffff7c8d940      140737350523200
r10            0x7ffff7c8dc80      140737350524032
r11            0x2                 2
r12            0x0                 0
r13            0x0                 0
r14            0x7ffff7c82470      140737350476912
r15            0xfff9fffff7c93210  -1688849998073328
rip            0x55551591fab4      0x55551591fab4
=> 0x55551591fab4:	mov    (%r9,%rax,8),%r15
   0x55551591fab8:	mov    %r15,%rbp
   0x55551591fabb:	sar    $0x2f,%rbp
   0x55551591fabf:	cmp    $0xfffffff2,%ebp
   0x55551591fac2:	jne    0x55551591fae4
   0x55551591fac4:	mov    %r15,%rbp
   0x55551591fac7:	shr    $0x20,%rbp
   0x55551591facb:	test   $0x7fff,%ebp
```

The backtrace is not usable (frame #0 is the address of JIT-compiled code and the
frames behind it are the Lua stack's raw TValues, not return addresses). What the
instruction stream says: the fault is at a **TValue load from a table's array part**
(`(%r9,%rax,8)` with `r9` a heap pointer and `rax` a garbage index — `rax` holds
`0xf7c8d941`, the low half of `r9` itself, not an array index), followed by the
GC64 tag decode (`sar $0x2f` / `cmp $0xfffffff2`, `shr $0x20` / `test $0x7fff`).
Ten further crashes show the same shape at three different code addresses
(`…fab4` four times, `…fa93` five times, `…f389` once): several traces, one class.

On arm64 the same file crashes at `pc = 0x…def6c8` in JIT machine code with a
corrupt stack (`Backtrace stopped: previous frame inner to this frame (corrupt
stack?)`); the registers carry tag-shaped values (`x28 = 0xfff9b229cdeb1250`,
`x24 = 0xfff9000000000000`, `x25 = 0xfff90000`) and the next instructions are the
same tag test as on x86_64:

```
0x0000aaaaabdef6c8 in ?? ()
   0xaaaaabdef6d0: 	cmn	x30, #0xe
   0xaaaaabdef6d8: 	tst	x28, #0x7fff00000000
```

## 5. Trace excerpt

`-jdump=+rsx` on the command line does not work on an unbuilt-installation tree
(`unknown luaJIT command or jit.* modules not installed`); the same dump was
driven from Lua through `jit.dump` (`package.path` pointed at `src/`,
`require("jit.dump")`, `dump.on("+rsx", …)`), with the reproducer loaded as a
chunk. Faulting run: 3973 dump lines, ten traces. The last trace before the fault:

```
---- TRACE 10 start 3/2 gcjit-min:41
---- TRACE 10 IR
...
---- TRACE 10 mcode 1036
---- TRACE 10 stop -> 2
```

`gcjit-min:41` is the rounds loop; `3/2` marks it as a side trace entered from
trace 3's exit 2. GC-related instructions in the compiled code: six
`call ->lj_gc_step_jit` sites across that run's traces, e.g.

```
55f9be58fedd  lea rdi, [r14-0x1040]
55f9be58fee4  mov rsi, 0x0000000100010001
55f9be58feee  call 0x55f98fe6f340	->lj_gc_step_jit
55f9be58fef3  test eax, eax
55f9be58fef5  jnz 0x55f9be580060	->0
```

and in the IR of the last trace, the load that dies (IR numbers as printed):

```
0029 rcx      int BAND   0009  +3
0030       >  int ADDOV  0029  +1
0031 r15   >  tab SLOAD  #6    T
0032          tab FLOAD  0031  tab.meta
0033       >  tab EQ     0032  NULL
0034 r8       int ADD    0029  +1
0035          int FLOAD  0031  tab.asize
0036       >  int ABC    0035  0034
0037 r9       p64 FLOAD  0031  tab.array
0038          p64 AREF   0037  0034
0039 r15   >  i64 ALOAD  0038
0040 rsi      i64 ADD    0039  0028
```

and the snapshots of that trace:

```
SNAP   #0   [ … 0001 0002 0003 0004 0005 0006 0007 0008 0009 ---- +1 0009 ]
SNAP   #1   [ … 0070 0001 0002 0003 0071 0005 0006 0007 0072 ---- +1 ]
SNAP   #2   [ … 0072 ---- ---- ---- ---- ---- ---- ---- ---- ---- +1 0072 ]
```

The loaded type is `i64`, i.e. the ADR-001b representation of a Lua integer
outside the inline 47-bit range — widened in place or a boxed `UDTYPE_I64BOX`
userdata from the intern hash, decoded by the unified guard (`asm_i64decode`).
Every value in the reproducer's loop is of that kind.

## 6. Which knobs make it vanish

Turning off the collector (`collectgarbage("stop")`) removes the fault entirely
(0/200 in both runs). Clean in both runs as well: `-O0`, `-O-fold`, `-Ohotloop=1`
— the last by changing *whether and where* a trace forms, not what it does. On the
committed file `-O1`, `-O-loop`, `-O-cse` and `-Ohotloop=1000` are also 0/200, but
`-O1` and `-O-loop` still show a handful of wrong-result runs in the sixteen-load
variant (7 and 6 of 200) and `-O-cse`/`-Ohotloop=1000` fail in 100 and 94 of them:
those four rows are file- and box-dependent and are not evidence. Everything that
keeps a loop trace with the folding machinery on keeps the fault, and the fault
changes face rather than disappearing: with `-O2` and `-O-abc` it appears as a
wrong value (a table slot written earlier in the same trace read back as nil)
instead of SIGSEGV. Since a stopped collector is the only knob that changes nothing
but the collector, the trigger is a collector step inside a trace that loads and
stores widened/boxed `int64` values through a table's array part. The area this
points at is the JIT side of ADR-001b: the `i64 ALOAD` / `i64 ASTORE` path
(`asm_i64decode`, `lj_i64_tvstore`, the `UBAR`/`TBAR` write barrier) and its
interaction with the loop copy of the GC-step barrier in `lj_opt_fold.c` — the file
that already carried the "barrier CSEd across `LOOP`" bug recorded in
`docs/adr-001b-boxed-i64.md`. Whether this fault is that bug's remaining sibling or
a separate one is not established here; no fix is proposed beyond naming the area.

## 7. Discrimination

Four one-change experiments, plus control rows, to test the suspect named in
`docs/adr-001b-boxed-i64.md:517-520` — a store that interns a new white box while
the table is already black and no barrier runs, so the collector frees a box the
table still holds. Evidence class for every row: **measured-here** — repository
build of main @ 44458812 with the two repro commits (`make -j4`, the Makefile's own
`CFLAGS`, `-DLUAJIT_NUMMODE=2`), `./src/luajit -jon tests/repro/gcjit-min.lua 4000`,
default opt level, 200 fresh processes per row, `timeout 60` each; counts SIGSEGV
(exit 139) and Lua errors (exit 1).

Protocol: `tests/repro/gcjit-variants.sh` (committed next to this report as the
driver of these rows) applies one change, rebuilds, runs its 200, reverts, and goes
to the next change — so **all rows of one column run on one machine in one job**,
and `BASE` is measured in the same job as the variants. x86_64 column: the x86_64 box.
arm64 column: the arm64 box. `E0`, `E4`, `P0`, `P1`, `N1`, `N2`, `N3` change only a copy
of the reproducer (a prelude line), never the tree; `E1`, `E2`, `E3` are one-change
patches to the tree, applied, built, measured and reverted by the driver in the
same job (the branch `gcjit-e3` carries E3 as a commit; the changes are recorded
verbatim below, and the throwaway branches are deleted again).
These rows supersede the interim counts noted earlier in this session, whose patch
text was not recorded.

| row | change | x86_64 fails/200 | arm64 fails/200 |
|-----|--------|------------------|-----------------|
| BASE | unchanged tree | 35, 36, 36 | 65, 79 |
| E0 | GC stress: `collectgarbage("setpause", 0)` | **0**, 0 | **164**, 165 |
| E4 | no side traces: `jit.opt.start("maxside=0")` | 8, 13, 15, 17 | 8, 10 |
| P0 | E0 + E4 together | **0** | 28 |
| P1 | GC pace only: `collectgarbage("setpause", 50)` | **0** | 160 |
| N1 | GC pace only: `collectgarbage("setstepmul", 400)` | 5 | 70 |
| N2 | allocation only: 1000 `tostring` before the loop | **0** | 76 |
| N3 | GC pace only: `collectgarbage("setpause", 100)` | **0** | 166 |
| E1 | `lj_i64_tvstore` marks every box it stores | 37, 45 | 77 |
| E2 | no write barrier is ever CSEd or eliminated | 85, 90 | 88 |
| E3 | an interned box is never freed | **0**, 0 | 69, 77 |
| E3p | E3 + `collectgarbage("setpause", 50)` | **0** | 166 |

The three tree changes, verbatim:

```
--- a/src/lj_i64.c   (E1: src/lj_i64.c:285 lj_i64_tvstore)
+++ b/src/lj_i64.c
@@ -291,7 +291,15 @@
     setint47V(o, v);
 #endif
   } else {
-    setudataV(L, o, lj_i64_box(L, v));
+    {
+      GCudata *ud = lj_i64_box(L, v);
+      setudataV(L, o, ud);
+      /* EXPERIMENT E1 (discrimination, not a fix): an int64 store always
+      ** interns a white box, so let every such store mark it exactly as a
+      ** write barrier for it would -- the store helpers have no owner
+      ** pointer, so the equivalent is to mark the box itself. */
+      obj2gco(ud)->gch.marked = (uint8_t)(curwhite(G(L)) | LJ_GC_BLACK);
+    }
   }
 }
```

E1 is the store-barrier probe. The repository's write barriers for a table store
are `lj_gc_barrierback` (`src/lj_gc.h:94`) behind `lj_gc_objbarriert` /
`lj_gc_barriert` (`src/lj_gc.h:110-114`), and they need the owning table;
`lj_i64_tvstore(lua_State *L, TValue *o, int64_t v)` gets only the slot, so the
barrier cannot be called there. What a barrier would accomplish for the stored
value is that the value is no longer in the dead white, and that is what E1 does to
the interned box, on every box store, including a box re-found in the hash.

```
--- a/src/lj_opt_fold.c   (E2: src/lj_opt_fold.c:163)
+++ b/src/lj_opt_fold.c
@@ -160,13 +160,9 @@
 ** GC steps can only happen at the head of a trace and at LOOP.
 ** And the GC is only driven forward if there's at least one allocation.
 */
-#define gcstep_barrier(J, ref) \
-  ((ref) < J->chain[IR_LOOP] && \
-   (J->chain[IR_SNEW] || J->chain[IR_XSNEW] || \
-    J->chain[IR_TNEW] || J->chain[IR_TDUP] || \
-    J->chain[IR_CNEW] || J->chain[IR_CNEWI] || \
-    J->chain[IR_BUFSTR] || J->chain[IR_TOSTR] || J->chain[IR_CALLA] || \
-    gcstep_i64store(J)))
+/* EXPERIMENT E2 (discrimination, not a fix): a GC step is always in the
+** way, so a write barrier is never CSEd across it and never eliminated. */
+#define gcstep_barrier(J, ref) 1
```

E2 is the fold-side probe: `gcstep_barrier` is consulted at exactly two places,
`merge_uref` (`src/lj_opt_fold.c:2198`) and `barrier_tab` (`:2489`, the
`LJFOLD(TBAR any)` / `LJFOLD(OBAR any any)` rule that decides whether a write
barrier may be CSEd or must be re-emitted). Forcing it to 1 makes every `TBAR`
re-emitted, so no `TBAR` can be shared across `LOOP` — the exact shape of the
bug that `gcstep_i64store` (`src/lj_opt_fold.c:176`) was added to fix.

```
--- a/src/lj_gc.c   (E3: src/lj_gc.c:849, inside gc_sweep at :841)
+++ b/src/lj_gc.c
@@ -846,7 +846,11 @@
   while ((o = gcref(*p)) != NULL && lim-- > 0) {
     if (o->gch.gct == ~LJ_TTHREAD)  /* Need to sweep open upvalues, too. */
       gc_fullsweep(g, &gco2th(o)->openupval);
-    if (((o->gch.marked ^ LJ_GC_WHITES) & ow)) {  /* Black or current white? */
+    /* EXPERIMENT E3 (discrimination, not a fix): an interned int64 box is
+    ** never freed -- it stays on the alive side of every sweep.
+    */
+    if (((o->gch.marked ^ LJ_GC_WHITES) & ow) ||
+	(o->gch.gct == ~LJ_TUDATA && gco2ud(o)->udtype == UDTYPE_I64BOX)) {
       lj_assertG(!isdead(g, o) || (o->gch.marked & LJ_GC_FIXED),
 		 "sweep of undead object");
       makewhite(g, o);  /* Value is alive, change to the current white. */
```

E3 is the box-lifetime probe: it keeps a `UDTYPE_I64BOX` on the alive side of
`gc_sweep`, which is the one place a dead box leaves the intern hash
(`lj_i64_remove`, `src/lj_gc.c:861-863`) and is freed (`gc_freefunc`, `:864`).

E3's patch was checked to be *active* on both architectures, not merely compiled
in (`tests/repro/gcjit-boxlife.sh`: 200000 boxed values in a table, the table
dropped, two full collections; `collectgarbage("count")` in KB before / peak / after):

| build | x86_64 | arm64 |
|-------|--------|-------|
| BASE | 42 / 17124 / 4139 | 42 / 17124 / 4139 |
| E3 | 42 / 17127 / 15079 | 42 / 17127 / 15079 |

The +11 MB retained under E3 is the 200000 boxes (`sizeof(GCudata) + 8` each) that
BASE frees. Note that the probe values must be outside the inline 47-bit range to
box at all (`i47_fits` in `lj_i64_tvstore`): a first version of the probe using
`1 << 45` boxed nothing and read identically on both builds.

### What the rows say

**The x86_64 column does not discriminate, and that is itself the finding.** On
that box a rate of ~35/200 is destroyed by `collectgarbage("setpause", 100)`, by
`setpause 50`, and by 1000 `tostring` calls before the loop that touch nothing else
(N2, N3, P1: 0/200). Any perturbation of the schedule between the loop trace and
the collector's steps moves the fault out of the window, so E0's and E3's 0/200 on
x86_64 carry no weight on their own; the informative x86_64 rows are E1 (does not
remove it), E2 (does not remove it, raises it) and E4 (still faults).

**The arm64 column does discriminate.** There the same neutral perturbations leave
the rate where it is (N1 70, N2 76 against BASE 65) or raise it when the collector
steps more often (pause 100, 50, 0: 166, 160, 164 against BASE 65 — a factor of
2.5). A row that goes clean on arm64 means something.

With that:

- **Not the fold rule.** E2 re-emits every `TBAR` instead of CSEing it and the rate
  goes *up* (arm64 88/200, x86_64 85-90/200). The `barrier_tab` / `gcstep_barrier`
  rule that owns the "barrier CSEd across `LOOP`" shape is not the culprit here.
- **Not a missing store-side barrier for the box.** E1 marks every box exactly as a
  write barrier for it would, at every box store, and the rate is unchanged (arm64
  77/200 against BASE 65; x86_64 37-45/200 against 35).
- **Not a freed box — on arm64, where the measurement holds.** E3, verified active,
  leaves the rate at 69 and 77 of 200 against BASE 65, and at a faster collector
  pace (`setpause 50`) at 166 of 200 against 160 with the patch off. No box is ever freed in that build — not by the sweep, not
  through the intern hash — and the fault is untouched. The pointer a compiled
  trace decodes into garbage therefore names an object that is still alive.
- **Side traces are not required.** E4 keeps 8-17 of 200 on x86_64 and 8-10 of 200
  on arm64, and P0 (arm64: 28/200) keeps it with GC stress and no side traces at
  once. Trace 10 in §5 is a side trace, but the fault does not need them.

So the class named in `docs/adr-001b-boxed-i64.md:517-520` — a box interned by a
store whose write barrier was CSEd away, freed under a live table — is **excluded on
arm64** by E1, E2 and E3 together, and is not established on x86_64 because that
column is knife-edge. What survives all of it, and is the only thing in this
section that every row set agrees on, is §6's statement: a collector step inside a
trace that loads and stores widened/boxed `int64` values through a table's array
part, with the rate on arm64 rising with the number of steps. The area to look at
is narrower than §6 left it: the compiled `i64` load path across a GC step —
`i64 ALOAD` with `asm_i64decode` (`src/lj_asm_x64.h:1823`, `src/lj_asm_arm64.h:1257`)
and the re-materialisation of a boxed value from a snapshot — rather than the
lifetime of the interned box or the barrier fold rule. Not tried here, and therefore
not excluded: that the slot address itself goes stale (a table whose array part is
reallocated while a compiled load holds the old address), which is the other
possibility E3's arm64 row leaves open. No fix is proposed.

## 8. Root cause and fix (supersedes the conclusions of §2, §5 and §7)

**Corrections:**
- The slot that reads back nil under `-O2` is `K[t]`, not `w[]` (§2, §3a).
- The cause is neither the i64 load path, nor stale slot addresses (§5, §7), nor the barrier fold rule or box lifetime (already excluded in §7).

**Cause.** A side trace that starts at an integer FORL exit replays the parent snapshot in `lj_snap_replay` (`src/lj_snap.c`). With `fordec` set, it emits the FORL decrement (`J->slot[s] = IR_SUB(index, step)`) and only then records its initial snapshot with `lj_snap_add`. The assembler then emits the implicit GC check at the trace head (`src/lj_asm.c`, `if (as->gcsteps > 0)`) before every instruction above `stopins`, so before that SUB.
- `gcsteps` is above zero because the trace stores int64 slots through `CALLS lj_i64_tvstore`, which counts as an allocation.
- When `lj_gc_step_jit` asks for an exit (atomic or finalize phase), exit 0 restores the hidden FORL index from the SUB's spill slot. That slot has not been written yet, so the interpreter resumes FORL with a garbage index.
- The re-entered root trace has hoisted the `K[t]` bounds check, so the array load faults. Under `-O2` / `-O-abc` the check is real, the trace exits, and `K[t]` reads nil.
- With `collectgarbage("stop")` the GC check never asks for an exit, so the fault never shows.
- The fault came in with 67f60aa6 (2026-11-21) and is in v1.0.0.

Evidence, x86_64, side trace 2/3:
```
0009 [c]      int SLOAD  #23   PI
0010 [8]      int ADD    0009  -1
....              SNAP   #0   [ … 0008 0010 ---- +1 ]
…
call ->lj_gc_step_jit ; test eax,eax ; jnz ->0      ; SNAP #0 restores slot #23 from [rsp+0x8]
…
mov eax,[rsp+0xc] ; add eax,-1 ; mov [rsp+0x8],eax  ; first write of 0010's slot
```
On arm64, an exit print showed `[23]` = garbage, and the faulting index equals garbage + 1, which is FORL's increment.

**Fix (34769041).** An explicit `GCSTEP` is emitted after the initial snapshot when `pass23 || fordec`. This is the mechanism that sunk-allocation replay already uses, and it replaces the head check for these traces. `asm_gcstep` now also takes over the head check's duties: a weak trace that loops without a LOOP instruction is always checked, and a side trace that forms a loop passes `loophead`, so dead weak slots are cleared there as before.

**Guard (22090c5c).** Assert builds check that every ref in snapshot #0 of a side trace with a head GC check is a constant or lies at or below `stopins`. Without the fix, `tests/d54/gcjit_01_forl_side_gcstep.lua` aborts 5/5 with `head GC check: snapshot #0 refers to IR 0010, computed after it`. With the fix: 5/5 pass.

**Measured** (200 fresh runs per row, `gcjit-min.lua 4000`, BASE and FIX in one job):

| row | x86_64 | arm64 |
|---|---|---|
| BASE default | 35 segv | 82 segv |
| BASE `setpause 0` | – | 168 segv |
| BASE `-O2` | 75 nil-field errors | 0 |
| FIX, all three rows | 0 | 0 |

The results of the fixed build are identical under `-jon`, `-jon` with `setpause 0`, and `-joff`.

**Former open edge, closed:** the weak self-linking side trace and the weak LOOP-linked side trace keep their head-check behaviour through `asm_gcstep` (see above). This is defensive: a trace with an explicit GCSTEP starts from a non-empty parent snapshot, so it cannot link to itself or form a LOOP today, and neither branch is reachable.
