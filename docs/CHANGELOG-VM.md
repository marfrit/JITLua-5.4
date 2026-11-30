# VM changelog — fixed divergences from PUC Lua 5.4.9

Former known bugs and pending items of JITLua-5.4 that are fixed, with the
technical notes kept for traceability. User-visible differences that remain are
in [DIFFERENCES.md](DIFFERENCES.md). Unless an entry says otherwise, the fixes
target x86_64 (GC64) and arm64.

## Language and VM

- JIT (1.0.1): a side trace that started at the FORL exit of an integer loop
  emitted the FORL decrement before its initial snapshot, and the implicit GC
  check at the trace head exited with that snapshot. The exit restored the
  loop index from a spill slot that had not been written yet, so the
  interpreter continued with a garbage index: SIGSEGV on a hoisted array
  load, or a nil read (`attempt to perform arithmetic on a nil value`).
  Loops that keep integers outside the inline range in tables trigger it,
  because their int64 stores count as allocations and give the trace a head
  GC check (sha256 over 64-bit words: about 17 of 100 runs crashed). The side
  trace now takes an explicit GC step after the snapshot, as replayed sunk
  allocations already did (`lj_snap_replay`), and assert builds check that
  a head GC check never exits with a ref computed after it.
  `tests/d54/gcjit_01_forl_side_gcstep.lua`, `docs/gcjit-fault.md`.
- JIT, arm64: `asm_fload` allocated a GPR for a number FLOAD (the NEG/ABS
  mask in the GG_State) but emitted an FPR load, so it wrote an FPR that was
  never allocated. arm64 NEG/ABS do not read the mask, so the load is dead and
  is only assembled with dead-code elimination off (`-O0`, `-O-dce`); a trace
  with a float unary minus or `math.abs` then could clobber a live FPR.
  `tests/d54/io_03_write_number.lua` crashed at opt level 0 once its
  `io.write` loop compiled. The load now gets an FPR.
- JIT: a compiled call of `ipairs` on a table whose metatable has `__ipairs`
  recorded a call of that metamethod, although Lua 5.4 has none and the
  interpreter's `ipairs` ignores it (`lib_base.c` `ffh_pairs`). The trace
  then held a frame the VM never pushed, and every slot behind it was off:
  SIGSEGV at `-O0`..`-O3` on x86_64 and arm64, `rec_check_slots: slot N type
  mismatch` in the assertion build. Penlight's `tablex.readonly` proxies
  carry `__ipairs`; its `tests/test-tablex.lua` failed in about one run in
  ten under `-jon`, whenever a trace reached that call (arm64 assertion
  build 11 of 200, 23 of 60 with `-Ohotexit=1`). Stock LuaJIT 2.1 did not
  show it (0 of 700 runs). The
  recorder now takes the metamethod path of `ipairs` for cdata only, as the
  VM does (`recff_xpairs`). `tests/d54/iter_04_ipairs_no_mm_jit.lua`.
- JIT: a side trace that started at the FORL exit of an integer loop crashed
  when the parent trace had only loaded the loop's step from its own slot
  (SIGSEGV at `-O0`..`-O3` on x86_64 and arm64; the assertion build stopped
  in `lj_snap_replay`). The shape: the step expression is a direct call of a
  C function that is not compiled (`for j = 1, n, utf8.len(s) do`), so the
  trace is cut at the call and the next one starts right before the FORI,
  which loads the three slots from the stack; the loop is unrolled, its trip
  count changes later and the FORL exit gets hot. The exit of an integer
  FORL restores the index minus the step (`SNAP_FORDEC`, the entry above),
  and a slot the trace never changed is not in the snapshot, so the replay
  read reference 0 for the step. `lj_snap_replay` now loads a step that is
  not in the snapshot from the stack, where `lj_snap_restore` reads it too.
  `tests/d54/for_09_stitched_header.lua`.
- JIT: the FORI of a loop with a limit beyond int32 is recorded. A trace
  around an enclosing loop ended there (`NYI: bytecode FORI`), so a short
  `for j = 1, math.huge do ... break end` inside a hot loop left everything
  around it to the interpreter (x86_64 `-jon`, 3e6 passes: 0.5581 s, now
  0.1349 s; arm64 0.1046 s, now 0.0227 s). The trace calls
  `lj_meta_forclipn`/`lj_meta_forclipi`, which push the entry for a loop
  that starts clipped and return 0 for any other, guarded; it holds the clip
  value as the limit. Not recorded: a numeric string as the limit, a start
  beyond the clip value. `tests/d54/for_10_clip_fori.lua`, design and
  figures in docs/notes/for-loop-54.md.
- `debug.setlocal` writing an int32 to the index of an integer `for` loop
  whose limit or step lies outside int32 (`for i = 1, math.huge`,
  `for i = 1, 1e10`): the loop continues from the written index, as in PUC
  (`lvm.c` `OP_FORLOOP`). It ended at once, because the int32 FORL path took
  the slot and read the low word of the boxed limit. The value is now stored
  in the float form a wide loop keeps an int32 index in
  (`lj_meta_forsetidx`). `tests/d54/for_11_setlocal_index.lua`.
- FFI: a file handle made by a C module (a `luaL_Stream` block with the
  `LUA_FILEHANDLE` metatable, which the io library accepts as a file)
  converts to its `FILE *` like the library's own handles, and to NULL once
  it is closed. It converted to the address of the `luaL_Stream` block, so
  `ffi.C.fputs(s, handle)` wrote through a wrong pointer. Compiled FFI calls
  leave such a handle to the interpreter. A trace that converts any other
  userdata is specialized to its kind and its metatable; for a userdata
  with a metatable it also guards that `registry["FILE*"]` is still the
  entry seen while recording, so the trace is left when the io library is
  opened later or the entry is replaced and that metatable becomes the file
  metatable. A userdata whose metatable is that entry is not compiled
  (`lj_cconv.c`, `lj_crecord.c`). `tests/capi/ffistream.c`,
  `tests/capi/ffilateio.c`.
- Integer `for` loops with an int32 initial value and step and a limit
  beyond int32 (`for i = 1, math.huge`, `1, 1e10`, `1, math.maxinteger`,
  the descending mirrors) run on the int32 path while the index fits and are
  compiled. Since the 5.4 rework they were wide loops: one C call per
  iteration and never recorded (x86_64 `-jon` 0.586 s where the 2.1 coercion
  to a float loop took 0.011 s). `lj_meta_for` stores the clip value
  `INT32_MAX - step` (`INT32_MIN - step`) in the limit slot and keeps the
  real limit in a per-thread list keyed by the slot; the exit edge of the
  int32 FORL paths (x86_64 and arm64) asks `lj_meta_forclip` when the limit
  equals the clip value, which continues a clipped loop as a wide loop.
  FORI/JFORI send a limit equal to the clip value to C once per loop start,
  a recorded FORI guards against it, and every guard of a compiled integer
  FORL exits to the FORL with the index before the increment (a snapshot
  entry flag, `SNAP_FORDEC`, restores the incremented index minus the step,
  so the loop code is unchanged), so the interpreter decides.
  PUC's iterations and integer control variable are unchanged; the debug
  library sees and writes such a loop in its wide form, as before. Recorder:
  a widened 47-bit constant limit is no longer read as its low word
  (`find_kinit`). `tests/d54/for_07_clip_compiled.lua` (the loops get a
  trace), `for_08_clip_iterations.lua` (iterations across the int32 bounds).
  Design and measurements: docs/notes/for-loop-54.md.
