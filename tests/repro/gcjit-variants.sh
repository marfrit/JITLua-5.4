#!/bin/sh
# Temporary discrimination driver (step 6 of docs/gcjit-fault.md; kept for traceability. It patches src/ in a scratch copy and writes to /tmp: run it in a throwaway checkout, never in a working tree).
# Runs every variant on ONE box in ONE job, so all numbers of one column share a
# machine, a build and a round. Each variant: N runs of
# tests/repro/gcjit-min.lua $REPS under -jon, `timeout 60` each.
W=$(pwd)
N=${N:-200}
REPS=${REPS:-4000}
# Rows already measured on this box in an earlier job are skipped by id, e.g.
#   SKIP="BASE E0" sh tests/repro/gcjit-variants.sh
SKIP=${SKIP:-}
SAVE=/tmp/gcjit-save
mkdir -p $SAVE; cp src/lj_i64.c src/lj_opt_fold.c src/lj_gc.c $SAVE/
command -v python3 >/dev/null || { echo "no python3 on this box"; exit 1; }

revert() { cp $SAVE/lj_i64.c $SAVE/lj_opt_fold.c $SAVE/lj_gc.c src/; }

patch_e1() {
python3 - <<'EOF'
import sys
p='src/lj_i64.c'; L=open(p).read().split('\n')
hits=[k for k,l in enumerate(L) if l.strip()=='setudataV(L, o, lj_i64_box(L, v));']
if len(hits)!=1: sys.exit("E1 anchor count %d" % len(hits))
k=hits[0]
L[k:k+1]=['    {',
          '      GCudata *ud = lj_i64_box(L, v);',
          '      setudataV(L, o, ud);',
          '      /* EXPERIMENT E1 (discrimination, not a fix): an int64 store always',
          '      ** interns a white box, so let every such store mark it exactly as a',
          '      ** write barrier for it would -- the store helpers have no owner',
          '      ** pointer, so the equivalent is to mark the box itself. */',
          '      obj2gco(ud)->gch.marked = (uint8_t)(curwhite(G(L)) | LJ_GC_BLACK);',
          '    }']
open(p,'w').write('\n'.join(L)); print("E1 applied at line", k+1)
EOF
}

patch_e2() {
python3 - <<'EOF'
import sys
p='src/lj_opt_fold.c'; L=open(p).read().split('\n')
st=[k for k,l in enumerate(L) if l.startswith('#define gcstep_barrier(J, ref)')]
if len(st)!=1: sys.exit("E2 start count %d" % len(st))
i=st[0]
en=[k for k in range(i, i+20) if 'gcstep_i64store(J)))' in L[k]]
if len(en)!=1: sys.exit("E2 end count %d" % len(en))
L[i:en[0]+1]=['/* EXPERIMENT E2 (discrimination, not a fix): a GC step is always in the',
              '** way, so a write barrier is never CSEd across it and never eliminated. */',
              '#define gcstep_barrier(J, ref) 1']
open(p,'w').write('\n'.join(L)); print("E2 applied at line", i+1)
EOF
}

patch_e3() {
python3 - <<'EOF'
import sys
p='src/lj_gc.c'; s=open(p).read()
old="""    if (((o->gch.marked ^ LJ_GC_WHITES) & ow)) {  /* Black or current white? */
      lj_assertG(!isdead(g, o) || (o->gch.marked & LJ_GC_FIXED),
		 "sweep of undead object");"""
new="""    /* EXPERIMENT E3 (discrimination, not a fix): an interned int64 box is
    ** never freed -- it stays on the alive side of every sweep.
    */
    if (((o->gch.marked ^ LJ_GC_WHITES) & ow) ||
	(o->gch.gct == ~LJ_TUDATA && gco2ud(o)->udtype == UDTYPE_I64BOX)) {
      lj_assertG(!isdead(g, o) || (o->gch.marked & LJ_GC_FIXED),
		 "sweep of undead object");"""
if s.count(old) != 1: sys.exit("E3 anchor count %d" % s.count(old))
open(p,'w').write(s.replace(old,new)); print("E3 applied")
EOF
}

mkcopy() {  # $1 = file name; remaining args = prelude lines
  f=tests/repro/$1; shift
  : > $f
  for line in "$@"; do printf '%s\n' "$line" >> $f; done
  cat tests/repro/gcjit-min.lua >> $f
}

run() {  # $1 = id, $2 = label, $3 = lua file
  case " $SKIP " in *" $1 "*) printf '%-24s (skipped)\n' "$2"; return;; esac
  s=0; l=0; o=0; i=1
  while [ $i -le $N ]; do
    timeout 60 ./src/luajit -jon "$3" $REPS >/dev/null 2>&1; e=$?
    [ $e -eq 139 ] && s=$((s+1)); [ $e -eq 1 ] && l=$((l+1)); [ $e -eq 0 ] && o=$((o+1))
    i=$((i+1))
  done
  printf '%-24s segv=%-4d luaerr=%-4d ok=%-4d fails=%3d/%d\n' "$2" $s $l $o $((s+l)) $N
}

echo "=== $(uname -m)  job $W"
./src/luajit -v 2>/dev/null | tr '\n' ' '; echo

revert
make -j4 >/dev/null 2>&1 || { echo "build BASE FAIL"; exit 1; }
run BASE "BASE" tests/repro/gcjit-min.lua

mkcopy min-e0.lua 'collectgarbage("setpause", 0)'
run E0 "E0 GC-stress" tests/repro/min-e0.lua

mkcopy min-e4.lua 'jit.opt.start("maxside=0")'
run E4 "E4 maxside=0" tests/repro/min-e4.lua

mkcopy min-p0.lua 'jit.opt.start("maxside=0")' 'collectgarbage("setpause", 0)'
run P0 "P0 stress+noside" tests/repro/min-p0.lua

# P1: a GC pace change that does not by itself clear the fault (control row for
# E3, whose patch also changes how fast the collector runs).
mkcopy min-p1.lua 'collectgarbage("setpause", 50)'
run P1 "P1 pause=50" tests/repro/min-p1.lua

# N1..N3: neutral perturbations. They change the collector's schedule or the
# allocation pattern without touching box lifetime; they tell whether a row that
# goes clean did so because of its content or because anything moves the trace
# and the GC steps out of step.
mkcopy min-n1.lua 'collectgarbage("setstepmul", 400)'
run N1 "N1 stepmul=400" tests/repro/min-n1.lua
mkcopy min-n2.lua 'local _pad = {}' 'for i = 1, 1000 do _pad[i] = tostring(i) end'
run N2 "N2 alloc pad" tests/repro/min-n2.lua
mkcopy min-n3.lua 'collectgarbage("setpause", 100)'
run N3 "N3 pause=100" tests/repro/min-n3.lua

patch_e1 || exit 1
make -j4 >/dev/null 2>&1 || { echo "build E1 FAIL"; exit 1; }
run E1 "E1 box-marked-at-store" tests/repro/gcjit-min.lua
revert

patch_e2 || exit 1
make -j4 >/dev/null 2>&1 || { echo "build E2 FAIL"; exit 1; }
run E2 "E2 no-TBAR-CSE" tests/repro/gcjit-min.lua
revert

patch_e3 || exit 1
make -j4 >/dev/null 2>&1 || { echo "build E3 FAIL"; exit 1; }
run E3 "E3 boxes-never-freed" tests/repro/gcjit-min.lua
run E3b "E3 repeat" tests/repro/gcjit-min.lua
mkcopy min-e3p.lua 'collectgarbage("setpause", 50)'
run E3p "E3 + pause=50" tests/repro/min-e3p.lua
revert
make -j4 >/dev/null 2>&1
echo "=== done"