- JIT: a GC check at the head of a compiled inner loop set live locals of
  the enclosing loop body to nil. The generalised dead-slot clearing looked
  for the loop's back edge by scanning forward from the trace's start for the
  first backward jump; an inner `break` that the parser threads to the outer
  loop's back edge, or a `goto` to the LOOP of an enclosing `repeat`, is such
  a jump, so the outer loop's register bound was taken and the slots above it
  cleared (`attempt to index a nil value (local 'a')` at `-O0`..`-O3`, x86_64
  and aarch64). The clearing is back to the stock rule: only traces that read
  a weak table clear the slots above the loop's registers, and no bytecode is
  scanned per GC step. Other compiled loops keep their dead slots alive until
  the trace exits (IMPL-DEFINED, entry "A compiled loop whose allocations the
  JIT eliminates" in DIFFERENCES.md). `tests/d54/gc_14_jit_outer_loop_slots.lua`
  (nested `break`, `for` outer loop, `goto` to `repeat`, weak trace).
- The dump format version is 0x85. The parser keeps a table constructor or
  closure at the free register and the VM takes `dst+1` as the live top of
  their GC check, so bytecode written before that change (version 0x84) loses
  live locals above the destination when the atomic phase clears the slots
  above the top. Such a dump is now refused with the normal "cannot load
  incompatible bytecode" error instead of loading
  (`tests/d54/dump_04_old_version.lua`; PUC refuses a foreign version too).
- Ephemeron convergence is linear in the number of entries. Each pass
  traversed every ephemeron table again until no value was newly marked; a
  chain whose keys are reached only through the previous entry's value took
  one pass per link, i.e. quadratic work in one atomic step (LuaJIT's mixed
  pointer hash does not follow the chain order, which PUC's often does). After
  two plain passes the atomic phase now indexes the pending entries (white
  key, white value) by key in a temporary hash; while it converges `gc_mark`
  reports each newly marked object, and the values of its entries are queued
  and marked. Ephemeron tables found during the convergence are indexed as
  they appear; without memory for the index the plain passes finish the
  fixpoint. One full collection over a 20000/40000-entry chain, `-joff`,
  interleaved medians of 7: x86_64 2.22/11.81 s before, 0.0085/0.0214 s
  after (PUC 0.086/0.197 s, single run); aarch64 0.32/1.38 s before,
  0.0033/0.0041 s after (PUC 0.015/0.025 s); the base values spread widely
  (x86_64 9.8-16.5 s at 40000) with the hash layout, the new ones do not
  (`tests/bench/ephemeron-chain.lua`; `tests/d54/gc_16_ephemeron_chain.lua`
  checks the fixpoint over one table, two tables and a nested table).
- `collectgarbage("stop")` holds across `"collect"` and an explicit step.
  The end of a collection set the normal threshold, so after `"collect"` or
  `step(0)` the collector ran automatically again while `isrunning` said
  false (200000 garbage tables grew the heap by 66 KB instead of PUC's 14 MB),
  and `step(n)` while stopped computed its debt against the parked threshold,
  did nothing and returned false. As in 5.4 (`lapi.c` `lua_gc` with
  `g->gcstp`, `lgc.c` `luaC_step`), `lj_gc_step` does nothing while the user
  stop is set, the end of a cycle keeps the threshold parked, and a step of
  `n` KB while stopped does `n` KB of work and reports the end of a cycle
  (`tests/d54/gc_15_stopped_collect.lua`).
- The parser no longer reads the name of an invalidated label when it
  resolves backward gotos at the end of a scope (`gola_fixup`): a `goto`
  that leaves two nested scopes made it dereference a nulled name, which the
  sanitizer build reports as undefined behaviour (x86_64 and aarch64, found
  by `tests/d54/gc_14_jit_outer_loop_slots.lua`); the generated code is
  unchanged.
- `luajit -bl` printed the jump targets of forward jumps and loop exits as
  numbers near 2^48 (`=> 281474976645133`): `jit.util.funcbc` returns the
  instruction as a signed 32-bit integer, and `src/jit/bc.lua` shifted it with
  the 64-bit `>>`. The D and B fields are masked now; `tests/jitutil-smoke.sh`
  checks every target of a `-bl` listing with loops and forward jumps
  (`tests/lib/bclist-fixture.lua`, `bclist-check.lua`).
- Wide integer `for` loops keep plain numbers in their slots. The private
  state object the first 5.4 implementation kept in `FOR_IDX` was reachable
  through the debug library: `debug.setlocal` on the step slot of a float
  loop made `lj_meta_forl` read the float as the state object (SIGSEGV and a
  write through a forged pointer, x86_64 and arm64, `-joff` and `-jon`), a
  state copied into another loop jumped to another function's loop body,
  `debug.getlocal` showed a userdata, and every loop start allocated. Now
  index, converted limit and step are numbers in their canonical encoding
  (an int32 index next to a wider limit or step as a float, see
  `docs/DIFFERENCES.md`); `lj_meta_forl` checks every slot, raises a clean
  error for a value it cannot use, decides with an overflow-free limit test
  (PUC's iterations), takes the body PC from the FORL instruction (a JFORL's
  from its trace) and hands a loop whose values fit int32 again back to the
  int32 path. Boxing the control variable or the limit steps the collector
  (`lj_gc_check_fixtop`): `for i = 1<<50, (1<<50)+3e6` grew the heap by
  about 200 MB, now it stays flat like PUC's. The recorder aborts unless the
  slots are all int32 or all floats. `tests/d54/for_03_wide_state.lua`,
  `for_04_forged_state.lua` (mode B), `for_05_wide_gc.lua`. Design:
  docs/notes/for-loop-54.md.
- Numeric `for` loops started inside a trace (a recorded FORI). The recorder
  called `lj_meta_for` on the live slots before the interpreter ran the FORI
  and converted with `CONV int.num check`, which failed on every
  non-integral limit (`for i = 1, #t/2` with an odd length: a side exit per
  run and about 100 side traces); it now classifies without side effects
  (`lj_meta_forkind`) and converts like `forprep`: floor/ceil under an int32
  range guard for an integer loop, `tonumber` for a float loop, where an
  int64 limit now gets `CONV num.i64` (it got `num.int`: 0 or 1 iterations
  instead of PUC's for `for i = 0, math.maxinteger, 1.0`), and a float FORI
  enters on an unordered comparison (a NaN limit ran 0 times compiled, once
  in PUC and the interpreter), while the guard that a compiled float FORL
  is left holds for an unordered comparison too (a side trace resumed the
  loop for a second run). A zero-trip loop is recorded as a guarded
  skip instead of aborting the trace. `tests/d54/for_06_rec_limits.lua`.
  Measured (`-jon`, median of 7, interleaved): the half-limit loop 25x
  faster on x86_64 and 41x on arm64, a zero-trip inner loop 26x/22x; the
  table is in docs/notes/for-loop-54.md.
- After a stack overflow whose `pcall`/`xpcall` closes `<close>` values on
  the error path (the VM chain, `lj_meta_tbcerr`), the stack keeps its
  normal limit again: the relimit of the unwinding ran while the top was
  still above the highest pending slot and could not shrink it, so the next
  overflow was reported as "error in error handling" (PUC: "stack
  overflow"), later recursions went deeper and `<close>` handlers of the
  deeper levels were refused. The chain relimits when it is done
  (`tests/d54/err_17_stkov_close_relimit.lua`).
- A boxed integer (in `[2^31, 2^32)` or outside the 47-bit inline range) is
  a string argument like any number: `lj_lib_checkstr`, `luaL_checklstring`
  and `load` convert it as `lua_tolstring` does, so `string.len`, `upper`,
  `sub`, `rep`, `gsub`, `string.pack("z", ...)`, `table.concat`
  separators and `load` accept it as PUC's `luaL_checklstring`
  does (`tests/d54/str_05_checkstr_int64.lua`).
- `currentline` of a frame that has not executed its first instruction yet
  (a call hook) is the line of that instruction, as PUC's `luaD_hookcall`
  reports it (for a vararg function after `OP_VARARGPREP`), not
  `linedefined` (`tests/d54/debug_12_callhook_line.lua`).
- Compiled `==`/`~=` with `__eq` follows the 5.4 selection like the
  interpreter: the first operand's handler, else the second's. The recorder
  kept the 5.1 rule (identical handlers on both sides), so a compiled
  comparison of an object with `__eq` against a plain table or one with
  another handler skipped or mixed up the call (SIGSEGV under `-jon`, wrong
  call counts). `tests/d54/meta_09_eq_jit_select.lua`.
- `collectgarbage("step", n)` with `n > 0` works off `n` KB of extra debt
  before it returns, as PUC's `incstep` does, so a larger `n` finishes a cycle
  in fewer calls and a huge one in a single call (`gc.lua:201/205`); a
  negative `n` postpones the next collection by that much. The end of a
  cycle clamps the debt like 5.4 `setpause`: nothing is owed into the next
  cycle and the threshold never lies below the current total
  (`tests/d54/gc_10_step_size.lua`, `gc_08_step_return.lua`). The number
  of basic steps per cycle is still the collector's own work unit.
- The Lua 5.4 numeric `for` rules, following PUC's `forprep`/`forlimit` and
  `OP_FORLOOP`. `lj_meta_for` decides the loop kind from the initial value
  and the step only: both integers make an integer loop, whose limit is
  converted with floor/ceil, clipped at the integer bounds or skipped, and
  whose iteration count is precomputed as unsigned 64 bit so the index wraps
  without an overflow test; otherwise a float loop converts all three with
  `tonumber`. Small integer loops keep the int32 FORI/FORL fast paths; a wide
  one keeps PUC's index, count and step in a private state object in FOR_IDX
  (one allocation per loop start) and costs one C call per iteration
  (`lj_meta_forl`). FORI/JFORI and FORL/IFORL recognise it in both the x86_64
  and arm64 VMs; step zero and the operand errors now use PUC's texts
  (`'for' step is zero`, `bad 'for' <what> (number expected, got <type>)`).
  A wide loop is not recorded (NYI abort, the interpreter runs it), so the
  `tvisi64any` pre-load and int64-to-float conversion in the recorder are
  gone; integral float loop values are no longer narrowed into an int32
  trace, which kept the control variable an integer where PUC has a float.
  A float loop with a NaN limit now runs its body once like PUC: FORI entry
  treats an unordered comparison as "not past the limit". Covered by
  `tests/d54/for_02_54_rules.lua`; `for_01_int64_control.lua` left
  `tests/known-bad.tsv`. Design and measurements: docs/notes/for-loop-54.md.
- 5.4 library and message parity, second group. `ipairs`/`pairs` take any
  value as PUC's `luaL_checkany` does: the iterator is returned and a
  non-table fails on the first step ("attempt to index a number value" for a
  number, "table expected, got number" from `next`); the assembler handlers
  fall back to the C handler for such values and the recorder aborts the
  trace instead of keeping the argument as a result
  (`tests/d54/iter_02_ipairs_pairs_any.lua`). `luaL_checkinteger`/
  `luaL_optinteger` and `lj_lib_checkint`/`optint` are exact: a number or
  numeral string without an integer representation raises "number has no
  integer representation" instead of truncating, covering `string.byte/sub/
  rep/char`, `%c`, `select`, `tonumber` base, `table.unpack`, `utf8.char`,
  `math.random(seed)`, `collectgarbage` step and debug levels
  (`arg_02_integer_representation.lua`). `io.write` renders a float with
  `LUA_NUMBER_FMT "%.14g"` (`3.0 -> "3"`, `-0.0 -> "-0"`)
  (`io_03_write_number.lua`); its trace path records strings, integers and
  floats (a float through the `G14` mode of `TOSTR`, the same `%.14g` the
  interpreter uses, `tests/lib/io-write-jit.lua`) and 64-bit integers (exact
  decimals through `lj_strfmt_i64`, like `LUA_INTEGER_FMT`), and aborts for
  other arguments; the file-handle metatable now has only
  `__index`/`__gc`/`__close`/`__tostring`/`__name` as direct keys and the
  methods behind `__index`, as PUC's `createmeta` does
  (`io_04_file_metatable.lua`). `math.min`/`max` are PUC's `lua_compare`
  loops: the winning argument keeps its integer/float subtype, a numeric
  string next to a number raises the compare error, two strings compare
  lexicographically, ties keep the first argument, NaN and signed zero follow
  PUC; the assembler fast paths stay all-integer/all-float and send a mixed
  list to C, with Intel MIN/MAX and ARM `fcsel` keeping the running best on
  NaN and ties (`math_03_minmax_54.lua`; interleaved medians of 7 on x64 and
  arm64 show the integer fast path and `ipairs` unchanged, all-float within
  1%). `collectgarbage("step", n)` follows PUC's debt rule: a negative step
  only lowers the debt and returns false, true only when a cycle ended
  (`gc_08_step_return.lua`); a stepmul that stores as 0 does one collector
  step, never a full collection; `pause`/`stepmul` use PUC's byte/4 storage and
  return the previous value (1234 -> 208, 5678 -> 556); the defaults stay
  the measured LuaJIT speed policy 300/200 (PUC 200/100 is IMPL-DEFINED in
  docs/DIFFERENCES.md, only the first deprecated setter return differs),
  `incremental` applies pause/stepmul, the standalone interpreter starts
  generational as `lua.c` does, and the corpus `gc.lua` now completes its
  JIT arms (interpreted A still has the dead-slot difference)
  (`gc_09_params.lua`). `load`/`loadfile` echo the requested mode string
  ("attempt to load a text chunk (mode is 'bx')",
  `load_02_mode_message.lua`), `setmetatable`'s second argument reports
  "nil or table expected, got number" (`meta_07_setmetatable_msg.lua`), and
  `debug.getinfo` checks a function first and then requires an exact integer
  level (`debug_08_getinfo_arg.lua`). `getfenv`/`setfenv`, `loadstring`, the
  global `jit`/`bit` tables, the `package.preload` modules and PUC's absent
  names are documented as additive extensions, with a differential test that
  only enumerates them through the documented allowlist
  (`ext_01_extra_names.lua`).

- 5.4 parity in the library and the error messages, five fixes.
  `coroutine.isyieldable([co])` now reports a fresh, suspended and dead
  coroutine as yieldable (it tested the caller's C-frame nesting, which a
  pure LuaJIT coroutine does not have; `tests/d54/coro_04_isyieldable.lua`).
  `ipairs` keeps its control key as a 5.4 integer and wraps it with
  `lua_intop(+, i, 1)` instead of truncating to int32, and takes the C path
  for a metatable or a key outside int32 (`meta_06_ipairs_wrap.lua`).
  `table.remove` was rewritten in C to PUC's `luaL_argcheck((unsigned)pos-1
  <= (unsigned)size)` semantics: an empty table with `pos 0` removes `t[0]`,
  `pos == size+1` is allowed and clears `t[size+1]`, a negative or zero pos on
  a non-empty table raises "position out of bounds", and it always returns one
  value (`tbl_05_remove_edges.lua`; the previous Lua emulation skipped the
  empty branch and accepted pos 0). An arithmetic or comparison error names
  the non-callable metamethod as PUC's `luaG_typeerror` does, and type errors
  use a metatable's `__name` (`luaL_newmetatable` sets it; io handles report
  "FILE*" through their udtype) (`err_11_typename.lua`). The
  `table.remove` head is regenerated (`src/host/buildvm_libbc.h`).
- `table.concat` range arguments (Lua 5.4): start and end were read as int32,
  so `table.concat(t, "", math.maxinteger, math.maxinteger)` clamped and the
  "invalid value (%s) at index %d" message named 2147483647 instead of the
  5.4 integer, and a table keyed outside int32 was not found. Both bounds are
  exact 5.4 integers now (`luaL_optinteger`; a non-integral float raises
  "number has no integer representation"), the int32 fast path stays for the
  common case, and the general path walks int64 keys via `lj_i64_tvstore`.
  The index in the error message is a `lua_Integer` (`%s` placeholder).
  PUC's suite checks the message in `strings.lua:15` via 392/394;
  `tests/d54/str_04_concat_int64.lua` covers both extremes, an int32-crossing
  lexicographic range, fractional bounds and element formatting.
- `string.format` conversion rules (Lua 5.4): the format parser accepted
  specifications PUC rejects and printed others differently. Fixed after
  lstrlib.c's `getformat`/`checkformat`: the allowed flags per conversion, a
  width that must not start with `0` where `0` is no flag, a precision only
  where the conversion allows one, at most two digits for width and precision,
  a specification of 21 characters or more answered as "invalid format (too
  long)", `%q` refuses every modifier ("specifier '%q' cannot have modifiers"),
  `%F`/`%I`/`%t` are "invalid conversion '<spec>' to 'format'", a missing
  argument says "no value" (was "value expected"), and a `%s` with modifiers
  raises "string contains zeros" before it is formatted and appends a string
  of 100 bytes or more without a precision as it is. A value without a pointer
  is `%p`-formatted as "(null)", a real pointer under the same width, and the
  `'-'` flag and width apply to both (the specifier is rewritten to `s` in
  lstrlib.c). PUC's suite checks the rules in `strings.lua:160-194` and
  `strings.lua:15` via 371-385; `tests/d54/fmt_03_format_rules.lua` and
  `tests/d54/fmt_04_ptr.lua` cover every rejected and accepted specification.
- The x86_64 `__eq` fast path once more reaches the int64 box comparison:
  the new helper branch label reused the number `6` of the "RA/RD hold both
  TValue words" label, so an interned int64 userdata went into the
  metatable read and crashed (`math.maxinteger == math.maxinteger`).
- `collectgarbage("isrunning")` and the user stop flag: the answer was derived
  from the GC threshold, and an explicit `collectgarbage("step")` reset that
  threshold, so after `collectgarbage("stop")` the collector ran again and
  `isrunning` said true; `"collect"` did the same. 5.4 keeps `GCSTPUSR`
  (lapi.c): a step clears the flag only for the duration of the step and
  restores it (threshold included), `luaC_fullgc` ignores it, and `isrunning`
  reports the flag. `GCState.stopped` holds it now.
  PUC's suite checks this in `gc.lua:209`;
  `tests/d54/gc_06_stopped_flag.lua` covers stop, step, collect and restart.
- `collectgarbage` inside a `__gc` metamethod: 5.4 stops the collector
  internally while a finalizer runs (`lapi.c`, `GCSTPGC`) and returns -1 for
  every option; `luaB_collectgarbage` turns that into fail, i.e. nil. Here
  every option answered normally (a full collection, memory figures, the mode
  name). The finalizer call now sets `gc.finalizing` for the duration, and
  `lua_gc` returns -1 while it is set; the base library pushes nil for count
  and for the -1 result. PUC's suite checks it in `gc.lua:699`;
  `tests/d54/gc_07_finalizer_collectgarbage.lua` covers all eight options.
- `__eq` selection (Lua 5.4): equality used the 5.1 rule, i.e. both operands
  had to carry the same `__eq` handler, so comparing a plain table or userdata
  against one with a handler never called the metamethod and
  `set == {3,5,1}` was false. 5.4 (`lobject.c luaV_equalobj`) uses the first
  operand's handler, and only if it has none the second one's, passing the
  operands in source order. The C helper `lj_meta_equal` now implements that,
  and the assembler fast paths of x86_64 and arm64 no longer take their "not
  equal" shortcut when the first operand lacks a handler: they fall through to
  the helper, which also owns the negative cache. The x86 and arm backends send
  every such comparison to the helper (no inline second-operand check there).
  PUC's suite checks this in `events.lua:299`; `tests/d54/meta_06_eq_54.lua`
  covers one-sided handlers, the first-handler rule, call order, the handler
  result as truth value, and the `Set` case from events.lua.
- String to number conversion (Lua 5.4 numeral rules), one conversion for the
  interpreter, the library and compiled code. Four defects, all in the two
  functions every such conversion goes through (`lj_strscan_scan`, and
  `str2num` in `lj_meta.c`): `"inf"`, `"infinity"` and `"nan"` were accepted
  as numbers in arithmetic, as library arguments and as `for` bounds (PUC:
  not numerals); `"0x1e" + 0` was the float 30.0, because the hex digit `e`
  was taken for an exponent; a string denoting an integer outside int32 next
  to a float operand (`"9223372036854775807" + 0.5`) returned the integer
  operand; and the always-double conversion (`lj_strscan_num`: library
  number arguments, and `IR_STRTO` in compiled code) gave -0.0 for `"-0"`
  and 1.8e19 for `"0xffffffffffffffff"`, where 5.4 converts the integer 0
  and the wrapped integer -1. The last one made `1 / s` and `s ^ 1` differ
  between the interpreter and a trace. Also: `%d`/`%x` convert a numeric
  string exactly (`string.format("%d", "9223372036854775807")` raised), and
  the recorder of the string functions no longer converts a string argument
  in place before the function runs (`("hello"):sub("0xffffffffffffffff")`
  returned `"hello"` in the recorded iteration, `"o"` otherwise).
  `tests/d54/numeric_08_strcoerce.lua`.
- `string.format("%s", v)` in compiled code with an integer outside int32
  wrote the number without looking for a `__tostring` in the number
  metatable; the interpreter called it. The lookup is recorded now, and with
  a method the conversion is left to the interpreter, as for `tostring`.
  `tests/d54/tostring_09_format_i64mt.lua`.
- String arithmetic subtypes (Lua 5.4): a numeric string that denotes an
  integer (`"2"`, `"0x10"`) is an *integer* operand in 5.4 (`luaV_tonumber_`),
  so `5 + "2"` is the integer 7, `- "2"` the integer -2, `5 % "2"` the integer
  1 -- above 2^53 the value itself changes, not only the subtype. The
  interpreter already did this (`lj_meta_arith`), but the recorder emitted
  `IR_STRTO` (float-only) for every string, so JIT-compiled `+ - * %` and
  unary `-` gave a float where PUC gives an integer. A traced float path
  cannot be guarded: the slot may hold `"2.0"` at record time and `"2"` at
  run time (or vice versa), flipping the subtype -- and the value above
  2^53 -- under a committed trace, and `IR_STRTO` leaves no string form to
  guard on. So a string operand now leaves those five operations to the
  interpreter (`lj_trace_err` `BADTYPE`, the same escape as the existing
  i47w/i64 punts); `/` and `^` keep the traced `IR_STRTO` path because 5.4
  gives a float there for every string form. That the STRTO double is the
  value the interpreter computes holds since the string-to-number entry
  above; before it, `"-0"` and a wrapping hexadecimal integer differed.
  `tests/d54/numeric_05_strarith.lua` (both operand orders, hex, whitespace
  and exponent strings, values above 2^53, non-numeric strings, and the
  reverse `"2.0"`-then-`"2"` case) passes modes A, B@0..3 and R on x86_64
  and arm64; the pure-numeric arithmetic path is untouched. A loop with such
  an operation is not compiled: the recorder aborts until the loop is
  blacklisted (11 attempts measured), an inner loop without string
  arithmetic stays compiled, and a loop that sees a string operand only
  later keeps its trace and leaves it at that operand.
- Arbitrary `_ENV` values: LuaJIT stored only a table as a function
  environment, so `load("return _ENV", nil, nil, 123)()` returned the global
  table and a non-table env was silently ignored. The function now carries the
  `_ENV` value itself (`GCfunc.envv`, any type): a table keeps the GGET/GSET
  fast path, any other value is indexed through the generic metamethod path in
  the interpreter and the JIT, and a nil env errors with PUC's "attempt to
  index a nil value (upvalue '_ENV')" -- before this fix that case SEGFAULTED
  in the VM (a NULL env table fed to the GGET/GSET lookup). `calls.lua` line
  359 now passes; tests `env_05_envvalue`, `env_06_nilenv` (the nil-env crash),
  `env_07_udenv` (userdata env, modes B,R).
- `__call` chain argument prepending (calls.lua lines 171/193): a
  chain of callable tables now prepends one callable object per chain level,
  innermost first, until the first plain function, in the interpreter and in
  the recorder. The chain is bounded by the Lua stack like PUC (no fixed
  depth limit), so a cyclic or over-long chain raises the ordinary catchable
  "stack overflow", which pcall/xpcall directly on the chain catch like any
  other runtime error. calls.lua mode A now differs only in the `string.dump`
  private-format FORK at its binary-chunk section (line 474), which is listed
  in tests/known-different.tsv; mode B passes. Setting up such a call can
  grow and move the stack (`tests/d54/call_05_chain_stack_move.lua`). x64
  (GC64) and arm64 only; the other interpreters resolve one level, as before.
  See docs/notes/callchain.md.
- pcall/xpcall C-call nesting bound: nested pcall/xpcall calls are
  bounded at PUC's LUAI_MAXCCALLS (200) with "C stack overflow" and a
  repeatedly erroring message handler ends in "error in error handling"
  (`tests/d54/err_04_ccall_bound.lua`).
- Cross-coroutine C-call nesting. PUC's `lua_resume` gives the
  resumed thread the resumer's C-call count + 1, so the usable pcall depth
  inside a coroutine is lower by the resume nesting. The coroutine
  resume/wrap fast paths (`vm_x64`, `vm_arm64`), `ffh_resume` and the C API
  `lua_resume` apply that formula and raise the resume itself as "C stack
  overflow" at the 200 bound, before any coroutine state is mutated. The
  deltas against the top-level pcall depth match PUC 5.4.9 in `-joff`/`-jon`
  on both arches (`tests/d54/err_06_coro_ccallnest.lua`). The pcall frames a
  coroutine is suspended in are not counted again by the next resume and take
  nothing off the new count when they return, as in PUC
  (`tests/d54/err_10_resume_pending_pcall.lua`).
  The first attempt crashed at ~200 levels on x86_64 because its fast-path
  block loaded the resumer via `KBASE` (r15), which is the caller's bytecode
  constants base and survives the resume: the next string-key opcode read
  through a `lua_State` pointer (`lj_BC_TGETS`, `and 0xc(%rax)` with a small
  `rax`). It was not a C-stack limit of the fallback: the bound handler runs
  at depth and returns cleanly. `tests/d54/err_07_resume_chain.lua` guards
  the crash and probes 1000 nested resumes and wraps, which must end in a
  caught error on both arches.
  The close side is bounded too: `coroutine.close`, `lua_closethread` and the
  wrap-error close give the closed thread the closer's count + 1, and
  `lj_meta_tbccloseall` raises "C stack overflow" when that count is already
  at the bound and a `__close` handler is pending (PUC errors when the C call
  into the handler reaches it; with no pending handler PUC does not error).
  A deep close chain now ends in PUC's error at its 198th thread instead of
  exhausting the native stack (was SIGSEGV at depth 200000 on both arches),
  `tests/d54/err_09_close_chain.lua`. A close refused that way calls no
  handler and leaves no to-be-closed slot pending on the reset thread.
- C-call bound for every call from C into the VM. A C function that calls
  back into Lua, which calls the C function again, was not bounded: the count
  (`L->ccallnest`) covered pcall/xpcall and coroutine resume/close only, PUC
  counts every call through the C boundary (`L->nCcalls`, ldo.c `ccall`,
  `LUAI_MAXCCALLS` = 200). `local function foo() return string.gsub("a", ".",
  foo) end` ran until the native stack was gone: SIGSEGV with and without the
  JIT on both architectures, also from `tests/corpus/puc54/cstack.lua` (lines
  47-65). Other shapes (a `table.sort` comparator, `__lt`/`__len`/`__tostring`
  called through the C API, `lua_call` from a C module) ended in the Lua
  "stack overflow" after 10000 to 33000 C levels, or died the same way,
  depending on the size of the C frames.
  The same counter now takes one level for every call from C: `lua_call`,
  `lua_pcall`, `lua_cpcall`, the metamethod calls of the C API
  (`lua_gettable`, `lua_compare`, `lua_concat`, `luaL_callmeta`, ...), the
  `__close` handlers called from C (`lua_closeslot`, `lua_settop`, a returning
  C function, `coroutine.close`, error unwinding), finalizers and message
  handlers. At the bound the call is refused with PUC's recoverable "C stack
  overflow"; like PUC (`luaE_checkcstack`) the 20 levels above the bound stay
  usable while that error is handled, then it is "error in error handling".
  `lua_pcall` and `lua_cpcall` return the error, the message handler of
  `lua_pcall` included. The depths are PUC's: 197 for the gsub recursion of a
  standalone script, 99 with a pcall or an `__index` function in each cycle,
  199 for a C function recursing through `lua_call` in a fresh state
  (`tests/d54/err_12_ccall_reentry.lua`, and `tests/capi/ccallbound.c`, which
  is built against both libraries and must print the same). The main thread
  starts at 1 instead of the former stand-in of 3, because the `lua_cpcall`
  and `lua_pcall` of the standalone executable now count themselves.
  All of it is C code at the C-side entries (`api_vm_call` in `lj_api.c`,
  `lj_meta_tbccloseall`, `gc_call_finalizer`, `lj_err_run`); the interpreter,
  the fast functions and the compiled code are untouched, and a call from Lua
  to a C function costs nothing new. A normal return restores the count. An
  error takes one level off for every frame it unwinds that was entered from
  C (`err_unwind`: `FRAME_C`, `FRAME_CP`), which is why every `lj_vm_call` and
  `lj_vm_pcall` caller has to count.
  `__close` handlers that run while an error unwinds get the nesting of the
  catching frame, as in PUC. PUC has unwound the C stack by then; here the C
  frames of the throw are still in place below the handlers. The difference
  is kept in `g->ccallslack`, and the handlers of an unwinding nested inside
  such a handler are refused ("error in error handling") once the sum passes
  the bound, so the C stack stays within about twice the C-call bound. A
  program whose `__close` handlers fail and start the next round of handlers
  ended in SIGSEGV before, also with pcall levels only
  (`tests/d54/err_13_close_unwind_nest.lua`; PUC does not finish that
  program in reasonable time, so the test runs without mode A).
  Two older defects of that unwinding path showed up in the new tests and
  are fixed with it (`tbc_closeunwound` in `lj_err.c`). The handlers were
  called from above the place of the error; after a Lua stack overflow there
  is no room left there, the stack check raised "error in error handling"
  from inside the unwinding, and depending on the frame sizes the result was
  that message instead of "stack overflow", or signal 11. They are called
  from right above the highest pending slot now. And the function kept its
  `level` pointer across that stack check: when the check moved the stack
  (after a collection in an earlier handler had shrunk it), a `__close`
  handler could be skipped without any error, 196 calls instead of 197 in 44
  of 400 runs of the dump/reload arm on x86_64.
  `cstack.lua` runs in the corpus now (`tests/t-guarded.tsv`).
  The main thread also starts with `LJ_CCALLNEST_BASE` 3, PUC's standalone
  baseline, so the absolute bound now matches PUC without changing any delta:
  pcall depth 197, resume `err@1` at depth 198, close failure at the 198th
  thread. The closed thread is left with a count of zero, so a thread reset
  by `lua_closethread` starts like a new one.
  Evidence: `docs/notes/resume-chain-crash.md`.
- pcall/xpcall are recorded in traces with an exact C-call counter
  (x64 and arm64; other targets keep them out of traces). The recorder emits
  the limit guard after the call setup and stores each change of `ccallnest`
  as the first instruction behind the snapshot that adds or drops the pcall
  frame, so memory matches every state a trace can leave to: by a guard or by
  an error raised in compiled code. An out-of-memory error inside a compiled
  pcall is caught by that pcall. Design and path table:
  `docs/notes/spectral.md`. `tests/bench/b5_pcall.lua` (x64 2M iterations):
  pcall 150->47 ms, xpcall 150->2.8 ms. Tests:
  `tests/d54/err_05_pcall_trace.lua` (the penlight test-pretty shape),
  `tests/d54/err_06_pcall_trace_paths.lua`, `tests/capi` `oom_pcall`.
- Out-of-memory error on the inline path of a fast function (stock
  LuaJIT 2.1 too): `tostring(number)` and the string functions allocate
  without setting `L->top`, and `lj_err_mem` pushed the message at a stale top
  below the frame, into a live frame of a caller. Seen as a crash in the
  interpreter when the allocator fails before the collector's threshold is
  reached (`tests/capi` `oom_pcall`, the JIT-off arm).
- `__gc` finalization for tables: implemented with PUC 5.4
  semantics. A table that receives a metatable with a `__gc` field is marked
  at that moment (a later added `__gc` does not mark it), resurrected for the
  call and collected on a later cycle, finalizers run in reverse marking
  order, an error in `__gc` is a warning, weak values are cleared before the
  call and weak keys in the next cycle, and `lua_close` runs the remaining
  finalizers. Implemented on x64 and arm64; the other backends need the same
  interpreter fast-path guard before they can be trusted for table
  finalizers (`tests/d54/gc_01_tbc_gc.lua`, `gc_02_table_finalizers.lua`).
- Userdata finalizers installed during `lua_close`: LuaJIT registers
  finalizable userdata when the collector separates unreachable ones, and
  `lua_close` separated again after every finalizer round, so a `__gc` that
  created a finalizable userdata -- or gave `__gc` to another userdata -- ran
  again in the next round, up to the close loop bound, with user code running
  after teardown started. PUC 5.4 registers nothing while closing (GCSTPCLS in
  `luaC_checkfinalizer`): the object is freed without a second call. The
  separator's userdata branch now leaves everything alone while
  `g->gc.closing` is set, and `lua_close` separates once before setting the
  flag, so what already had `__gc` -- reachable objects included -- is still
  finalized exactly once like PUC's finobj list. Tables were already covered
  by the check in `lj_gc_checkfinalizer`; FFI cdata by the disabled finalizer
  table. Tests `tests/d54/udfin_01_close.lua` (modes B,R, 20 s timeout) and
  `tests/capi/udfinal.c` (same counters as the PUC 5.4.9 reference).
- Array parts above 2^28 slots: with the array limit at 2^31-1 slots under
  GC64 the x64 interpreter (`shl RCd, 3` in TGETV/TGETB/TGETR/TSETV/TSETB/
  TSETR/TSETM) and the x86 and arm64 backends (a constant index fused as
  `8*index` in an `int32_t`) scaled the index in 32 bits: `t[2^29+n]`
  addressed slot `n`, and a constant index from 2^28 on addressed memory
  below the array on x86_64. All of them scale in 64 bits now
  (`tests/lib/array-huge.lua`, a 4.3 GiB table, in `tests/ci-box.sh`;
  docs/notes/asize64.md).
- Tail-call error names: a tail call to a C function (fast function
  or C closure) now keeps the Lua caller frame alive and enters the C function
  through a new `LJ_CONT_TAILRET` continuation frame that makes the caller
  return the C results. Error names resolve from the CALLT site, so LuaJIT
  reports the short `rep`/`move` like PUC 5.4, and `__call` resolving to a C
  function in tail position names the object (`err_02_tailname`,
  `err_04_tailcall_c`). Tail calls to Lua functions keep the frame-replacement
  path (constant stack depth); tail calls to C functions consume Lua stack,
  bounded by the C-call limit, like PUC. The caller frame is kept whole, a
  vararg frame included, so `debug.getlocal`/`debug.setlocal` at level 1
  inside the C function see the caller's locals. The trace recorder mirrors
  the same continuation frame, so traces keep recording such tail calls
  inline; a fast function that hands over to a metamethod (`tostring` ->
  `__tostring`) is not such a tail call and replaces its own frame as before
  (`err_08_tailcall_c_trace`). The mechanism and the model layout are in
  `docs/notes/tailname.md`. x64 (GC64) and arm64 only.
- `debug.getinfo(level, "t").istailcall` is true for every Lua
  function entered by a tail call, with or without a hook, in the interpreter
  and in compiled code. `BC_CALLT`/`BC_CALLMT` marks the frame it sets up in
  the tag of the frame's function slot; trace exits rebuild frames with the
  mark; the `"tail call"` hook event reads the same mark. As in PUC, a C
  function reached by a tail call is an ordinary call, a function entered by
  a tail call has no name for `debug.getinfo` option `n`, and a traceback
  prints `(...tail calls...)` after its level
  (`tests/d54/debug_05_istailcall.lua`; mechanism in
  `docs/notes/istailcall.md`). x64 (GC64) and arm64 only.
- Debug names PUC's `db.lua` checks after its tail-call section:
  metamethod frames are named without the `__` prefix (`index`, `add`, the
  bit operators included), the call of a generic `for` iterator is
  `for iterator`, a finalizer run by the collector is `metamethod '__gc'`;
  tracebacks take a nil message and skip levels like lauxlib
  (`...\t(skipping n levels)`); `nups` counts the upvalues of the closures
  made by `string.gmatch` and `coroutine.wrap`; `activelines` has the line of
  the function's `end`; code without debug info reports `(no name)` upvalues,
  `currentline` -1 and `?:-1:` positions; on x64, `coroutine.resume` of a
  coroutine ending in an error no longer crashes while a return hook is set
  (`tests/d54/debug_06_names.lua`).
- The number metatable did not apply to integers outside the inline
  47-bit range (boxed int64): after `debug.setmetatable(0, {__index = math})`,
  `(1):floor()` worked but `((1 << 50) + 3):floor()` raised, and `getmetatable`
  of such an integer returned nil (PUC returns the number metatable). The same
  representation leak made the C API report a box as userdata, and `<`/`<=` on
  a widened inline integer against a non-number skipped the metamethod
  (`lj_i64_compare`). Fixed in the interpreter (`itypemap`, `lj_meta_lookup`,
  `lj_obj_ptr`, `lua_getmetatable`/`lua_setmetatable`) and in the JIT
  (`lj_record_mm_lookup` and the `ff_getmetatable` fast function in
  `vm_x64.dasc`/`vm_arm64.dasc`). `lua_isuserdata`, `lua_touserdata`,
  `lua_topointer`, `luaL_testudata`/`luaL_checkudata`, `lua_rawlen` and
  `lua_rawequal` now treat a box as a number. Regression tests
  `tests/d54/i64_06_numbermt.lua` and `tests/capi/test_i64.c`.
- A state created without the base library (`luaL_newstate()` with no
  `luaopen_base`) segfaulted in `var_lookup` on any chunk that names a global:
  the 5.4 `_ENV` special case reads the interned `_ENV` string from
  `gcroot[GCROOT_ENVSTR]`, which `lib_base` installed only when the base
  library was opened; `lj_record.c` read the same root. The string is now
  interned at state creation (`lj_state.c`), so parsing and recording work on
  bare states. Regression test `tests/capi` `test_bare_state` (reads, writes,
  loops, `lua_getglobal`/`lua_setglobal`, and a JIT-on hot global loop); the
  portable PUC 5.4.9 parity check is `tests/capi/bare_state_ref.c`.
- Weak-table JIT loop hang (`closure.lua:37`; stock LuaJIT 2.1 hangs
  there too). A trace that reads from a weak table keeps its allocations, so
  the loop's GC check drives the collector, and the GC step at the loop head
  clears the dead stack slots, so a value the interpreter left there is not a
  GC root. A guard on the metatable and on its `__mode` field exits the trace
  when a table becomes weak (or strong) after the trace was compiled; the
  guard covers the table an entry is read from, the links of an `__index`
  chain and the metatable included (`weak_index_chain.lua`), and a side trace
  that reads a weak table makes its root trace clear the dead slots too
  (`weak_metatable_mode.lua`). Cause,
  fix and limits: `docs/bug-weak-table-jit-loop.md`; tests:
  `tests/d54/weak_*.lua`.
  Not a difference: a loop that allocates nothing never runs the collector, so
  a weak entry it only reads (`while x[1] do A = A+1 end`) stays. PUC 5.4 and
  `-joff` behave the same (`weak_noalloc_boundary.lua`).
- Integer equality in compiled code when a 64-bit result is inside the int32
  range. A trace carries the result of 64-bit integer arithmetic as an int64
  value, and only a result that fit int32 *while the trace was recorded* is
  narrowed under a guard; the other direction has no guard, so the same
  instruction can later produce a value inside int32 (an accumulator that
  passes through 0, `a[i] + b[i]` recorded on an iteration where the sum
  overflowed int32). `==`, `~=` and `rawequal` between such a value and an
  int32 value were decided from the two IR types, as "never equal":
  `local x = a[i] + b[i]; if x == 0 then` missed every zero once the loop was
  compiled, in all JIT arms on x86_64 and arm64. `lj_record_objcmp` now
  compares the 64-bit values (and `rawequal(int64, float)` compares exactly,
  as the equality bytecodes already did). The same state at the start of a
  side trace: the slot types come from the parent's snapshot, the stack from
  the exit handler, which writes an int64 inside int32 as an int32; the code
  after a loop that was left with such a value compared it wrongly and used
  it as a hash key under a guard that always failed. `rec_setup_side_i64`
  narrows such a slot under a guard before the first instruction is recorded.
  `rec_check_slots` in the assert build is strict again (it had been relaxed
  for exactly this state), and the assert build runs the d54 corpus with
  `-Ohotexit=1` in `tests/ci-box.sh` and `tests/ci-local.sh`. The
  representation rule as it really holds is at the top of `src/lj_record.c`.
  Test `tests/d54/i64_08_int32_reentry.lua` (red before in every JIT arm of
  the plain build); `tests/d54/i64_07_wrap_reentry.lua` for the wrap shapes.
- A numeric `for` loop with an integer control value outside int32, entered
  in compiled code. The interpreter runs such a loop as a float loop
  (`lj_meta_for` converts the value; see `docs/DIFFERENCES.md`). The recorder
  did the conversion on the stack and then used the slot's existing int64
  reference as if it were an int32: `for j = 2147483646, 2147483649` inside
  a hot loop ran 240 times in 200 rounds instead of 800, and the assert
  build stopped at "bad FORI argument type". `rec_for` now loads such a
  slot before the conversion and converts the reference the way
  `lj_meta_for` converts the value, under a guard that the value is outside
  int32 (a value inside stays an integer there). Test
  `tests/d54/for_01_int64_control.lua`, red before in every JIT arm; its
  comparison with PUC is the known-bad row for the float loop itself.
- The return hook of `tostring` after a `__tostring` call. The fast function's
  return event is fired from a note its call event leaves; the call event of
  the metamethod cleared it, so `tostring(obj)` had a call event and no return
  event. `lj_ffh_tostring` keeps the note across the call
  (`tests/d54/debug_07_tostring_hook.lua`).
- The return event of `coroutine.yield` (and of any C function that ends in
  `lua_yield`). PUC finishes that C call when the coroutine is resumed
  (`ldo.c` `resume` -> `luaD_poscall` -> `rethook`), so the event fires at
  resume time with the values passed to `resume` as the transfer values. The
  yield never returned through a path with a hook here, so under a `"clr"`
  hook the trace was one event short (`coroutine.lua:352/354`), and a
  coroutine that finished after a yield seemed to lose its last return.
  `vm_resume` (x64 and arm64) now calls `lj_dispatch_yret` on the
  resume-after-yield path when the return mask is set; it fires the event for
  the yielding frame, whose function slot is still intact, and skips the
  pseudo-frame of a yield from a hook. A C hook that yields while it runs for
  a C function now gets the C-call boundary error instead of a pseudo-frame
  that could not be resumed (`tests/d54/coro_05_yield_return_hook.lua`).
- Return events of assembler fast functions under the return mask alone
  (`debug.sethook(f, "r")`). Such a function's results cover its function
  slot by the time it returns, so `lj_dispatch_ffret` fires the event from a
  note the call dispatch leaves (`L->hookff`); that note was only written
  with the call mask set, and `tostring`, `string.sub`, `math.max`, `next`,
  `pairs`/`ipairs` and about twenty more returned without an event. The call
  dispatch now runs while either mask is set and always writes the note; the
  call event stays behind the call mask
  (`tests/d54/debug_08_rethook_ff.lua`).
- The return event of a Lua function that ends in a tail call to a C
  function. The caller's frame is kept below an `LJ_CONT_TAILRET`
  continuation, and `cont_tailret` returned it without going through the
  return dispatch, so only the C function's return was reported; PUC finishes
  the caller with `luaD_poscall` after the C call (`lvm.c` `OP_TAILCALL`).
  `cont_tailret` (x64 and arm64) calls `lj_dispatch_tailret` when the return
  mask is set; it moves the results to the callee's slot, where PUC has them
  (the transfer values match), and fires the event with the line of the tail
  call (`tests/d54/debug_09_tailcall_c_rethook.lua`).
- `__close` handlers on the error path of a `pcall`/`xpcall` called from Lua
  (`locals.lua:955-980`, `coroutine.lua:238`, `locals.lua:463`). They ran
  from a C loop inside the unwinder (`lj_meta_tbccloseall_at` under
  `lj_vm_pcall`), with the C frames of the throw below them: a yield in one
  failed with "attempt to yield across a C-call boundary", and the discarded
  Lua function was debug level 2 instead of `pcall`. Now `err_unwind` leaves
  the pending slots registered, closes the upvalues, puts the error object
  above the highest pending slot and turns the protected function's frame
  into an anchor (its `FRAME_PCALL` link stays, the thread is its dummy
  function); the landing pad `vm_unwind_ff_eh` sees the anchor and runs
  `vm_tbcerr`, which calls `lj_meta_tbcerr` for one handler at a time as an
  ordinary VM call behind an `LJ_CONT_TBCERR` continuation linked to the
  anchor, as PUC's `finishpcallk` does with `luaF_close(..., yy=1)`. A
  handler can yield; an error in it is caught by the same pcall and replaces
  the error object for the remaining ones; xpcall's message handler applies
  to it, as in PUC; the anchor is a dummy frame for the debug levels. The
  pcall is counted out and its return hook fires after the last handler.
  `lua_pcall` from C, `coroutine.close` and the wrap error path keep the C
  loop, which PUC runs without yields as well
  (`tests/d54/close_09_errpath_cont.lua`; both backends).
- The label and goto limit of the parser. PUC keeps the visible labels and the
  pending gotos (forward `goto`s and `break`s until their label) in two lists
  of at most 32767 entries (`lparser.c` newlabelentry) and fails past that
  with "too many labels/gotos (limit is 32767)", a runtime error without a
  source position; the end of a loop adds its "break" label for a moment.
  This parser had no such limit (only the shared variable stack). Two counters
  in `LexState` follow PUC's lists, with the same message
  (`tests/d54/parse_03_label_limit.lua`).
- Debug levels inside `__close` handlers run by `coroutine.close`, by the
  error close of `coroutine.wrap`, by `lua_closethread` and by a protected
  call from C. The closed thread's frames, or the frames discarded by the
  error, were levels below the handler; PUC resets the CallInfo chain first
  (`lua_closethread`, `luaD_pcall`), so the handler's caller is the C
  function that made the protected call, or there is none. The closers set
  the thread's base to the bottom of its stack before the handlers run, and
  the unwinder hands a protected call from C the caller's base
  (`tests/d54/close_10_errpath_levels.lua`).
- `__tostring` must return a string (5.4 `luaL_tolstring`). The
  conversion paths `tostring()`, `print()`, `string.format("%s")`, the C API
  `luaL_tolstring` and the standalone message handler now enforce it: a string
  result passes, a number is converted, anything else raises
  "'__tostring' must return a string" instead of passing the wrong value
  through. The C fast function validates the result (no tail call), the
  x64/arm64 asm `tostring` string path falls back when the string base
  metatable has `__tostring`, and the recorder leaves any `__tostring` call to
  the interpreter (a trace cannot check a tail-called result; no trace abort).
  `__name` from the value's metatable, per-type base metatables included,
  names the default rendering, and `luaL_getmetafield` returns the field type
  again (it returned a boolean, so the `__name` branch in `luaL_tolstring`,
  `luaL_typeerror` never fired). `print()` uses `luaL_tolstring` per argument
  like PUC 5.4.9 and no longer calls a replaced global `tostring`.
  `table.concat` and `..` stay non-`__tostring` paths. A `__tostring` stored
  into a basic type's metatable later is seen by compiled code as well (the
  recorder records the lookup; a compiled store of the key clears the
  negative cache bit), and `string.format("%s")` calls the string metatable's
  method for a string argument. Tests
  `tests/d54/tostring_01..05`, the capi `tolstring` group; benchmark
  `tests/bench/b6_tostring.lua` (no-metamethod hot paths flat, the
  `__tostring` case +23 % interpreted and no longer traced); design and path
  table: `docs/notes/tostring54.md`.
- A stack overflow raised while the message handler itself is overflowing
  the stack was reported as the handler's own "stack overflow". PUC reports
  exactly this situation (luaD_growstack failing at ERRORSTACKSIZE) as
  "error in error handling" (ldo.c luaD_errerr). The first overflow grows the
  stack to LJ_STACK_MAX+LJ_STACK_ERREX for the handler; a second overflow in
  the handler then hit `lj_state_growstack`'s abort branch, which threw
  LJ_ERR_STKOV. It throws LJ_ERR_ERRERR now. `xpcall(loop, loop)` returned
  `false, "stack overflow"`; PUC returns `false, "error in error handling"`
  (`tests/d54/err_11_errerr_msg.lua`; the PUC suite file cstack.lua checks
  this on line 29).
- Names of values read through a table index. A constant integer key that
  fits PUC's `OP_GETI` (0..255, here `TGETB`) gives "field 'integer index'",
  any other key in a register (`TGETV`) gives "field '?'" unless it is a
  string constant loaded by `KSTR` (a key past the constant operand), which
  gives its text, or "method" for such a method call (ldebug.c `getobjname`,
  `rname`, `rkname`). `lj_debug_slotname` returned no name for both, so error
  messages had no variable info and `debug.getinfo(level, "n")` (also in a
  call hook) had no name for `t[2]()`. The parser now folds `-0` to the
  integer constant 0 (only the float `-0.0` must stay unfolded), so `t[-0]`
  is an integer-key index as in PUC (`tests/d54/debug_10_index_names.lua`).
- Error-path `__close` handlers when the error passes a C function (a
  `table.sort` comparator, a `string.gsub` replacement) on its way to the
  frame that closes the pending variables. With external unwinding the C
  frame's unwinding step closed the slots above it at once if a protected
  call from C caught the error, so the discarded Lua frames below the C
  function were debug levels of the handlers; without a catcher (a coroutine
  dying that way) it dropped the slots, so `coroutine.close` and the error
  close of `coroutine.wrap` never called their handlers. The C frame now
  keeps them registered (`unwindstack_keep`) for every catcher: pcall from
  the VM, `lua_pcall`/`lua_cpcall` at their own level (the handler's caller
  is the C function that made the protected call, PUC `luaD_pcall`) and
  `coroutine.close` for a dead thread (`tests/d54/close_11_errpath_cfunc.lua`).
  A yield through a C frame keeps its old path.
- Local variable limits as PUC's parser has them (lparser.c). A function
  declares at most 32767 locals in all (registerlocalvar, `SHRT_MAX`; the
  hidden control variables of the loops and the parameters count, labels
  and gotos do not): past that, `load` fails with "too many local variables
  (limit is 32767)", a runtime error without a position that also goes
  through an enclosing message handler. The count is taken when the
  variables become active (`var_add`), like PUC's adjustlocalvars. The
  200-active limit and the other `errorlimit` messages end in "near
  <token>" now, and a limit error in a parameter list names the function's
  line (it read an uninitialized `minline`). The variable stack shared by
  the functions being parsed (locals, labels and gotos, which stay there
  until the function ends) used 16-bit indices and failed at 65281 entries
  ("chunk has more than 65281 local variables"), a limit PUC does not have;
  `VarIndex` is 32 bit now. A child prototype's upvalue keeps the parent's
  local as its declaration number (`VarInfo.ord`, mapped back through
  `LexState.vlocal`) between the two upvalue fixups, since the 16-bit slot
  of the prototype cannot hold the stack index
  (`tests/d54/parse_04_local_limits.lua`).
- `string.len`, `math.deg` and `math.rad` are fast functions in assembler
  with a C fallback now, C functions as in PUC: `debug.getinfo` says
  `what = "C"`, source `=[C]`, hooks see a C frame without line events,
  and the argument errors are `luaL_checklstring`/`luaL_checknumber`'s
  ("got no value"; numbers and numeric strings converted; `math.deg` on a
  table with `__mul` fails instead of calling it). They were inherited Lua
  definitions (`LJLIB_LUA`, removed from `buildvm_libbc.h`, regenerated).
  The recorder emits `FLOAD str.len` after `lj_ir_tostr` and `MUL` by the
  doubles of PUC's `180.0/PI` and `PI/180.0` after `lj_ir_tonum`, so the
  JIT still inlines them. `table.move` already was a C function; the
  5.1 `table.foreach*`/`getn` Lua definitions exist only with
  `LJ_51COMPAT` (`tests/d54/debug_11_cfunc_builtins.lua`). Loop over one
  call, median of 7, base vs head in one box job per arch: `-jon` equal
  (x86_64 len/deg/rad 0.189/0.354/0.354 s for 2e8 calls; arm64
  0.076/0.103/0.103 s), `-joff` faster (2e7 calls, x86_64 1.105 -> 0.688,
  2.011 -> 1.152, 2.426 -> 1.672 s; arm64 0.287 -> 0.208, 0.415 -> 0.211,
  0.286 -> 0.227 s).
- Two messages of PUC's `errors.lua`. An argument error on a light userdata
  says "got light userdata" (lauxlib.c `luaL_typeerror`; a `__name` in the
  light userdata metatable still wins), operand errors keep "userdata"
  (`err_argtypename` in `lj_err_argtype`). The register limit reads
  "function or expression needs too many registers" (lcode.c
  `luaK_checkstack`) instead of "function or expression too complex"
  (`tests/d54/err_15_lightud_registers.lua`). With them, `errors.lua` runs:
  stepped over in a scratch copy, it differs from PUC only in the IMPL-DEFINED
  operand names (lines 176, 190, 191, 301) and the printed stack-overflow
  depth.
- Chains of short jumps failed to load. `bcemit_jmp` let the pending jumps
  to the current instruction join the list of the JMP it emitted there, so
  they took that JMP's final target; 33000 `do goto l; ::l:: end` blocks
  (each goto lands right before the next one) were all patched to the last
  label and failed with "control structure too long", where PUC loads them.
  Pending jumps now land on the new JMP like on any other instruction, and
  `fs_fixup_bc` threads a JMP to a JMP through to the final target (up to
  eight hops) where that distance fits the 16-bit operand
  (`tests/d54/parse_05_jump_chains.lua`).
- Operand names as PUC's symbolic execution gives them (ldebug.c). A name
  read through a local or an upvalue named `_ENV` is a global (`isEnv`):
  `local _ENV = {x = {}}; a = a + 1` reports "(global 'a')", also with a
  key past the constant operand (`TGETV`); a method call stays a method.
  A slot whose last write lies inside the range of an earlier forward jump
  that lands after the write and at or before the faulting instruction has
  no name (`findsetreg`/`filterpc` with `jmptarget`): `(aaa or aaa)()`,
  `(f or g)()` and `x = (aaa or aaa) + (aaa and aaa)` name nothing, while
  locals, finished branches and loops keep their names.
  `lj_debug_slotname` gets `debug_isenv` for `TGETS`/`TGETV` and
  `debug_condwrite` (forward `JMP`/`UCLO` before the writer) before it
  names a writer; a `MOV` moves the use point like PUC's `MOVE` recursion
  (`tests/d54/err_16_operand_names.lua`). `errors.lua` now passes every
  assertion; only its printed stack-overflow depth differs (rows in
  `tests/known-different.tsv`).
- `table.concat` on a table with `__index`/`__len` builds its result in a
  `luaL_Buffer` of the call, as PUC's `tconcat`/`addfield` do (ltablib.c).
  The generic path appended to the global temp buffer and kept the partial
  result there across `lua_geti`, so an `__index` that used the buffer
  itself (`..`, `string.format`, a nested `table.concat`) overwrote it
  ("v1,v2,v3" came out as "v3v3"), and one that only allocated could let the
  atomic phase free it (`table.concat(p, "", 1, 50)` wrong in 300 of 300
  runs on both arches). Plain tables keep the temp-buffer fast path, which
  calls no metamethod (`tests/d54/tbl_08_concat_mm_buffer.lua`).
- `table.concat` calls `__len` first, also when an end is given, and before
  the separator and the bounds are checked (ltablib.c `tconcat`: `aux_getn`,
  then `luaL_optlstring`/`luaL_optinteger`): a `__len` returning 1.5 raises
  "object length is not an integer" with an explicit end, and a bad
  separator is reported after one `__len` call. For a plain table the raw
  length is not observable and is still taken only without an end
  (`tests/d54/tbl_10_concat_len_order.lua`).
- `table.remove(t, nil)` removes the last element: the position is read with
  `luaL_optinteger` as in PUC's `tremove`, on the plain-table and the
  metamethod path; before, any second argument had to be a number
  (`tests/d54/tbl_09_remove_nilpos.lua`).
- `collectgarbage` reads its second argument only for "step", "setpause",
  "setstepmul", "generational" and "incremental" (lbaselib.c
  `luaB_collectgarbage`); `collectgarbage("collect", 1.5)`,
  `("count", {})` and `("isrunning", "x")` succeed as in PUC instead of
  raising an argument error (`tests/d54/gc_14_collectgarbage_args.lua`).
- A file handle created while `registry["FILE*"]` is not a table has no
  metatable, as with PUC's `luaL_setmetatable`; `io_file_new` read the entry
  with `tabV` unchecked and crashed (bus error) after
  `debug.getregistry()["FILE*"] = nil`. Another table there becomes the
  handle's metatable. Operand errors name a handle by its metatable's
  `__name` like any userdata (`lj_err_typename` no longer fixes "FILE*" for
  the handle kind), so such a handle is "userdata" or the other table's
  `__name` there, as in PUC (`tests/d54/io_05_filehandle_registry.lua`).
- `debug.getinfo` rejects an option string that starts with '>' with
  "invalid option '>'" before it looks at the function or level, and makes
  room on the inspected thread's stack first (ldblib.c `db_getinfo`:
  `checkstack`, `luaL_argcheck`). The '>' went on to `lj_debug_getinfo`,
  which then took a function from, and popped it off, the stack of the
  thread being inspected; a '>' elsewhere is an invalid option of
  `lua_getinfo` (`tests/d54/debug_13_getinfo_gt.lua`).
- `debug.setcstacklimit` exists, as in PUC 5.4.9 (ldblib.c
  `db_setcstacklimit`): it checks its argument with `luaL_checkinteger` and
  returns what `lua_setcstacklimit` returns, `LUAI_MAXCCALLS` (200), without
  changing a limit (lstate.c); the C function was present, the library entry
  was not (`tests/d54/dbg_setcstacklimit.lua`).
- `math.max`/`math.min` in compiled code keep the running best unless an
  argument is strictly greater/smaller, like the interpreter and PUC
  (lmathlib.c, `lua_compare` with `LUA_OPLT`): `max(nan, 1.0)` is nan,
  `max(1.0, nan)` 1.0, `min(0.0, -0.0)` 0.0, `min(-0.0, 0.0)` -0.0. `IR_MIN`
  and `IR_MAX` yield their second operand when the comparison is false or
  unordered in the constant folder (`lj_vm_foldarith`) and in both backends
  (x86_64 `MINSD`/`MAXSD`, arm64 `FCMP`+`FCSEL`), and the recorder passed
  the best first; it now emits `IR_MIN/IR_MAX(arg, best)` for floats.
  Integer lists keep the best first (equal integers are the same value, and
  the arm64 loop keeps the running best in its register that way)
  (`tests/d54/math_04_minmax_jit_order.lua`).
- `string.format` raises its errors in PUC's order (lstrlib.c
  `str_format`): a missing argument ("no value") before the conversion is
  parsed, so `("%5")` and `("%")` report the argument; for `d i u o x X e E
  f g G` the argument check before the specification check (`("%#d", {})`
  is "number expected, got table"), for `c a A p` the specification first.
  A format that ends after '%' or its flags and width is "invalid
  conversion '%5' to 'format'", the message of PUC's empty conversion.
  `%c` casts the integer to `int` like PUC (`2^32+65` is "A"; it was
  clamped to `0x7fffffff`), with the exact integer check of
  `luaL_checkinteger`; the recorder now traces `%c` only for int32
  arguments, since its float conversion neither checked nor cut the value
  (`tests/d54/fmt_05_error_order.lua`).
- Operand names of long field chains no longer recurse. PUC's `isEnv`
  (ldebug.c) names the indexed table with `basicgetobjname` (locals,
  upvalues, constants, moves; no table reads), and `rname` names a
  register key the same way. `lj_debug_slotname` used the full search for
  both, one recursion per `TGETS` link, so the error of
  `local x = t.a.a ... a.c()` with 100000 links overflowed the C stack
  (segmentation fault on both arches), and `debug_condwrite` rescanned the
  jumps from the first instruction at every link. The search now has a
  basic mode for the table and the key of `TGETS`/`TGETV`, and the last
  writer of a slot and its jump filter come from one forward pass
  (`debug_findsetreg`, PUC `findsetreg`/`filterpc`) instead of a backward
  walk plus a separate jump scan; every name stays as it was
  (`err_16_operand_names.lua`, `debug_06_names.lua`). A chain of
  100000 links is named in about the time PUC needs; a chain of `MOV`s
  still costs one pass per move, as in PUC
  (`tests/d54/debug_12_slotname_chain.lua`).
- `lua_checkstack` lets the stack grow up to its maximum, as PUC's does
  (lapi.c, `luaD_growstack`), instead of capping every C function at
  `LUAI_MAXCSTACK` (8000) slots as in 5.1, and `string.byte` checks its
  result count with `luaL_checkstack` like PUC's `str_byte` instead of the
  same cap: `table.unpack({}, 1, 10000)`, `string.byte` and
  `utf8.codepoint` over 20000 characters return all values. A request that
  cannot fit below `LJ_STACK_MAX` is refused before the stack grows, so it
  fails with the caller's message ("too many results to unpack") and never
  as a stack overflow (`tests/d54/tbl_11_unpack_many.lua`). The limit itself
  is the stack-depth row of `docs/DIFFERENCES.md`.
- `lua_isstring` is true for a 5.4 integer held in the int64 box (outside
  the inline range), as for every number in PUC (lapi.c `cvt2str`). The
  library code that asks it refused such values: a `string.gsub`
  replacement of `1 << 60` (function or table) raised "invalid replacement
  value (a number)", and a `__tostring` returning one raised "'__tostring'
  must return a string" in `luaL_tolstring` (`print`)
  (`tests/d54/i64_09_isstring_box.lua`).
- `string.format` in compiled code raises what the interpreter raises for
  the integer conversions: the recorder converted a float argument of
  `%d %i %u %o %x %X` with the truncating call, so a loop compiled for 1.0
  returned 0, -9223372036854775808 and the like for 0.5, inf, nan or 2^63
  instead of "number has no integer representation". A float argument of
  those conversions and a missing argument now leave the call to the
  interpreter (`tests/d54/fmt_06_jit_int_args.lua`).
- `lua_len` (and `luaL_len`) of a userdata without `__len` raises "attempt
  to get length of a FILE* value" (the name from `__name`), as PUC's
  `luaV_objlen` does; it returned the userdata's block size, so
  `table.unpack(io.stdout)` gave 24 nils. `lua_rawlen` keeps the block size,
  as in PUC; the other `luaL_len` callers (the table library) already
  refused a userdata without the table-like metamethods
  (`tests/d54/tbl_12_len_userdata.lua`).
- The io library recognises a file handle by its metatable, as PUC does
  (liolib.c `tolstream`/`tofile` with `luaL_checkudata`, `io_type` with
  `luaL_testudata`): the metatable must be the current
  `registry["FILE*"]`. Every method, `__gc`/`__close`/`__tostring`,
  `io.close`, `io.input`/`io.output` with a handle and `io.type` check it
  (`io_isfile` in `src/lib_io.c`); `io.close()` and `io.lines()` check the
  default file as PUC's `tofile` does, while `io.read`/`io.write` use it
  unchecked (`getiofile`). A handle made while the entry was nil, one whose
  metatable was replaced, or one left behind when the entry was replaced is
  no longer a file: "FILE* expected, got userdata" and `io.type` nil instead
  of reading, writing and closing it. The recorder of `f:write`/`f:flush`
  guards the handle's metatable and the registry entry, so a compiled loop
  leaves the trace when either changes (`tests/d54/io_06_handle_identity.lua`).
- The parser left one Lua stack slot behind for every function it parsed.
  `fs_init` (`src/lj_parse.c`) anchors two tables of constants on the stack,
  `kt` and, since the integer/float split of the literals, `ktf` for the float
  constants; `fs_finish` popped one. Three things followed. The loaders of
  the C API (`lua_load`, `luaL_loadbuffer`, `luaL_loadstring`,
  `luaL_loadfile`, `luaL_dostring`) returned with the chunk name and one
  table per nested function *below* the loaded function, where PUC leaves
  exactly the function (`lapi.c` `lua_load`): `lua_gettop` arithmetic was
  off, a loop of 100000 `luaL_loadstring`/`lua_pop` pairs filled the stack
  after 10915 rounds, and `lua_resume` of a body loaded on the coroutine
  reported one result too many. The interactive interpreter prints what is
  on the stack after a line (`luajit.c` `dotty`), so every result was
  preceded by `=stdin`. And a chunk with about 65000 functions ended in
  "stack overflow" while it was parsed; PUC loads it. `fs_finish` pops both
  tables. Evidence: puc-code, measured-here on x86_64 and aarch64 before and
  after. `tests/d54/load_03_many_functions.lua` (mode A),
  `tests/capi/loadstack.c` and the REPL comparison in `tests/capi/run.sh`
  (same source and input against PUC 5.4.9, outputs identical).
- The compiled `ipairs` iterator returned no value at the end of the
  iteration. The interpreter returns the one `nil` of PUC's `ipairsaux`
  (`lbaselib.c`: `return (lua_geti(L, 1, i) == LUA_TNIL) ? 1 : 2`), the
  recorder (`recff_ipairs_aux`) still recorded zero results. In a `for` loop
  that is the same, but a direct call that keeps every result read the stale
  content of the result slot: `local aux = ipairs({})`, then `{aux(t, #t)}`
  in a compiled loop was a table with one element (a function) instead of
  the empty table, on x86_64 and aarch64 at `-O0`..`-O3`, and the assert
  build stopped in `rec_check_slots`. The recorder records the `nil`.
  `tests/d54/iter_03_ipairs_aux_results.lua` (mode B, all opt levels).
- `lua_load` and `lua_dump` had their Lua 5.1 signatures: a C module written
  for Lua 5.4 that calls `lua_load(L, reader, data, chunkname, mode)` or
  `lua_dump(L, writer, data, strip)` did not compile. Both have the
  signatures of PUC 5.4.9's `lua.h` now; `mode` is the one `load` takes,
  `strip` leaves the debug information out like `string.dump(f, true)`.
  `lua_loadx` remains, with the same arguments. `lua_pushfstring`,
  `lua_pushvfstring` and `luaL_error` did not know `%I` (a `lua_Integer`,
  passed as `LUAI_UACINT`) and `%U` (a code point, written as UTF-8): the
  result was `?` and the rest of the format was dropped
  (`luaL_error(L, "n=%I s=%s", ...)` gave `n=?`). They are formatted as
  `lobject.c` `luaO_pushvfstring` does. Evidence: puc-code, measured-here on
  x86_64 and aarch64. `tests/capi/api54.c`, built against both libraries
  with identical output.
- An `__eq` metamethod that cannot be called raised the generic call error:
  `setmetatable({}, {__eq = false}) == {}` gave "attempt to call a boolean
  value", without a position and without the metamethod. PUC names it, like
  every other metamethod: "file:line: attempt to call a boolean value
  (metamethod 'eq')" (`ldebug.c` `luaG_callerror`). `lj_meta_equal` raises
  that error when the handler is no function and has no `__call`.
  `tests/d54/meta_10_eq_notcallable.lua` (mode A; mode B at all opt levels).
- A `luaL_Stream` made by a C module is an io file, as in PUC: a userdata of
  at least `sizeof(luaL_Stream)` with the `LUA_FILEHANDLE` metatable whose
  `f` and `closef` the module sets (lauxlib.h, liolib.c `newprefile`). The
  io library works from the `luaL_Stream` prefix: `io.type`, every method,
  `io.input`/`io.output` and the default-file functions, `__tostring`, and
  `io.close`/`__gc`/`__close`, which call `closef` with the handle as
  argument 1 after marking the stream closed (`closef == NULL`, PUC
  `aux_close`). The type flags of this library's own handles are read only
  from its own blocks (`io_isown` in `src/lib_io.c`). Compiled code runs
  `f:write`/`f:flush` and the default-file `io.write`/`io.flush` only for
  the library's own handles; a C stream leaves the trace on the udtype guard
  (`tests/capi/lstream.c`, run by `tests/capi/run.sh` against both
  libraries; the outputs must be identical).

## Known JIT/performance rows (not semantic divergences)

- Classic benchmarks against stock LuaJIT 2.1: none is more than 10 % slower.
  This closes the `PENDING` row `docs/DIFFERENCES.md` had for deltablue,
  k-nucleotide and spectral-norm. Measured 2026-11-20 with
  `tests/bench/classic/run-interleaved.py`, arms interleaved, median of 9, one
  host per architecture; stock/ours, above 1 is faster than stock:

  | benchmark | x86_64 stock ms | x86_64 | arm64 stock ms | arm64 |
  |---|---:|---:|---:|---:|
  | nbody | 6.8 | 0.971 | 2.1 | 0.731 (see below) |
  | spectral-norm | 15.3 | 0.962 | 3.9 | 0.990 |
  | fannkuch-redux | 67.6 | 1.081 | 13.4 | 0.987 |
  | binary-trees | 929.4 | 1.102 | 232.5 | 0.942 |
  | fasta | 9.6 | 1.039 | 3.3 | 1.013 |
  | deltablue | 18854.1 | 0.991 | 3628.4 | 1.086 |
  | scimark | 31277.7 | 1.058 | 25840.6 | 0.984 |
  | k-nucleotide | 63.1 | 0.988 | 17.1 | 0.948 |
  | regex-dna | 59.4 | 0.951 | 12.3 | 0.917 |

  The arm64 host is shared and its short rows are runs of a few milliseconds.
  nbody alone on that host, median of 11: 0.982 at the set's size (1.3 ms),
  0.993 and 0.997 at 10 and 100 times the iterations; an empty script starts in
  0.36 ms (stock) and 0.38 ms. The 0.731 of the set is not the benchmark.
  - **deltablue**: the missing-metamethod trace aborts came from a
    miscompilation in the alias analysis (`src/lj_opt_mem.c`), fixed by
    `60cc7371`; what was left was the weak-table guard, fixed by `ccd4dc0d`
    (merge `8d4b3740`). History and the earlier measurements (0.964, 1.018,
    1.025 with the JIT on, 0.989 with it off): `docs/notes/deltablue.md`. The
    causes named in `docs/perf-regression-2026-11-17.md` were retracted by
    that note itself.
  - **k-nucleotide**: not the `__index`/string-key path. Parity came from the
    default pause 200 → 300 (`7a85607e`, the GC policy `EXTENSION` row of
    `docs/DIFFERENCES.md`; `docs/notes/knuc-phase-align-2026-11.md`).
  - **spectral-norm x86_64**: about 4 % slower, below the threshold, and
    nothing was changed for it: 0.962 in the set above, and with
    `tests/bench/spectral-measure.py` on the same day 0.958, 0.977 and 0.961
    (medians of 9), as in `docs/notes/spectral.md` (median of 7: 15.4 against
    16.0 ms). The **0.499** that a classic-set run once reported for it
    (`docs/notes/deltablue.md`) was the runner, not the tree: it timed with
    `subprocess.run(timeout=...)`, which waits for the child by polling with
    sleeps that double up to 50 ms, so the end of a run was seen 15.5, 31.5,
    63.5, 113.5, ... ms after its start. Stock (15.4 ms) was seen at 16 ms and
    this tree (16.0 ms) at 32 ms; repeated in one job with the old runner:
    16.1 against 32.1 ms. The runner waits without a timeout now and checks the
    exit status. The extra SLOAD flags and side traces of this benchmark are
    the 5.4 integer/float loop model and are not redundant
    (`docs/notes/for-intfloat.md`).
  - The 2026-11-17 tables in `docs/bench-classic-2026-11-17.md` are kept as
    dated snapshots (their runner reads the child's output through pipes,
    which ends the wait when the child exits).
- arm64 `bit.lshift/rshift/arshift/rol/ror` returned 0 for native and
  cdata; regression `ea371c60`, fix `9cc89969` (TMP0 clobber in checkint).
  See `docs/bug-bit-shift-arm64.md`; `tests/lib/bit-checkint.lua` is the
  regression test.
- `math.lua` mode B on x64: intermittent SIGSEGV/hang in the
  `math.random` statistics loops. x64 backend width bug: the checked
  `int64->int32` CONV left a sign extension in the register and HREF/NEWREF
  OR-ed the type tag into it, so negative int32 keys corrupted the hash
  part. See `docs/bug-math-random-jit.md`; `tests/lib/math-random-jit.lua` is
  the regression test.
- String-sweep prefetch (`LJ_STR_PREFETCH`, x86_64 default 16, off on other
  targets; `-DLJ_STR_PREFETCH=N` overrides, `N=0` is the unmodified
  collector): `gc_sweepstr` is a pointer chase over the intern table, one
  cache miss per interned string, so the chain head a few buckets ahead is
  prefetched as a hint -- no layout and no semantics change. x86_64, one box,
  base and head interleaved in one job, median of 7: k-nucleotide 70.35 ->
  68.35 ms (-2.84%), binary-trees 855.7 -> 843.7 ms (-1.40%), lpeg -0.45%,
  lua-cjson flat, the rest within noise; 10 alternating pairs put
  k-nucleotide at -2.94% with the head faster in 10/10. Off on arm64 because
  the hint costs there. `tests/bench/gc-strsweep.sh` reproduces the A/B,
  `tests/d54/gc_05_strsweep.lua` guards the sweep.
- Error unwinding truncated the chain of pending `<close>` values
  nondeterministically: `lj_err.c:tbc_closeunwound` kept the `level` stack
  pointer across `lj_state_checkstack()` and passed it on to
  `lj_meta_tbccloseall()`, which saved it again as an offset after the stack
  had possibly been resized. The offset then described the freed old stack, so
  the "slot at or above level" test skipped handlers and the last error of the
  chain was not the one that propagated (`@z` instead of PUC's `@x`,
  measured on x86_64 in 5-8 of 10 runs of one chain, 8/10 of a second).
  `level` and `base` are saved as offsets before the check and restored after
  it. The stale pointer was compared, never dereferenced, so a sanitizer cannot
  report it; the stress test `tests/d54/close_07_unwind_chain.lua` runs the
  shape in fresh coroutines after deep recursion, and the deterministic
  evidence is the file-scope chain described above.
- The message handler of a stack overflow had too little stack to run in, and
  the overflowing frame was destroyed before the message was built. Two parts:
  `lj_state.c` gave the overdrawn error window `LJ_STACK_ERREX` = 51 slots, so
  `debug.traceback` -- which walks the (huge) stack and concatenates -- asked
  for more stack while the limit was still overdrawn, fell into the abort
  branch of `lj_state_growstack` and the error degenerated to "error in error
  handling" with no frames at all. PUC reserves 200 slots for exactly this
  (`ldo.c ERRORSTACKSIZE = LUAI_MAXSTACK + 200`); `LJ_STACK_ERREX` now carries
  them. And the dummy frame that replaces a Lua frame reaching past the window
  was installed *before* the resize, although the wider window usually fits
  that frame: the dummy hides the function slot, so `lj_debug_addloc_rt` found
  no line ("stack overflow" without the PUC "file:line: " prefix) and
  `lj_debug_frame` skipped the frame, which dropped it from the traceback. The
  dummy is installed only when the frame still violates the window after the
  resize. Measured on x86_64 and aarch64: the interpreter went from
  "error in error handling" / 19 unnumbered frames to PUC's message with the
  location and 20 frames, in both JIT arms; the interpreter arm had also lost
  the traceback after three plain overflows. `tests/d54/err_14_stkov_traceback.lua`
  prints the message shape (location, frame count, handler still runnable); it
  was red in mode A and mode B before the change. `docs/DIFFERENCES.md` keeps
  only the recursion depth itself, which is an implementation limit.
- `math.min`/`math.max` with an integer next to a float (`math.max(x, 0)`
  with a float `x`, a clamp `math.min(1, math.max(0, x))`) aborted every
  trace that reached it. The 5.4 rule returns the winning argument with its
  own subtype, which `IR_MIN`/`IR_MAX` on converted values cannot give, so
  the recorder left mixed lists to the interpreter with a trace abort, and
  the whole loop then ran interpreted. The recorder (`recff_math_minmax`)
  now records PUC's comparisons (`lmathlib.c`: min takes the next argument
  if it is less than the best, max if the best is less than it) as guards
  for the outcome seen while recording and returns the winning argument as
  it is; the guard for "not less" is the unordered comparison, so a NaN
  keeps the earlier argument. A trace that meets the other outcome leaves
  through the guard. Uniform lists keep `IR_MIN`/`IR_MAX`. Measured (median
  of 7, interleaved, seconds: before the 5.4 min/max rule, before this
  change, now), `s = s + math.max(i * 0.5 - 10, 0)`, 1e8 iterations, `-jon`:
  x86_64 0.236 / 13.178 / 0.236, aarch64 0.051 / 2.412 / 0.051; the clamp
  0.236 / 14.947 / 0.237 and 0.051 / 3.309 / 0.051. In the interpreter a
  mixed list still goes from the assembler fast path to the C function
  (which now compares plain numbers itself): 2e7 iterations of the clamp,
  `-joff`, x86_64 2.201 / 2.990 / 2.725, aarch64 0.455 / 0.603 / 0.595, i.e.
  1.24 and 1.31 times the time before the rule; an assembler path for mixed
  lists in both backends would be needed to close that.
  `tests/d54/math_05_minmax_mixed_jit.lua` (the marked loops must compile).
- `table.insert(t, v)` on a table with a metatable, `table.remove(t)` and
  `table.concat`. The 5.4 table library goes through `__index`,
  `__newindex` and `__len`; the first version took the metamethod path for
  any of the three and left such calls to the interpreter in compiled code,
  and `table.remove` became a C function without a recorder. A push reads no
  element (PUC `tinsert`: `luaL_len`, then one `lua_seti` of a new key), so
  only `__newindex` and `__len` matter; a pop of a non-empty table reads and
  clears the border element, which exists, so `lua_geti`/`lua_seti` are raw
  and only `__len` matters. Both now take the raw path in those cases, in
  the C functions and in the recorder (`recff_table_insert`, new
  `recff_table_remove`; the guards on the metatable and on the metamethod
  fields are the ones `lj_record_mm_lookup` emits). An insert or remove at a
  position, a pop of an empty table (it reads `t[0]`) and tables with the
  metamethods named above run in the C function, stitched. `table.concat`
  was slower because the per-element writer had become a call out of the
  loop of `lj_buf_puttab`; it is inlined again. Measured (median of 7,
  interleaved, seconds: 933cfe09, before this change, now), `-jon`:
  `table.insert` on an instance with an `__index` metatable x86_64 0.225 /
  2.029 / 0.226, aarch64 0.055 / 0.605 / 0.054; pop of such an instance
  1.063 / 3.487 / 1.067 and 0.204 / 0.616 / 0.238; push/pop on a plain table
  1.878 / 6.460 / 1.754 and 0.391 / 1.112 / 0.419; `table.concat` of 100
  strings 0.633 / 0.795 / 0.633 and 0.097 / 0.140 / 0.098. `-joff`: pop of
  an instance 0.372 / 0.699 / 0.313 and 0.099 / 0.142 / 0.067, `table.concat`
  0.623 / 0.829 / 0.666 and 0.108 / 0.152 / 0.110.
  `tests/d54/tbl_13_push_pop_jit.lua` (the marked loops must compile; red
  before: stitched traces).
- `==` and `~=` on two different tables or userdata without `__eq`, in the
  interpreter. With the 5.4 selection (the first operand's handler, else the
  second one's) `BC_ISEQV`/`BC_ISNEV` called `lj_meta_equal` whenever the
  first operand had no handler, also for two plain tables. Both backends
  now check the second operand's metatable and its negative-cache bit
  inline and call the helper only when one of the two can have `__eq`.
  Measured (median of 7, interleaved, seconds: 933cfe09, before this change,
  now), 3e7 comparisons, `-joff`: two plain tables x86_64 0.460 / 0.655 /
  0.480, aarch64 0.144 / 0.245 / 0.140; two instances of one class 0.562 /
  0.899 / 0.607 and 0.218 / 0.291 / 0.217. Compiled code was not affected
  (x86_64 0.120 / 0.120 / 0.119; aarch64 0.038 / 0.052 / 0.055 for 1.5e8
  iterations of a loop whose IR is the same before and after: the guards
  are hoisted). `tests/d54/meta_11_eq_second_cache.lua` covers handlers that
  appear and disappear on either metatable.
